## Hardware emergency failsafe: top-left corner cursor guard + Ctrl+Alt+Shift+Esc global hotkey.

import winim/lean

const
  HotkeyId = 1'i32
  ModControlAltShift = UINT(MOD_CONTROL or MOD_ALT or MOD_SHIFT or MOD_NOREPEAT)
  CornerThresholdPx = 2'i32

proc interlockedDec(addend: ptr int32): int32 {.importc: "InterlockedDecrement", header: "<windows.h>", stdcall, gcsafe, raises: [].}
proc interlockedXchg(target: ptr int32, val: int32): int32 {.importc: "InterlockedExchange", header: "<windows.h>", stdcall, gcsafe, raises: [].}

type
  FailsafeCancelFn* = proc() {.gcsafe, raises: [].}

  FailsafeShared = object
    refCount: int32
    tripped: int32
    stopping: int32
    threadId: DWORD
    readyEvent: HANDLE
    hotkeyOk: int32
    onTrip: FailsafeCancelFn

  FailsafeObj* = object
    shared: ptr FailsafeShared
    thread: Thread[ptr FailsafeShared]
    threadStarted: bool
    cornerEnabled*: bool

  Failsafe* = ref FailsafeObj

proc releaseShared(s: ptr FailsafeShared) {.gcsafe, raises: [].} =
  if s != nil and interlockedDec(addr s.refCount) == 0:
    if s.readyEvent != 0:
      discard CloseHandle(s.readyEvent)
    deallocShared(s)

proc tripShared(s: ptr FailsafeShared) {.gcsafe, raises: [].} =
  if s == nil:
    return
  discard interlockedXchg(addr s.tripped, 1)
  if s.onTrip != nil:
    s.onTrip()

proc hotkeyThreadProc(s: ptr FailsafeShared) {.thread.} =
  s.threadId = GetCurrentThreadId()
  let ok = RegisterHotKey(0, HotkeyId, ModControlAltShift, UINT(VK_ESCAPE))
  s.hotkeyOk = if ok != 0: 1 else: 0
  discard SetEvent(s.readyEvent)

  if ok != 0:
    var msg: MSG
    while s.stopping == 0:
      let res = GetMessageW(addr msg, 0, 0, 0)
      if res <= 0:
        break
      if msg.message == WM_HOTKEY and msg.wParam == WPARAM(HotkeyId):
        tripShared(s)
      elif msg.message == WM_QUIT:
        break
    discard UnregisterHotKey(0, HotkeyId)

  releaseShared(s)

proc newFailsafe*(startHotkeyThread: bool = true, cornerEnabled: bool = true,
                  onTrip: FailsafeCancelFn = nil): Failsafe =
  let s = cast[ptr FailsafeShared](allocShared0(sizeof(FailsafeShared)))
  s.refCount = if startHotkeyThread: 2 else: 1
  s.readyEvent = CreateEventW(nil, TRUE, FALSE, nil)
  s.onTrip = onTrip
  result = Failsafe(shared: s, cornerEnabled: cornerEnabled)
  if startHotkeyThread:
    result.threadStarted = true
    createThread(result.thread, hotkeyThreadProc, s)
    discard WaitForSingleObject(s.readyEvent, 2000)

proc isTripped*(fs: Failsafe): bool {.gcsafe.} =
  if fs == nil or fs.shared == nil:
    return false
  fs.shared.tripped != 0

proc hotkeyRegistered*(fs: Failsafe): bool {.gcsafe.} =
  if fs == nil or fs.shared == nil:
    return false
  fs.shared.hotkeyOk != 0

proc trip*(fs: Failsafe) {.gcsafe.} =
  if fs != nil and fs.shared != nil:
    tripShared(fs.shared)

proc reset*(fs: Failsafe) {.gcsafe.} =
  if fs != nil and fs.shared != nil:
    discard interlockedXchg(addr fs.shared.tripped, 0)

proc isCornerPosition*(x, y: int32): bool {.inline, gcsafe.} =
  x <= CornerThresholdPx and y <= CornerThresholdPx and x >= -CornerThresholdPx and y >= -CornerThresholdPx

proc checkAndGuard*(fs: Failsafe) {.gcsafe.} =
  ## Raises CatchableError if failsafe is already tripped or cursor is in the primary top-left corner.
  if fs == nil:
    return
  if fs.isTripped:
    raise newException(CatchableError, "Emergency failsafe is tripped. Call reset_failsafe to resume.")
  if fs.cornerEnabled:
    var pt: POINT
    if GetCursorPos(addr pt) != 0 and isCornerPosition(int32(pt.x), int32(pt.y)):
      fs.trip()
      raise newException(CatchableError, "Emergency corner failsafe triggered at top-left (" & $pt.x & "," & $pt.y & "). Call reset_failsafe to resume.")

proc close*(fs: Failsafe) =
  if fs == nil or fs.shared == nil:
    return
  discard interlockedXchg(addr fs.shared.stopping, 1)
  if fs.threadStarted:
    if fs.shared.threadId != 0:
      discard PostThreadMessageW(fs.shared.threadId, WM_QUIT, 0, 0)
    joinThread(fs.thread)
    fs.threadStarted = false
  releaseShared(fs.shared)
  fs.shared = nil
