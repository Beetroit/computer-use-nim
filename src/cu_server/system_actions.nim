## Safe, delayed, cancellable Windows system/power actions with single-use human approval challenges.
## Approval codes are NEVER returned in MCP JSON responses; printed to stderr and optionally shown
## in a non-blocking capture-excluded Win32 popup (WDA_EXCLUDEFROMCAPTURE).

import std/[locks, strutils, sysrand, tables, times]
import winim/lean
import winim/inc/[winbase, winuser, powrprof]
import nim_mcp/security
import nim_winuia/com as uiacom

const
  AllPowerActions* = ["lock_workstation", "sleep_pc", "hibernate_pc", "reboot_pc", "shutdown_pc"]
  ChallengeTtlSec = 60.0
  MaxChallengeAttempts = 3
  WdaExcludeFromCapture = DWORD(0x11)

proc interlockedDec(addend: ptr int32): int32 {.importc: "InterlockedDecrement", header: "<windows.h>", stdcall, gcsafe, raises: [].}

type
  PowerExecutorFn* = proc(action: string): string {.gcsafe, nimcall.}

  ApprovalChallenge = object
    id: string
    code: string
    action: string
    reason: string
    graceMs: int
    expiresAt: float
    attemptsLeft: int

  PendingTimerShared = object
    refCount: int32
    cancelEvent: HANDLE
    graceMs: int32
    actionBuf: array[64, char]
    actionLen: int32
    customExec: PowerExecutorFn

  PowerManagerObj* = object
    lock: Lock
    challenges: Table[string, ApprovalChallenge]
    activeCancelEvent: HANDLE
    activeAction: string
    activeThread: Thread[ptr PendingTimerShared]
    hasActiveThread: bool
    executor*: PowerExecutorFn
    showPopup*: bool
    defaultGraceMs*: int

  PowerManager* = ref PowerManagerObj

proc releaseTimerShared(s: ptr PendingTimerShared) {.gcsafe, raises: [].} =
  if s != nil and interlockedDec(addr s.refCount) == 0:
    if s.cancelEvent != 0:
      discard CloseHandle(s.cancelEvent)
    deallocShared(s)

proc isValidPowerAction*(action: string): bool {.gcsafe.} =
  action in AllPowerActions

proc enableShutdownPrivilege(): bool {.gcsafe.} =
  var hToken: HANDLE = 0
  if OpenProcessToken(GetCurrentProcess(), DWORD(TOKEN_ADJUST_PRIVILEGES or TOKEN_QUERY), addr hToken) == 0:
    return false
  defer: discard CloseHandle(hToken)
  var luid: LUID
  let privName = uiacom.toBstr("SeShutdownPrivilege")
  if LookupPrivilegeValueW(nil, cast[LPCWSTR](privName.raw), addr luid) == 0:
    return false
  var tp: TOKEN_PRIVILEGES
  tp.PrivilegeCount = 1
  tp.Privileges[0].Luid = luid
  tp.Privileges[0].Attributes = DWORD(SE_PRIVILEGE_ENABLED)
  AdjustTokenPrivileges(hToken, 0, addr tp, DWORD(sizeof(TOKEN_PRIVILEGES)), nil, nil) != 0

proc executeOsPowerAction(action: string) {.gcsafe.} =
  case action
  of "lock_workstation":
    discard LockWorkStation()
  of "sleep_pc":
    discard SetSuspendState(0, 0, 0)
  of "hibernate_pc":
    discard SetSuspendState(1, 0, 0)
  of "reboot_pc":
    discard enableShutdownPrivilege()
    discard ExitWindowsEx(UINT(EWX_REBOOT or EWX_FORCEIFHUNG), cast[DWORD](0x80040002'u32))
  of "shutdown_pc":
    discard enableShutdownPrivilege()
    discard ExitWindowsEx(UINT(EWX_POWEROFF or EWX_FORCEIFHUNG), cast[DWORD](0x80040002'u32))
  else:
    discard

proc timerThreadProc(s: ptr PendingTimerShared) {.thread.} =
  let wr = WaitForSingleObject(s.cancelEvent, DWORD(max(0, s.graceMs)))
  if wr == WAIT_TIMEOUT:
    var act = newString(clamp(int(s.actionLen), 0, s.actionBuf.len))
    if act.len > 0:
      copyMem(addr act[0], addr s.actionBuf[0], act.len)
    if s.customExec != nil:
      try:
        discard s.customExec(act)
      except Exception:
        discard
    else:
      executeOsPowerAction(act)
  releaseTimerShared(s)

# ---------------------------------------------------------------------------
# Capture-excluded Win32 popup for human approval codes (WDA_EXCLUDEFROMCAPTURE)
# ---------------------------------------------------------------------------

type
  PopupPayload = object
    title: array[128, char]
    body: array[512, char]

proc popupThreadProc(p: ptr PopupPayload) {.thread.} =
  let titleStr = $cast[cstring](addr p.title[0])
  let bodyStr = $cast[cstring](addr p.body[0])
  deallocShared(p)
  let tW = uiacom.toBstr(titleStr)
  let bW = uiacom.toBstr(bodyStr)
  # Create a tiny topmost capture-excluded window showing the code for ~30s or until closed.
  let clsW = uiacom.toBstr("STATIC")
  let hw = CreateWindowExW(
    DWORD(WS_EX_TOPMOST or WS_EX_TOOLWINDOW),
    cast[LPCWSTR](clsW.raw),
    cast[LPCWSTR](bW.raw),
    DWORD(WS_POPUP or WS_CAPTION or WS_SYSMENU or WS_VISIBLE or SS_LEFT),
    60, 60, 420, 150,
    0, 0, GetModuleHandleW(nil), nil
  )
  if hw != 0:
    discard SetWindowTextW(hw, cast[LPCWSTR](bW.raw))
    discard SetWindowDisplayAffinity(hw, WdaExcludeFromCapture)
    let endAt = int64(GetTickCount64()) + 30000
    var msg: MSG
    while int64(GetTickCount64()) < endAt and IsWindow(hw) != 0:
      while PeekMessageW(addr msg, 0, 0, 0, PM_REMOVE) != 0:
        discard TranslateMessage(addr msg)
        discard DispatchMessageW(addr msg)
      Sleep(50)
    if IsWindow(hw) != 0:
      discard DestroyWindow(hw)
  discard tW

proc showApprovalBanner(challenge: ApprovalChallenge, showPopup: bool) {.gcsafe.} =
  let line = "[APPROVAL REQUIRED] action=" & challenge.action &
             " id=" & challenge.id &
             " code=" & challenge.code &
             " ttl=" & $int(ChallengeTtlSec) & "s" &
             (if challenge.reason.len > 0: " reason=\"" & challenge.reason & "\"" else: "")
  stderr.writeLine(line)
  stderr.flushFile()
  if showPopup:
    let p = cast[ptr PopupPayload](allocShared0(sizeof(PopupPayload)))
    let t = "System Action Approval"
    let b = "Action: " & challenge.action & "\nCode: " & challenge.code &
            "\nExpires in " & $int(ChallengeTtlSec) & "s\nReason: " & challenge.reason
    copyMem(addr p.title[0], unsafeAddr t[0], min(t.len, p.title.len - 1))
    copyMem(addr p.body[0], unsafeAddr b[0], min(b.len, p.body.len - 1))
    var th: Thread[ptr PopupPayload]
    createThread(th, popupThreadProc, p)

proc generatePin6(): string =
  var b: array[4, byte]
  if not urandom(b):
    raise newException(OSError, "OS CSPRNG failed.")
  let num = (uint32(b[0]) or (uint32(b[1]) shl 8) or (uint32(b[2]) shl 16) or (uint32(b[3]) shl 24)) mod 1_000_000'u32
  result = align($num, 6, '0')

proc newPowerManager*(defaultGraceMs: int = 1500, showPopup: bool = true,
                      executor: PowerExecutorFn = nil): PowerManager =
  result = PowerManager(
    challenges: initTable[string, ApprovalChallenge](),
    defaultGraceMs: max(250, defaultGraceMs),
    showPopup: showPopup,
    executor: executor
  )
  initLock(result.lock)

proc pruneExpiredLocked(pm: PowerManager, nowSec: float) {.gcsafe.} =
  var expired: seq[string] = @[]
  for id, ch in pm.challenges:
    if nowSec >= ch.expiresAt or ch.attemptsLeft <= 0:
      expired.add(id)
  for id in expired:
    pm.challenges.del(id)

proc createChallenge*(pm: PowerManager, action, reason: string,
                      graceMs: int = 0): tuple[id: string, expiresInSec: int, action: string] {.gcsafe.} =
  let normAct = action.strip().toLowerAscii()
  if not isValidPowerAction(normAct):
    raise newException(ValueError, "Unknown system action: " & action)
  let cid = generateToken(16)[0 ..< 12]
  let pin = generatePin6()
  let effGrace = if graceMs > 0: max(250, graceMs) else: pm.defaultGraceMs
  let ch = ApprovalChallenge(
    id: cid,
    code: pin,
    action: normAct,
    reason: reason.strip(),
    graceMs: effGrace,
    expiresAt: epochTime() + ChallengeTtlSec,
    attemptsLeft: MaxChallengeAttempts
  )
  {.gcsafe.}:
    withLock pm.lock:
      pm.pruneExpiredLocked(epochTime())
      pm.challenges[cid] = ch
  showApprovalBanner(ch, pm.showPopup)
  (id: cid, expiresInSec: int(ChallengeTtlSec), action: normAct)

proc verifyAndConsumeChallenge*(pm: PowerManager, challengeId, code: string): tuple[ok: bool, action: string, graceMs: int, err: string] {.gcsafe.} =
  let nowSec = epochTime()
  {.gcsafe.}:
    withLock pm.lock:
      pm.pruneExpiredLocked(nowSec)
      if challengeId notin pm.challenges:
        return (false, "", 0, "Challenge not found or expired.")
      let ch = pm.challenges[challengeId]
      if constantTimeEquals(code.strip(), ch.code):
        pm.challenges.del(challengeId)
        return (true, ch.action, ch.graceMs, "")
      dec pm.challenges[challengeId].attemptsLeft
      let left = pm.challenges[challengeId].attemptsLeft
      if left <= 0:
        pm.challenges.del(challengeId)
        return (false, "", 0, "Invalid code. Challenge invalidated after max attempts.")
      return (false, "", 0, "Invalid code. Attempts remaining: " & $left)

proc cancelPending*(pm: PowerManager): tuple[cancelled: bool, action: string] {.gcsafe.} =
  if pm == nil:
    return (false, "")
  {.gcsafe.}:
    withLock pm.lock:
      # Also wipe all outstanding approval challenges on emergency cancel.
      pm.challenges.clear()
      if pm.activeCancelEvent != 0:
        discard SetEvent(pm.activeCancelEvent)
        discard CloseHandle(pm.activeCancelEvent)
        pm.activeCancelEvent = 0
        let act = pm.activeAction
        pm.activeAction = ""
        return (true, act)
  (false, "")

proc cancelPendingSafe*(pm: PowerManager) {.gcsafe, raises: [].} =
  try:
    discard pm.cancelPending()
  except Exception:
    discard

proc hasPending*(pm: PowerManager): tuple[pending: bool, action: string] {.gcsafe.} =
  if pm == nil:
    return (false, "")
  {.gcsafe.}:
    withLock pm.lock:
      result = (pm.activeCancelEvent != 0, pm.activeAction)

proc schedulePowerAction*(pm: PowerManager, action: string, graceMs: int = 0) {.gcsafe.} =
  let normAct = action.strip().toLowerAscii()
  if not isValidPowerAction(normAct):
    raise newException(ValueError, "Unknown system action: " & action)
  let effGrace = if graceMs > 0: max(250, graceMs) else: pm.defaultGraceMs

  let cancelEv = CreateEventW(nil, TRUE, FALSE, nil)
  var dupEv: HANDLE = 0
  discard DuplicateHandle(GetCurrentProcess(), cancelEv, GetCurrentProcess(), addr dupEv, 0, 0, DUPLICATE_SAME_ACCESS)

  {.gcsafe.}:
    withLock pm.lock:
      if pm.activeCancelEvent != 0:
        discard SetEvent(pm.activeCancelEvent)
        discard CloseHandle(pm.activeCancelEvent)
      pm.activeCancelEvent = cancelEv
      pm.activeAction = normAct

  let s = cast[ptr PendingTimerShared](allocShared0(sizeof(PendingTimerShared)))
  s.refCount = 1
  s.cancelEvent = dupEv
  s.graceMs = int32(effGrace)
  s.actionLen = int32(min(normAct.len, s.actionBuf.len))
  if s.actionLen > 0:
    copyMem(addr s.actionBuf[0], unsafeAddr normAct[0], int(s.actionLen))
  s.customExec = pm.executor

  if pm.hasActiveThread:
    joinThread(pm.activeThread)
    pm.hasActiveThread = false
  createThread(pm.activeThread, timerThreadProc, s)
  pm.hasActiveThread = true
