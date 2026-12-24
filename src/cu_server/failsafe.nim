## Hardware emergency failsafe + Raw Input violent mouse-shake takeover +
## lock-free decoupled WH_KEYBOARD_LL remappable global hotkeys.
##
## Architecture (zero OS input lag, zero ORC cross-thread races):
##   1. Win32 Raw Input (`WM_INPUT` + `RIDEV_INPUTSINK` on a hidden HWND_MESSAGE window)
##      feeds relative hardware mouse deltas (`hDevice != nil`) into ShakeDetector.
##      Synthetic SendInput events have `hDevice == nil` and are 100% ignored.
##      Works even when the cursor is slammed against a monitor edge!
##   2. `WH_KEYBOARD_LL` hook callback ONLY pushes a 16-byte POD RawKeyEvent into a
##      lock-free SPSC ring buffer and posts `WM_APP_KEY_EVENT` — returning in <5 µs
##      with zero locks, zero heap allocations, and zero user callbacks inside the hook.
##   3. Off-hook message-pump thread drains RawKeyEvents, updates HotkeyMatcher, and
##      safely invokes callbacks.
##   4. Virtual-desktop-safe top-left corner check (outermost virtual screen corner,
##      never the bezel `(0, 0)` between dual monitors when secondary is at x < 0).

import std/[json, locks]
import winim/lean
import ./[hotkeys, shake_detector]

const
  HotkeyId = 1'i32
  ModControlAltShift = UINT(MOD_CONTROL or MOD_ALT or MOD_SHIFT or MOD_NOREPEAT)
  CornerThresholdPx = 2'i32
  WmAppReloadCfg = UINT(WM_APP + 1)
  WmAppKeyEvent = UINT(WM_APP + 2)
  LlkhfInjectedMask = 0x00000012'u32 ## LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED
  KeyRingSize = 64
  KeyRingMask = KeyRingSize - 1
  HidUsagePageGeneric = 0x01'u16
  HidUsageGenericMouse = 0x02'u16

proc interlockedDec(addend: ptr int32): int32 {.importc: "InterlockedDecrement", header: "<windows.h>", stdcall, gcsafe, raises: [].}
proc interlockedInc(addend: ptr int32): int32 {.importc: "InterlockedIncrement", header: "<windows.h>", stdcall, gcsafe, raises: [].}
proc interlockedXchg(target: ptr int32, val: int32): int32 {.importc: "InterlockedExchange", header: "<windows.h>", stdcall, gcsafe, raises: [].}
proc interlockedOr(target: ptr int32, val: int32): int32 {.importc: "InterlockedOr", header: "<windows.h>", stdcall, gcsafe, raises: [].}

type
  FailsafeCancelFn* = proc() {.gcsafe, raises: [].}
  FailsafeHotkeyFn* = proc(ev: HotkeyEvent) {.gcsafe, raises: [].}

  FailsafeTripReason* = enum
    ftrNone = "none"
    ftrHotkey = "hotkey"
    ftrCorner = "corner"
    ftrMouseShake = "mouse_shake"
    ftrManual = "manual"

  RawKeyEvent = object
    vk: int32
    isDown: int32
    timestampMs: int64

  # POD-only shared state allocated via allocShared0 (NO GC-managed seq/string inside!)
  FailsafeShared = object
    refCount: int32
    tripped: int32
    tripReason: int32
    stopping: int32
    eventSeq: int32
    threadId: DWORD
    readyEvent: HANDLE
    hotkeyOk: int32
    rawInputOk: int32
    keyHookOk: int32
    onTrip: FailsafeCancelFn
    onHotkey: FailsafeHotkeyFn
    cfgLock: Lock
    shakeCfg: ShakeConfig
    lastShake: ShakeEvent
    # Lock-free SPSC ring buffer written strictly by WH_KEYBOARD_LL, read by hook pump thread
    keyHead: int32
    keyTail: int32
    keyRing: array[KeyRingSize, RawKeyEvent]
    # Config swap slot (JSON string copied via plain C buffer to avoid cross-thread ORC seq races)
    pendingBindingsLen: int32
    pendingBindingsBuf: array[4096, char]
    pendingBindingsDirty: int32

  FailsafeObj* = object
    shared: ptr FailsafeShared
    thread: Thread[ptr FailsafeShared]
    threadStarted: bool
    cornerEnabled*: bool
    bindingsLock: Lock
    bindingsCache: seq[HotkeyBinding]

  Failsafe* = ref FailsafeObj

var
  gHookShared {.threadvar.}: ptr FailsafeShared
  gShakeDet {.threadvar.}: ShakeDetector
  gKeyMatcher {.threadvar.}: HotkeyMatcher

proc loadAtomic(p: ptr int32): int32 {.inline, gcsafe, raises: [].} =
  interlockedOr(p, 0)

proc releaseShared(s: ptr FailsafeShared) {.gcsafe, raises: [].} =
  if s != nil and interlockedDec(addr s.refCount) == 0:
    if s.readyEvent != 0:
      discard CloseHandle(s.readyEvent)
    deinitLock(s.cfgLock)
    deallocShared(s)

proc tripShared(s: ptr FailsafeShared, reason: FailsafeTripReason) {.gcsafe, raises: [].} =
  if s == nil:
    return
  discard interlockedXchg(addr s.tripReason, int32(ord(reason)))
  let prev = interlockedXchg(addr s.tripped, 1)
  discard interlockedInc(addr s.eventSeq)
  if prev == 0 and s.onTrip != nil:
    s.onTrip()
  elif s.onTrip != nil and reason == ftrHotkey:
    s.onTrip()

proc isCornerPosition*(x, y: int32, virtualLeft: int32 = 0, virtualTop: int32 = 0): bool {.inline, gcsafe.} =
  x >= (virtualLeft - CornerThresholdPx) and x <= (virtualLeft + CornerThresholdPx) and
    y >= (virtualTop - CornerThresholdPx) and y <= (virtualTop + CornerThresholdPx)

# ---------------------------------------------------------------------------
# Ultra-fast WH_KEYBOARD_LL hook (zero lock, zero alloc, zero callback!)
# ---------------------------------------------------------------------------

proc lowLevelKeyProc(nCode: int32, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall, gcsafe.} =
  if nCode == HC_ACTION and gHookShared != nil:
    let isDown = wParam == WPARAM(WM_KEYDOWN) or wParam == WPARAM(WM_SYSKEYDOWN)
    let isUp = wParam == WPARAM(WM_KEYUP) or wParam == WPARAM(WM_SYSKEYUP)
    if isDown or isUp:
      let kb = cast[ptr KBDLLHOOKSTRUCT](lParam)
      if (uint32(kb.flags) and LlkhfInjectedMask) == 0'u32:
        let head = loadAtomic(addr gHookShared.keyHead)
        let tail = loadAtomic(addr gHookShared.keyTail)
        if (head - tail) < KeyRingSize:
          gHookShared.keyRing[head and KeyRingMask] = RawKeyEvent(
            vk: int32(kb.vkCode),
            isDown: (if isDown: 1'i32 else: 0'i32),
            timestampMs: int64(kb.time)
          )
          discard interlockedXchg(addr gHookShared.keyHead, head + 1)
          discard PostThreadMessageW(gHookShared.threadId, WmAppKeyEvent, 0, 0)
  CallNextHookEx(0, nCode, wParam, lParam)

# ---------------------------------------------------------------------------
# Raw Input hidden message-only window procedure (hardware-only mouse deltas)
# ---------------------------------------------------------------------------

proc rawInputWndProc(hw: HWND, msg: UINT, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall, gcsafe.} =
  if msg == WM_INPUT and gHookShared != nil:
    var raw: RAWINPUT
    var sz = UINT(sizeof(RAWINPUT))
    let got = GetRawInputData(cast[HRAWINPUT](lParam), RID_INPUT, addr raw, addr sz, UINT(sizeof(RAWINPUTHEADER)))
    if got != cast[UINT](-1) and got >= UINT(sizeof(RAWINPUTHEADER)):
      # CRITICAL: physical hardware mice have non-null hDevice; synthetic SendInput has hDevice == 0!
      if raw.header.dwType == DWORD(RIM_TYPEMOUSE) and raw.header.hDevice != 0:
        if (raw.data.mouse.usFlags and USHORT(MOUSE_MOVE_ABSOLUTE)) == 0'u16:
          let dx = int32(raw.data.mouse.lLastX)
          let dy = int32(raw.data.mouse.lLastY)
          if dx != 0 or dy != 0:
            let nowMs = int64(GetTickCount64())
            let ev = gShakeDet.feedDelta(dx, dy, nowMs)
            if ev.triggered:
              {.gcsafe.}:
                withLock gHookShared.cfgLock:
                  gHookShared.lastShake = ev
              tripShared(gHookShared, ftrMouseShake)
    return 0
  DefWindowProcW(hw, msg, wParam, lParam)

proc drainKeyRing(s: ptr FailsafeShared) {.gcsafe.} =
  while true:
    let tail = loadAtomic(addr s.keyTail)
    let head = loadAtomic(addr s.keyHead)
    if tail == head:
      break
    let rawEv = s.keyRing[tail and KeyRingMask]
    discard interlockedXchg(addr s.keyTail, tail + 1)
    try:
      let events = gKeyMatcher.processKeyEvent(rawEv.vk, rawEv.isDown != 0, rawEv.timestampMs)
      for ev in events:
        discard interlockedInc(addr s.eventSeq)
        if ev.action == "failsafe_trip" and ev.kind in {heTriggered, hePressed}:
          tripShared(s, ftrHotkey)
        elif ev.action == "failsafe_reset" and ev.kind in {heTriggered, hePressed}:
          discard interlockedXchg(addr s.tripped, 0)
          discard interlockedXchg(addr s.tripReason, int32(ord(ftrNone)))
        if s.onHotkey != nil:
          s.onHotkey(ev)
    except Exception:
      discard

proc reloadThreadLocalConfig(s: ptr FailsafeShared) {.gcsafe.} =
  var newShake: ShakeConfig
  var bindingsJson = ""
  {.gcsafe.}:
    withLock s.cfgLock:
      newShake = s.shakeCfg
      if s.pendingBindingsDirty != 0 and s.pendingBindingsLen > 0:
        bindingsJson = newString(int(s.pendingBindingsLen))
        copyMem(addr bindingsJson[0], addr s.pendingBindingsBuf[0], int(s.pendingBindingsLen))
        s.pendingBindingsDirty = 0
  gShakeDet.setConfig(newShake)
  if bindingsJson.len > 0:
    try:
      let parsed = parseHotkeyConfigJson(parseJson(bindingsJson))
      gKeyMatcher.setBindings(parsed)
    except CatchableError:
      discard

proc registerRawMouseWindow(hMod: HINSTANCE): HWND {.gcsafe.} =
  let clsName = "CuNimRawInputSink"
  var wc: WNDCLASSW
  wc.lpfnWndProc = rawInputWndProc
  wc.hInstance = hMod
  let clsW = newWideCString(clsName)
  wc.lpszClassName = cast[LPCWSTR](clsW.toWideCString)
  discard RegisterClassW(addr wc)
  let hw = CreateWindowExW(0, cast[LPCWSTR](clsW.toWideCString), nil, 0, 0, 0, 0, 0, HWND_MESSAGE, 0, hMod, nil)
  if hw == 0:
    return 0
  var rid: RAWINPUTDEVICE
  rid.usUsagePage = HidUsagePageGeneric
  rid.usUsage = HidUsageGenericMouse
  rid.dwFlags = DWORD(RIDEV_INPUTSINK)
  rid.hwndTarget = hw
  if RegisterRawInputDevices(addr rid, 1, UINT(sizeof(RAWINPUTDEVICE))) == 0:
    discard DestroyWindow(hw)
    return 0
  hw

proc hotkeyThreadProc(s: ptr FailsafeShared) {.thread.} =
  s.threadId = GetCurrentThreadId()
  gHookShared = s
  gShakeDet = initShakeDetector(defaultShakeConfig())
  gKeyMatcher = initHotkeyMatcher(defaultHotkeyBindings())
  reloadThreadLocalConfig(s)

  let hMod = GetModuleHandleW(nil)
  let okHot = RegisterHotKey(0, HotkeyId, ModControlAltShift, UINT(hotkeys.VkEscape))
  let hRawWnd = registerRawMouseWindow(hMod)
  let hKeyHook = SetWindowsHookExW(WH_KEYBOARD_LL, lowLevelKeyProc, hMod, 0)

  discard interlockedXchg(addr s.hotkeyOk, if okHot != 0 or hKeyHook != 0: 1 else: 0)
  discard interlockedXchg(addr s.rawInputOk, if hRawWnd != 0: 1 else: 0)
  discard interlockedXchg(addr s.keyHookOk, if hKeyHook != 0: 1 else: 0)
  discard SetEvent(s.readyEvent)

  if okHot != 0 or hRawWnd != 0 or hKeyHook != 0:
    var msg: MSG
    while loadAtomic(addr s.stopping) == 0:
      let res = GetMessageW(addr msg, 0, 0, 0)
      if res <= 0:
        break
      if msg.message == WmAppKeyEvent:
        drainKeyRing(s)
      elif msg.message == WM_HOTKEY and msg.wParam == WPARAM(HotkeyId):
        tripShared(s, ftrHotkey)
      elif msg.message == WmAppReloadCfg:
        reloadThreadLocalConfig(s)
      elif msg.message == WM_QUIT:
        break
      else:
        discard TranslateMessage(addr msg)
        discard DispatchMessageW(addr msg)

  if hKeyHook != 0:
    discard UnhookWindowsHookEx(hKeyHook)
  if hRawWnd != 0:
    discard DestroyWindow(hRawWnd)
  if okHot != 0:
    discard UnregisterHotKey(0, HotkeyId)
  gHookShared = nil
  releaseShared(s)

proc writePendingBindingsLocked(s: ptr FailsafeShared, bindings: openArray[HotkeyBinding]) {.gcsafe.} =
  let raw = $bindings.toJson()
  let n = min(raw.len, s.pendingBindingsBuf.len)
  if n > 0:
    copyMem(addr s.pendingBindingsBuf[0], unsafeAddr raw[0], n)
  s.pendingBindingsLen = int32(n)
  s.pendingBindingsDirty = 1

proc newFailsafe*(startHotkeyThread: bool = true,
                  cornerEnabled: bool = true,
                  onTrip: FailsafeCancelFn = nil,
                  shakeConfig: ShakeConfig = defaultShakeConfig(),
                  bindings: seq[HotkeyBinding] = defaultHotkeyBindings(),
                  onHotkey: FailsafeHotkeyFn = nil): Failsafe =
  let s = cast[ptr FailsafeShared](allocShared0(sizeof(FailsafeShared)))
  initLock(s.cfgLock)
  s.refCount = if startHotkeyThread: 2 else: 1
  s.readyEvent = CreateEventW(nil, TRUE, FALSE, nil)
  s.onTrip = onTrip
  s.onHotkey = onHotkey
  s.shakeCfg = sanitizeShakeConfig(shakeConfig)
  withLock s.cfgLock:
    writePendingBindingsLocked(s, bindings)
  result = Failsafe(shared: s, cornerEnabled: cornerEnabled, bindingsCache: bindings)
  initLock(result.bindingsLock)
  if startHotkeyThread:
    result.threadStarted = true
    createThread(result.thread, hotkeyThreadProc, s)
    discard WaitForSingleObject(s.readyEvent, 2000)

proc isTripped*(fs: Failsafe): bool {.gcsafe.} =
  fs != nil and fs.shared != nil and loadAtomic(addr fs.shared.tripped) != 0

proc getTripReason*(fs: Failsafe): FailsafeTripReason {.gcsafe.} =
  if fs == nil or fs.shared == nil:
    return ftrNone
  let raw = loadAtomic(addr fs.shared.tripReason)
  if raw >= ord(low(FailsafeTripReason)) and raw <= ord(high(FailsafeTripReason)):
    FailsafeTripReason(raw)
  else:
    ftrNone

proc hotkeyRegistered*(fs: Failsafe): bool {.gcsafe.} =
  fs != nil and fs.shared != nil and loadAtomic(addr fs.shared.hotkeyOk) != 0

proc rawInputShakeActive*(fs: Failsafe): bool {.gcsafe.} =
  fs != nil and fs.shared != nil and loadAtomic(addr fs.shared.rawInputOk) != 0

proc keyboardHookActive*(fs: Failsafe): bool {.gcsafe.} =
  fs != nil and fs.shared != nil and loadAtomic(addr fs.shared.keyHookOk) != 0

proc getEventSeq*(fs: Failsafe): int32 {.gcsafe.} =
  if fs == nil or fs.shared == nil: 0'i32 else: loadAtomic(addr fs.shared.eventSeq)

proc getShakeConfig*(fs: Failsafe): ShakeConfig {.gcsafe.} =
  if fs == nil or fs.shared == nil:
    return defaultShakeConfig()
  {.gcsafe.}:
    withLock fs.shared.cfgLock:
      result = fs.shared.shakeCfg

proc getLastShakeEvent*(fs: Failsafe): ShakeEvent {.gcsafe.} =
  if fs == nil or fs.shared == nil:
    return ShakeEvent()
  {.gcsafe.}:
    withLock fs.shared.cfgLock:
      result = fs.shared.lastShake

proc getHotkeyBindings*(fs: Failsafe): seq[HotkeyBinding] {.gcsafe.} =
  if fs == nil:
    return defaultHotkeyBindings()
  {.gcsafe.}:
    withLock fs.bindingsLock:
      result = fs.bindingsCache

proc updateShakeConfig*(fs: Failsafe, cfg: ShakeConfig) {.gcsafe.} =
  if fs == nil or fs.shared == nil:
    return
  {.gcsafe.}:
    withLock fs.shared.cfgLock:
      fs.shared.shakeCfg = sanitizeShakeConfig(cfg)
  if fs.threadStarted and fs.shared.threadId != 0:
    discard PostThreadMessageW(fs.shared.threadId, WmAppReloadCfg, 0, 0)

proc updateHotkeyBindings*(fs: Failsafe, bindings: seq[HotkeyBinding]) {.gcsafe.} =
  if fs == nil or fs.shared == nil:
    return
  {.gcsafe.}:
    withLock fs.bindingsLock:
      fs.bindingsCache = bindings
    withLock fs.shared.cfgLock:
      writePendingBindingsLocked(fs.shared, bindings)
  if fs.threadStarted and fs.shared.threadId != 0:
    discard PostThreadMessageW(fs.shared.threadId, WmAppReloadCfg, 0, 0)

proc trip*(fs: Failsafe, reason: FailsafeTripReason = ftrManual) {.gcsafe.} =
  if fs != nil and fs.shared != nil:
    tripShared(fs.shared, reason)

proc reset*(fs: Failsafe) {.gcsafe.} =
  if fs != nil and fs.shared != nil:
    discard interlockedXchg(addr fs.shared.tripped, 0)
    discard interlockedXchg(addr fs.shared.tripReason, int32(ord(ftrNone)))
    discard interlockedInc(addr fs.shared.eventSeq)

proc checkAndGuard*(fs: Failsafe) {.gcsafe.} =
  if fs == nil:
    return
  if fs.isTripped:
    case fs.getTripReason()
    of ftrMouseShake:
      raise newException(CatchableError, "Human takeover triggered by violent left-right mouse shake. Yield control and wait for reset_failsafe.")
    of ftrHotkey:
      raise newException(CatchableError, "Emergency failsafe hotkey pressed. Call reset_failsafe to resume.")
    of ftrCorner:
      raise newException(CatchableError, "Emergency corner failsafe is tripped. Call reset_failsafe to resume.")
    else:
      raise newException(CatchableError, "Emergency failsafe is tripped. Call reset_failsafe to resume.")
  if fs.cornerEnabled:
    var pt: POINT
    let vLeft = int32(GetSystemMetrics(SM_XVIRTUALSCREEN))
    let vTop = int32(GetSystemMetrics(SM_YVIRTUALSCREEN))
    if GetCursorPos(addr pt) != 0 and isCornerPosition(int32(pt.x), int32(pt.y), vLeft, vTop):
      fs.trip(ftrCorner)
      raise newException(CatchableError, "Emergency corner failsafe triggered at virtual top-left (" & $pt.x & "," & $pt.y & "). Call reset_failsafe to resume.")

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
  deinitLock(fs.bindingsLock)
