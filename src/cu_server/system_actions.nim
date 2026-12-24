## Safe, delayed, cancellable Windows system/power actions with single-use human approval challenges.
## Approval codes are NEVER returned in MCP JSON responses; printed to stderr and optionally shown
## in a non-blocking capture-excluded Win32 popup (WDA_EXCLUDEFROMCAPTURE applied BEFORE ShowWindow).

import std/[locks, strutils, sysrand, tables, times]
import winim/lean
import winim/inc/[winbase, winuser, powrprof]
import nim_mcp/security

const
  AllPowerActions* = ["lock_workstation", "sleep_pc", "hibernate_pc", "reboot_pc", "shutdown_pc"]
  ChallengeTtlSec = 60.0
  MaxChallengeAttempts = 3
  MaxActiveChallenges = 5
  WdaExcludeFromCapture = DWORD(0x11)

proc interlockedDec(addend: ptr int32): int32 {.importc: "InterlockedDecrement", header: "<windows.h>", stdcall, gcsafe, raises: [].}
proc interlockedXchg(target: ptr int32, val: int32): int32 {.importc: "InterlockedExchange", header: "<windows.h>", stdcall, gcsafe, raises: [].}
proc interlockedOr(target: ptr int32, val: int32): int32 {.importc: "InterlockedOr", header: "<windows.h>", stdcall, gcsafe, raises: [].}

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
    completed: int32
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
    activeShared: ptr PendingTimerShared
    activeThread: Thread[ptr PendingTimerShared]
    hasActiveThread: bool
    closed: bool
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

proc utf8ToWideBuf(src: cstring, srcLen: int32, dst: ptr WCHAR, dstCap: int32): int32 {.gcsafe, raises: [].} =
  if dstCap <= 0:
    return 0
  if srcLen <= 0:
    cast[ptr UncheckedArray[WCHAR]](dst)[0] = WCHAR(0)
    return 0
  let n = MultiByteToWideChar(UINT(CP_UTF8), 0, cast[LPCCH](src), srcLen, cast[LPWSTR](dst), dstCap - 1)
  if n >= 0 and n < dstCap:
    cast[ptr UncheckedArray[WCHAR]](dst)[n] = WCHAR(0)
    return n
  cast[ptr UncheckedArray[WCHAR]](dst)[0] = WCHAR(0)
  0

proc enableShutdownPrivilege(): bool {.gcsafe.} =
  var hToken: HANDLE = 0
  if OpenProcessToken(GetCurrentProcess(), DWORD(TOKEN_ADJUST_PRIVILEGES or TOKEN_QUERY), addr hToken) == 0:
    return false
  defer: discard CloseHandle(hToken)
  var luid: LUID
  var privW: array[64, WCHAR]
  let privName = "SeShutdownPrivilege"
  discard utf8ToWideBuf(privName.cstring, int32(privName.len), addr privW[0], int32(privW.len))
  if LookupPrivilegeValueW(nil, cast[LPCWSTR](addr privW[0]), addr luid) == 0:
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
  discard interlockedXchg(addr s.completed, 1)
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

type
  PopupPayload = object
    title: array[128, char]
    titleLen: int32
    body: array[512, char]
    bodyLen: int32

proc popupWinThreadProc(lpParam: LPVOID): DWORD {.stdcall, gcsafe, raises: [].} =
  let p = cast[ptr PopupPayload](lpParam)
  if p == nil:
    return 0

  var titleW: array[128, WCHAR]
  var bodyW: array[512, WCHAR]
  var clsW: array[16, WCHAR]
  discard utf8ToWideBuf(cast[cstring](addr p.title[0]), p.titleLen, addr titleW[0], int32(titleW.len))
  discard utf8ToWideBuf(cast[cstring](addr p.body[0]), p.bodyLen, addr bodyW[0], int32(bodyW.len))
  let clsAscii = "STATIC"
  discard utf8ToWideBuf(clsAscii.cstring, int32(clsAscii.len), addr clsW[0], int32(clsW.len))
  deallocShared(p)

  # Create HIDDEN first (no WS_VISIBLE), apply WDA_EXCLUDEFROMCAPTURE, THEN show!
  let hw = CreateWindowExW(
    DWORD(WS_EX_TOPMOST or WS_EX_TOOLWINDOW or WS_EX_NOACTIVATE),
    cast[LPCWSTR](addr clsW[0]),
    cast[LPCWSTR](addr titleW[0]),
    DWORD(WS_POPUP or WS_CAPTION or WS_BORDER or SS_LEFT),
    60, 60, 440, 165,
    0, 0, GetModuleHandleW(nil), nil
  )
  if hw != 0:
    discard SetWindowDisplayAffinity(hw, WdaExcludeFromCapture)
    let hBody = CreateWindowExW(
      0,
      cast[LPCWSTR](addr clsW[0]),
      cast[LPCWSTR](addr bodyW[0]),
      DWORD(WS_CHILD or WS_VISIBLE or SS_LEFT),
      14, 12, 404, 115,
      hw, 0, GetModuleHandleW(nil), nil
    )
    discard hBody
    discard ShowWindow(hw, SW_SHOWNOACTIVATE)
    discard UpdateWindow(hw)
    let endAt = int64(GetTickCount64()) + 30000
    var msg: MSG
    while int64(GetTickCount64()) < endAt and IsWindow(hw) != 0:
      while PeekMessageW(addr msg, 0, 0, 0, PM_REMOVE) != 0:
        discard TranslateMessage(addr msg)
        discard DispatchMessageW(addr msg)
      Sleep(50)
    if IsWindow(hw) != 0:
      discard DestroyWindow(hw)
  0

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
    p.titleLen = int32(min(t.len, p.title.len - 1))
    p.bodyLen = int32(min(b.len, p.body.len - 1))
    if p.titleLen > 0:
      copyMem(addr p.title[0], unsafeAddr t[0], int(p.titleLen))
    if p.bodyLen > 0:
      copyMem(addr p.body[0], unsafeAddr b[0], int(p.bodyLen))
    let hTh = CreateThread(nil, 0, popupWinThreadProc, p, 0, nil)
    if hTh != 0:
      discard CloseHandle(hTh)
    else:
      deallocShared(p)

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

proc cleanupCompletedLocked(pm: PowerManager) {.gcsafe.} =
  if pm.activeShared != nil and interlockedOr(addr pm.activeShared.completed, 0) != 0:
    if pm.activeCancelEvent != 0:
      discard CloseHandle(pm.activeCancelEvent)
      pm.activeCancelEvent = 0
    pm.activeAction = ""
    releaseTimerShared(pm.activeShared)
    pm.activeShared = nil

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
      if pm.challenges.len >= MaxActiveChallenges:
        raise newException(ValueError, "Too many active approval challenges. Wait or call cancel_pending_power_action.")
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
  if pm == nil or pm.closed:
    return (false, "")
  {.gcsafe.}:
    withLock pm.lock:
      pm.cleanupCompletedLocked()
      pm.challenges.clear()
      if pm.activeCancelEvent != 0:
        discard SetEvent(pm.activeCancelEvent)
        discard CloseHandle(pm.activeCancelEvent)
        pm.activeCancelEvent = 0
        let act = pm.activeAction
        pm.activeAction = ""
        if pm.activeShared != nil:
          releaseTimerShared(pm.activeShared)
          pm.activeShared = nil
        return (true, act)
  (false, "")

proc cancelPendingSafe*(pm: PowerManager) {.gcsafe, raises: [].} =
  try:
    discard pm.cancelPending()
  except Exception:
    discard

proc hasPending*(pm: PowerManager): tuple[pending: bool, action: string] {.gcsafe.} =
  if pm == nil or pm.closed:
    return (false, "")
  {.gcsafe.}:
    withLock pm.lock:
      pm.cleanupCompletedLocked()
      result = (pm.activeCancelEvent != 0, pm.activeAction)

proc schedulePowerAction*(pm: PowerManager, action: string, graceMs: int = 0) {.gcsafe.} =
  let normAct = action.strip().toLowerAscii()
  if not isValidPowerAction(normAct):
    raise newException(ValueError, "Unknown system action: " & action)
  let effGrace = if graceMs > 0: max(250, graceMs) else: pm.defaultGraceMs

  let cancelEv = CreateEventW(nil, TRUE, FALSE, nil)
  if cancelEv == 0:
    raise newException(OSError, "CreateEventW failed for power timer.")
  var dupEv: HANDLE = 0
  if DuplicateHandle(GetCurrentProcess(), cancelEv, GetCurrentProcess(), addr dupEv, 0, 0, DUPLICATE_SAME_ACCESS) == 0:
    discard CloseHandle(cancelEv)
    raise newException(OSError, "DuplicateHandle failed for power timer.")

  let s = cast[ptr PendingTimerShared](allocShared0(sizeof(PendingTimerShared)))
  s.refCount = 2
  s.cancelEvent = dupEv
  s.graceMs = int32(effGrace)
  s.actionLen = int32(min(normAct.len, s.actionBuf.len))
  if s.actionLen > 0:
    copyMem(addr s.actionBuf[0], unsafeAddr normAct[0], int(s.actionLen))
  s.customExec = pm.executor

  {.gcsafe.}:
    withLock pm.lock:
      if pm.activeCancelEvent != 0:
        discard SetEvent(pm.activeCancelEvent)
        discard CloseHandle(pm.activeCancelEvent)
        pm.activeCancelEvent = 0
      if pm.activeShared != nil:
        releaseTimerShared(pm.activeShared)
        pm.activeShared = nil
      if pm.hasActiveThread:
        joinThread(pm.activeThread)
        pm.hasActiveThread = false
      pm.activeCancelEvent = cancelEv
      pm.activeAction = normAct
      pm.activeShared = s
      createThread(pm.activeThread, timerThreadProc, s)
      pm.hasActiveThread = true

proc close*(pm: PowerManager) =
  if pm == nil or pm.closed:
    return
  discard pm.cancelPending()
  {.gcsafe.}:
    withLock pm.lock:
      if pm.hasActiveThread:
        joinThread(pm.activeThread)
        pm.hasActiveThread = false
      if pm.activeShared != nil:
        releaseTimerShared(pm.activeShared)
        pm.activeShared = nil
      pm.closed = true
  deinitLock(pm.lock)
