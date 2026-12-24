## Shared thread-safe application state composing CaptureSession, SnapshotStore,
## Office sessions, locked target window, failsafe, and audit logger.

import std/[locks, options, strutils, tables]
import winim/lean
import nim_wincap/[types as wctypes, dpi, capture]
import nim_winuia/[client as uiaclient, snapshot as uiasnap]
when not defined(noOffice):
  import nim_winoffice/[excel, word, powerpoint]
import ./[config, audit, failsafe, pen_input]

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
    lastFrameHash*: uint64

    uiaLock*: Lock
    uiaClient*: uiaclient.UiaClient
    snapshotStore*: uiasnap.SnapshotStore

    officeLock*: Lock
    nextOfficeId*: int
    when not defined(noOffice):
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

proc newAppState*(cfg: ServerConfig, startHotkey: bool = true,
                  onTrip: FailsafeCancelFn = nil,
                  onHotkey: FailsafeHotkeyFn = nil): AppState =
  enableDpiAwareness()
  let effHooks = startHotkey and not cfg.noHooks
  result = AppState(
    cfg: cfg,
    audit: newAuditLogger(cfg.auditLogPath, enabled = not cfg.noAuditLog),
    failsafe: newFailsafe(
      startHotkeyThread = effHooks,
      cornerEnabled = cfg.cornerFailsafe,
      onTrip = onTrip,
      shakeConfig = cfg.shakeConfig,
      bindings = cfg.hotkeys,
      onHotkey = onHotkey
    ),
    snapshotStore: uiasnap.newSnapshotStore(maxSnapshots = 4),
    nextOfficeId: 1
  )
  when not defined(noOffice):
    result.excelSessions = initTable[string, ExcelClient]()
    result.wordSessions = initTable[string, WordClient]()
    result.pptSessions = initTable[string, PowerPointClient]()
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
    when not defined(noOffice):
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
        st.snapshotStore.close()
        st.snapshotStore = nil
    withLock st.desktopLock:
      if st.capReady:
        st.capSession.close()
        st.capReady = false
  closePenDevice()
  if st.failsafe != nil:
    st.failsafe.close()
  if st.audit != nil:
    st.audit.close()
  deinitLock(st.officeLock)
  deinitLock(st.uiaLock)
  deinitLock(st.desktopLock)
