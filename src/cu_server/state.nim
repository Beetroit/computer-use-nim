## Shared thread-safe application state composing CaptureSession, SnapshotStore,
## OfficeManager, locked target window, failsafe, and audit logger.

import std/[locks, options, strutils, tables]
import winim/lean
import nim_wincap/[types as wctypes, dpi, capture]
import nim_winuia/[client as uiaclient, snapshot as uiasnap]
import nim_winoffice/[excel, word, powerpoint]
import ./[config, audit, failsafe]

type
  LockedTarget* = object
    hwnd*: int64
    pid*: int32
    title*: string

  AppState* = ref object
    cfg*: ServerConfig
    audit*: AuditLogger
    failsafe*: Failsafe

    desktopLock*: Lock
    capSession*: CaptureSession
    capReady*: bool
    lockedTarget*: Option[LockedTarget]
    lastFrame*: Option[wctypes.Frame]

    uiaLock*: Lock
    uiaClient*: uiaclient.UiaClient
    snapshotStore*: uiasnap.SnapshotStore

    officeLock*: Lock
    nextOfficeId*: int
    excelSessions*: Table[string, ExcelClient]
    wordSessions*: Table[string, WordClient]
    pptSessions*: Table[string, PowerPointClient]

proc parseImageFormat*(name: string): wctypes.ImageFormat =
  case name.toLowerAscii()
  of "jpeg", "jpg": wctypes.ifJpeg
  of "png": wctypes.ifPng
  of "webp_lossy", "webp": wctypes.ifWebpLossy
  of "webp_lossless": wctypes.ifWebpLossless
  else: wctypes.ifJpeg

proc newAppState*(cfg: ServerConfig, startHotkey: bool = true, onTrip: FailsafeCancelFn = nil): AppState =
  enableDpiAwareness()
  result = AppState(
    cfg: cfg,
    audit: newAuditLogger(cfg.auditLogPath, enabled = not cfg.noAuditLog),
    failsafe: newFailsafe(startHotkeyThread = startHotkey, cornerEnabled = true, onTrip = onTrip),
    snapshotStore: uiasnap.newSnapshotStore(maxSnapshots = 2),
    nextOfficeId: 1,
    excelSessions: initTable[string, ExcelClient](),
    wordSessions: initTable[string, WordClient](),
    pptSessions: initTable[string, PowerPointClient]()
  )
  initLock(result.desktopLock)
  initLock(result.uiaLock)
  initLock(result.officeLock)

proc ensureCaptureLocked*(st: AppState) {.gcsafe.} =
  if not st.capReady:
    {.gcsafe.}:
      st.capSession = initCaptureSession(primaryMonitor().rect)
    st.capReady = true

proc ensureUiaLocked*(st: AppState): uiaclient.UiaClient =
  if st.uiaClient == nil:
    st.uiaClient = uiaclient.newUiaClient()
  st.uiaClient

proc nextSessionKeyLocked*(st: AppState, prefix: string): string =
  result = prefix & "_" & $st.nextOfficeId
  inc st.nextOfficeId

proc close*(st: AppState) =
  if st == nil:
    return
  {.gcsafe.}:
    withLock st.officeLock:
      for _, xl in st.excelSessions:
        xl.close()
      st.excelSessions.clear()
      for _, wd in st.wordSessions:
        wd.close()
      st.wordSessions.clear()
      for _, ppt in st.pptSessions:
        ppt.close()
      st.pptSessions.clear()
    withLock st.uiaLock:
      if st.snapshotStore != nil:
        st.snapshotStore.clear()
    withLock st.desktopLock:
      if st.capReady:
        st.capSession.close()
        st.capReady = false
  if st.failsafe != nil:
    st.failsafe.close()
