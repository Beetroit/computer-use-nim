## DPI-aware Win32 SendInput layer (mouse, wheel, scan-code keyboard with Unicode fallback)
## and Unicode clipboard get/set with retry.

import std/[math, monotimes, os, strutils, tables, times]
import winim/lean
import winim/inc/[winuser, objbase, mmsystem]
import nim_wincap/types as wctypes
import nim_winuia/com as uiacom

const
  MapvkVkToVsc = UINT(0)
  WheelDelta = 120'i32
  CfUnicodeText = UINT(13)
  GmemMoveable = UINT(0x0002)

const ExtendedVks = [
  VK_PRIOR, VK_NEXT, VK_END, VK_HOME,
  VK_LEFT, VK_UP, VK_RIGHT, VK_DOWN,
  VK_INSERT, VK_DELETE, VK_LWIN, VK_RWIN,
  VK_RCONTROL, VK_RMENU, VK_SNAPSHOT
]

let KeyNameToVk* = {
  "backspace": VK_BACK, "bs": VK_BACK,
  "tab": VK_TAB,
  "enter": VK_RETURN, "return": VK_RETURN,
  "shift": VK_LSHIFT, "lshift": VK_LSHIFT, "rshift": VK_RSHIFT,
  "ctrl": VK_LCONTROL, "control": VK_LCONTROL, "lctrl": VK_LCONTROL, "rctrl": VK_RCONTROL,
  "alt": VK_LMENU, "lalt": VK_LMENU, "ralt": VK_RMENU,
  "pause": VK_PAUSE,
  "capslock": VK_CAPITAL, "caps": VK_CAPITAL,
  "esc": VK_ESCAPE, "escape": VK_ESCAPE,
  "space": VK_SPACE,
  "pageup": VK_PRIOR, "pgup": VK_PRIOR,
  "pagedown": VK_NEXT, "pgdn": VK_NEXT,
  "end": VK_END, "home": VK_HOME,
  "left": VK_LEFT, "up": VK_UP, "right": VK_RIGHT, "down": VK_DOWN,
  "printscreen": VK_SNAPSHOT, "prtsc": VK_SNAPSHOT,
  "insert": VK_INSERT, "ins": VK_INSERT,
  "delete": VK_DELETE, "del": VK_DELETE,
  "win": VK_LWIN, "lwin": VK_LWIN, "super": VK_LWIN, "meta": VK_LWIN, "rwin": VK_RWIN,
  "f1": VK_F1, "f2": VK_F2, "f3": VK_F3, "f4": VK_F4,
  "f5": VK_F5, "f6": VK_F6, "f7": VK_F7, "f8": VK_F8,
  "f9": VK_F9, "f10": VK_F10, "f11": VK_F11, "f12": VK_F12
}.toTable

proc isExtendedVk(vk: int32): bool =
  for e in ExtendedVks:
    if int32(e) == vk:
      return true
  false

proc resolveKeyName*(keyName: string): int32 {.gcsafe.} =
  let k = keyName.strip().toLowerAscii()
  if k.len == 0:
    raise newException(ValueError, "Key name cannot be empty.")
  {.gcsafe.}:
    if k in KeyNameToVk:
      return int32(KeyNameToVk[k])
  if k.len == 1:
    let ch = k[0]
    if ch in 'a' .. 'z':
      return int32(ord(ch.toUpperAscii()))
    if ch in '0' .. '9':
      return int32(ord(ch))
    let packed = int32(VkKeyScanW(WCHAR(ord(ch))))
    if packed != -1:
      return packed and 0xFF
  raise newException(ValueError, "Unknown key name: " & keyName)

proc parseKeyChord*(chord: string): seq[int32] {.gcsafe.} =
  for part in chord.split('+'):
    let trimmed = part.strip()
    if trimmed.len > 0:
      result.add(resolveKeyName(trimmed))
  if result.len == 0:
    raise newException(ValueError, "Empty key chord: " & chord)

type
  DragResult* = object
    startActual*: tuple[x: int32, y: int32]
    endActual*: tuple[x: int32, y: int32]
    stepsSent*: int
    elapsedMs*: int
    maxSyncWaitMs*: int

proc toAbsVirtualCoord*(x, y: int32, virtualRect: wctypes.Rect): tuple[ax: int32, ay: int32] =
  let vw = max(1'i64, int64(virtualRect.width) - 1'i64)
  let vh = max(1'i64, int64(virtualRect.height) - 1'i64)
  let nx = clamp(int64(x) - int64(virtualRect.left), 0'i64, vw)
  let ny = clamp(int64(y) - int64(virtualRect.top), 0'i64, vh)
  (
    ax: int32((nx * 65535'i64 + (vw div 2'i64)) div vw),
    ay: int32((ny * 65535'i64 + (vh div 2'i64)) div vh)
  )

proc virtualScreenRect*(): wctypes.Rect =
  let l = int32(GetSystemMetrics(SM_XVIRTUALSCREEN))
  let t = int32(GetSystemMetrics(SM_YVIRTUALSCREEN))
  let w = int32(GetSystemMetrics(SM_CXVIRTUALSCREEN))
  let h = int32(GetSystemMetrics(SM_CYVIRTUALSCREEN))
  wctypes.Rect(left: l, top: t, right: l + w, bottom: t + h)

proc sendInputs(inputs: var seq[INPUT]) =
  if inputs.len == 0:
    return
  let sent = SendInput(UINT(inputs.len), addr inputs[0], int32(sizeof(INPUT)))
  if int(sent) != inputs.len:
    raise newException(OSError, "SendInput sent " & $sent & " of " & $inputs.len & " events (possible UIPI block).")

proc makeMouseInput(dx, dy: int32, mouseData: DWORD, flags: DWORD): INPUT =
  result.`type` = DWORD(INPUT_MOUSE)
  result.mi = MOUSEINPUT(dx: LONG(dx), dy: LONG(dy), mouseData: mouseData, dwFlags: flags, time: 0, dwExtraInfo: 0)

proc makeVkInput(vk: int32, keyUp: bool): INPUT =
  let scan = MapVirtualKeyW(UINT(vk), MapvkVkToVsc)
  var flags = DWORD(0)
  if scan != 0:
    flags = flags or DWORD(KEYEVENTF_SCANCODE)
  if isExtendedVk(vk):
    flags = flags or DWORD(KEYEVENTF_EXTENDEDKEY)
  if keyUp:
    flags = flags or DWORD(KEYEVENTF_KEYUP)
  result.`type` = DWORD(INPUT_KEYBOARD)
  result.ki = KEYBDINPUT(
    wVk: if scan != 0: 0'u16 else: uint16(vk),
    wScan: uint16(scan),
    dwFlags: flags,
    time: 0,
    dwExtraInfo: 0
  )

proc makeUnicodeInput(codeUnit: uint16, keyUp: bool): INPUT =
  result.`type` = DWORD(INPUT_KEYBOARD)
  result.ki = KEYBDINPUT(
    wVk: 0'u16,
    wScan: codeUnit,
    dwFlags: DWORD(KEYEVENTF_UNICODE) or (if keyUp: DWORD(KEYEVENTF_KEYUP) else: DWORD(0)),
    time: 0,
    dwExtraInfo: 0
  )

proc moveCursor*(x, y: int32) =
  let (ax, ay) = toAbsVirtualCoord(x, y, virtualScreenRect())
  var inputs = @[makeMouseInput(ax, ay, 0, DWORD(MOUSEEVENTF_MOVE or MOUSEEVENTF_ABSOLUTE or MOUSEEVENTF_VIRTUALDESK))]
  sendInputs(inputs)

proc clickAt*(x, y: int32, button: string = "left", doubleClick: bool = false) =
  moveCursor(x, y)
  sleep(15)
  let b = button.toLowerAscii()
  let (downFlag, upFlag) =
    case b
    of "left": (DWORD(MOUSEEVENTF_LEFTDOWN), DWORD(MOUSEEVENTF_LEFTUP))
    of "right": (DWORD(MOUSEEVENTF_RIGHTDOWN), DWORD(MOUSEEVENTF_RIGHTUP))
    of "middle": (DWORD(MOUSEEVENTF_MIDDLEDOWN), DWORD(MOUSEEVENTF_MIDDLEUP))
    else: raise newException(ValueError, "Invalid mouse button: " & button)
  let reps = if doubleClick: 2 else: 1
  for i in 0 ..< reps:
    var inputs = @[makeMouseInput(0, 0, 0, downFlag), makeMouseInput(0, 0, 0, upFlag)]
    sendInputs(inputs)
    if i + 1 < reps:
      sleep(35)

proc computeDragSteps*(x1, y1, x2, y2: int32, durationMs: int, requestedSteps: int = 0): int =
  ## Return step count for drag interpolation (adaptive when requestedSteps <= 0).
  if requestedSteps > 0:
    return requestedSteps
  let dx = float(x2 - x1)
  let dy = float(y2 - y1)
  let dist = hypot(dx, dy)
  if dist < 1.0:
    return 1
  let byDist = int(ceil(dist / 20.0))
  let byTime = max(1, durationMs div 15)
  clamp(max(byDist, byTime), 12, 120)

proc getCursorPosPhysical(): tuple[x: int32, y: int32] =
  var pt: windef.POINT
  if GetCursorPos(addr pt) != 0:
    return (int32(pt.x), int32(pt.y))
  (0'i32, 0'i32)

proc syncWindowMessageLoop(hw: HWND, timeoutMs: UINT = 500): int64 =
  ## Wait for the target window's UI thread to flush queued input/layout work
  ## (returns in ~0 ms on responsive apps; pauses automatically during stalls like Excel ribbon switches).
  if hw == 0 or IsWindow(hw) == 0:
    return 0
  let t0 = getMonoTime()
  var res: DWORD_PTR = 0
  discard SendMessageTimeoutW(hw, WM_NULL, 0, 0, DWORD(SMTO_ABORTIFHUNG or SMTO_BLOCK), timeoutMs, addr res)
  (getMonoTime() - t0).inMilliseconds

proc dragBetweenDetailed*(x1, y1, x2, y2: int32, button: string = "left",
                          steps: int = 0, durationMs: int = 300,
                          hoverSettleMs: int = 20, holdMs: int = 60,
                          releaseDelayMs: int = 40): DragResult =
  ## Perform a robust cross-app drag:
  ## move -> WM_NULL sync -> hover settle -> button down -> WM_NULL sync -> hold settle ->
  ## 1 px SM_CXDRAG micro-ramp -> 1 ms-timer smoothstep interpolation with early/periodic
  ## WM_NULL sync (excluding UI-stall time from pacing) -> WM_NULL sync -> end settle -> button up.
  let b = button.toLowerAscii()
  let (downFlag, upFlag) =
    case b
    of "left": (DWORD(MOUSEEVENTF_LEFTDOWN), DWORD(MOUSEEVENTF_LEFTUP))
    of "right": (DWORD(MOUSEEVENTF_RIGHTDOWN), DWORD(MOUSEEVENTF_RIGHTUP))
    of "middle": (DWORD(MOUSEEVENTF_MIDDLEDOWN), DWORD(MOUSEEVENTF_MIDDLEUP))
    else: raise newException(ValueError, "Invalid mouse button: " & button)

  discard timeBeginPeriod(1)
  defer: discard timeEndPeriod(1)

  let tStart = getMonoTime()
  var maxSync: int64 = 0
  template trackSync(hw: HWND, timeoutMs: UINT): int64 =
    let w = syncWindowMessageLoop(hw, timeoutMs)
    if w > maxSync: maxSync = w
    w

  moveCursor(x1, y1)
  var pt0: windef.POINT
  pt0.x = LONG(x1)
  pt0.y = LONG(y1)
  let targetHwnd = WindowFromPoint(pt0)
  discard trackSync(targetHwnd, 400)
  if hoverSettleMs > 0:
    sleep(hoverSettleMs)
  let startActual = getCursorPosPhysical()

  var downIn = @[makeMouseInput(0, 0, 0, downFlag)]
  sendInputs(downIn)
  discard trackSync(targetHwnd, 600)
  if holdMs > 0:
    sleep(holdMs)

  let dx = float(x2 - x1)
  let dy = float(y2 - y1)
  let dist = hypot(dx, dy)
  var curX = x1
  var curY = y1
  var sent = 0

  if dist > 0.5:
    # Step 1px at a time past SM_CXDRAG/SM_CYDRAG so apps that latch drag origin on threshold
    # crossing never drop a large initial jump.
    let dragThr = int(max(4'i32, max(GetSystemMetrics(SM_CXDRAG), GetSystemMetrics(SM_CYDRAG)))) + 2
    let rampMax = min(dragThr, int(dist))
    for p in 1 .. rampMax:
      let tx = x1 + int32(round((dx / dist) * float(p)))
      let ty = y1 + int32(round((dy / dist) * float(p)))
      if tx != curX or ty != curY:
        moveCursor(tx, ty)
        curX = tx
        curY = ty
        inc sent
        sleep(8)
    discard trackSync(targetHwnd, 600)

    let startMoveX = float(curX)
    let startMoveY = float(curY)
    let remDx = float(x2) - startMoveX
    let remDy = float(y2) - startMoveY

    if durationMs <= 0 or steps > 0:
      let totalSteps = computeDragSteps(curX, curY, x2, y2, durationMs, steps)
      let stepSleep = if durationMs > 0: max(0, durationMs div totalSteps) else: 0
      for i in 1 .. totalSteps:
        let u = float(i) / float(totalSteps)
        let frac = u * u * (3.0 - 2.0 * u)
        let tx = int32(round(startMoveX + remDx * frac))
        let ty = int32(round(startMoveY + remDy * frac))
        if tx != curX or ty != curY:
          moveCursor(tx, ty)
          curX = tx
          curY = ty
          inc sent
        if i <= 4 or (i mod 4) == 0:
          discard trackSync(targetHwnd, 600)
        if stepSleep > 0:
          sleep(stepSleep)
    else:
      const StepMs = 8
      let totalSteps = max(1, durationMs div StepMs)
      var tMoveStart = getMonoTime()
      var elapsedBase: int64 = 0
      for i in 1 .. totalSteps:
        let u = float(i) / float(totalSteps)
        let frac = u * u * (3.0 - 2.0 * u)
        let tx = int32(round(startMoveX + remDx * frac))
        let ty = int32(round(startMoveY + remDy * frac))
        if tx != curX or ty != curY:
          moveCursor(tx, ty)
          curX = tx
          curY = ty
          inc sent
        if i <= 4 or (i mod 4) == 0:
          let waited = trackSync(targetHwnd, 600)
          if waited >= 10:
            # Exclude UI-stall time from pacing clock so remaining moves don't burst at once.
            elapsedBase = int64(i * StepMs)
            tMoveStart = getMonoTime()
        let targetMs = int64(i * StepMs) - elapsedBase
        let elapsedMoveMs = (getMonoTime() - tMoveStart).inMilliseconds
        if targetMs > elapsedMoveMs:
          sleep(int(targetMs - elapsedMoveMs))

    if curX != x2 or curY != y2:
      moveCursor(x2, y2)
      inc sent

  discard trackSync(targetHwnd, 600)
  if releaseDelayMs > 0:
    sleep(releaseDelayMs)
  let endActual = getCursorPosPhysical()
  var upIn = @[makeMouseInput(0, 0, 0, upFlag)]
  sendInputs(upIn)
  discard trackSync(targetHwnd, 400)

  DragResult(
    startActual: startActual,
    endActual: endActual,
    stepsSent: sent,
    elapsedMs: int((getMonoTime() - tStart).inMilliseconds),
    maxSyncWaitMs: int(maxSync)
  )

proc dragBetween*(x1, y1, x2, y2: int32, button: string = "left", steps: int = 0, durationMs: int = 300) =
  discard dragBetweenDetailed(x1, y1, x2, y2, button, steps = steps, durationMs = durationMs)

proc scrollAt*(x, y: int32, deltaY: int32 = 0, deltaX: int32 = 0) =
  moveCursor(x, y)
  sleep(10)
  var inputs: seq[INPUT] = @[]
  if deltaY != 0:
    inputs.add(makeMouseInput(0, 0, cast[DWORD](deltaY * WheelDelta), DWORD(MOUSEEVENTF_WHEEL)))
  if deltaX != 0:
    inputs.add(makeMouseInput(0, 0, cast[DWORD](deltaX * WheelDelta), DWORD(MOUSEEVENTF_HWHEEL)))
  sendInputs(inputs)

proc pressChord*(chord: string) =
  let vks = parseKeyChord(chord)
  var inputs: seq[INPUT] = @[]
  for vk in vks:
    inputs.add(makeVkInput(vk, keyUp = false))
  for i in countdown(vks.len - 1, 0):
    inputs.add(makeVkInput(vks[i], keyUp = true))
  sendInputs(inputs)

proc typeUnicodeText*(text: string, delayMs: int = 0) =
  if text.len == 0:
    return
  let wideLen = MultiByteToWideChar(UINT(CP_UTF8), 0, cast[LPCCH](unsafeAddr text[0]), int32(text.len), nil, 0)
  if wideLen <= 0:
    return
  var buf = newSeq[uint16](wideLen)
  discard MultiByteToWideChar(UINT(CP_UTF8), 0, cast[LPCCH](unsafeAddr text[0]), int32(text.len), cast[LPWSTR](addr buf[0]), wideLen)
  if delayMs <= 0:
    var inputs = newSeqOfCap[INPUT](buf.len * 2)
    for cu in buf:
      if cu == uint16(ord('\r')):
        continue
      elif cu == uint16(ord('\n')):
        inputs.add(makeVkInput(int32(VK_RETURN), false))
        inputs.add(makeVkInput(int32(VK_RETURN), true))
      else:
        inputs.add(makeUnicodeInput(cu, false))
        inputs.add(makeUnicodeInput(cu, true))
    sendInputs(inputs)
  else:
    for cu in buf:
      var inputs: seq[INPUT] = @[]
      if cu == uint16(ord('\r')):
        continue
      elif cu == uint16(ord('\n')):
        inputs.add(makeVkInput(int32(VK_RETURN), false))
        inputs.add(makeVkInput(int32(VK_RETURN), true))
      else:
        inputs.add(makeUnicodeInput(cu, false))
        inputs.add(makeUnicodeInput(cu, true))
      sendInputs(inputs)
      sleep(delayMs)

# ---------------------------------------------------------------------------
# Unicode Clipboard (with transient lock retry)
# ---------------------------------------------------------------------------

proc openClipboardRetry(attempts: int = 8, delayMs: int = 25): bool =
  for _ in 0 ..< attempts:
    if OpenClipboard(0) != 0:
      return true
    sleep(delayMs)
  false

proc clipboardGetText*(): string =
  if not openClipboardRetry():
    raise newException(OSError, "Failed to open clipboard.")
  defer: discard CloseClipboard()
  if IsClipboardFormatAvailable(CfUnicodeText) == 0:
    return ""
  let hData = GetClipboardData(CfUnicodeText)
  if hData == 0:
    return ""
  let pMem = GlobalLock(hData)
  if pMem == nil:
    return ""
  defer: discard GlobalUnlock(hData)
  let ws = cast[ptr UncheckedArray[uint16]](pMem)
  var n = 0
  while ws[n] != 0:
    inc n
  if n == 0:
    return ""
  let utf8Len = WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](pMem), int32(n), nil, 0, nil, nil)
  if utf8Len <= 0:
    return ""
  result = newString(utf8Len)
  discard WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](pMem), int32(n), cast[LPSTR](addr result[0]), utf8Len, nil, nil)

proc clipboardSetText*(text: string) =
  if not openClipboardRetry():
    raise newException(OSError, "Failed to open clipboard.")
  defer: discard CloseClipboard()
  if EmptyClipboard() == 0:
    raise newException(OSError, "EmptyClipboard failed.")

  let bs = uiacom.toBstr(text)
  let wideLen = int(SysStringLen(bs.raw))
  let byteCount = (wideLen + 1) * sizeof(uint16)
  let hMem = GlobalAlloc(GmemMoveable, SIZE_T(byteCount))
  if hMem == 0:
    raise newException(OSError, "GlobalAlloc failed for clipboard text.")
  let dst = GlobalLock(hMem)
  if dst == nil:
    discard GlobalFree(hMem)
    raise newException(OSError, "GlobalLock failed for clipboard text.")
  if wideLen > 0:
    copyMem(dst, cast[pointer](bs.raw), wideLen * sizeof(uint16))
  cast[ptr UncheckedArray[uint16]](dst)[wideLen] = 0'u16
  discard GlobalUnlock(hMem)

  if SetClipboardData(CfUnicodeText, hMem) == 0:
    discard GlobalFree(hMem)
    raise newException(OSError, "SetClipboardData failed.")
