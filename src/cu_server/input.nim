## DPI-aware Win32 SendInput layer (mouse, wheel, scan-code keyboard with Unicode fallback)
## and Unicode clipboard get/set with retry.

import std/[os, strutils, tables]
import winim/lean
import winim/inc/[winuser, objbase]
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

proc toAbsVirtualCoord*(x, y: int32, virtualRect: wctypes.Rect): tuple[ax: int32, ay: int32] =
  let vw = max(1'i32, virtualRect.width - 1)
  let vh = max(1'i32, virtualRect.height - 1)
  let nx = clamp(x - virtualRect.left, 0'i32, vw)
  let ny = clamp(y - virtualRect.top, 0'i32, vh)
  (
    ax: int32((int64(nx) * 65535'i64) div int64(vw)),
    ay: int32((int64(ny) * 65535'i64) div int64(vh))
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

proc dragBetween*(x1, y1, x2, y2: int32, button: string = "left", steps: int = 12, durationMs: int = 200) =
  let b = button.toLowerAscii()
  let (downFlag, upFlag) =
    case b
    of "left": (DWORD(MOUSEEVENTF_LEFTDOWN), DWORD(MOUSEEVENTF_LEFTUP))
    of "right": (DWORD(MOUSEEVENTF_RIGHTDOWN), DWORD(MOUSEEVENTF_RIGHTUP))
    of "middle": (DWORD(MOUSEEVENTF_MIDDLEDOWN), DWORD(MOUSEEVENTF_MIDDLEUP))
    else: raise newException(ValueError, "Invalid mouse button: " & button)
  moveCursor(x1, y1)
  sleep(15)
  var downIn = @[makeMouseInput(0, 0, 0, downFlag)]
  sendInputs(downIn)
  let n = max(1, steps)
  let stepSleep = max(0, durationMs div n)
  for i in 1 .. n:
    let tx = x1 + int32(((x2 - x1) * i) div n)
    let ty = y1 + int32(((y2 - y1) * i) div n)
    moveCursor(tx, ty)
    if stepSleep > 0:
      sleep(stepSleep)
  var upIn = @[makeMouseInput(0, 0, 0, upFlag)]
  sendInputs(upIn)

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
