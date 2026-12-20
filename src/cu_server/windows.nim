## Window discovery, DWM bounds, focus/launch/control, and same-PID/owned modal check.

import std/[options, os, strutils]
import winim/lean
import winim/inc/[winuser, dwmapi, shellapi]
import nim_wincap/types as wctypes
import nim_winuia/com as uiacom

const
  DwmwaExtendedFrameBounds = DWORD(9)
  GaRoot = UINT(2)

type
  WindowSummary* = object
    hwnd*: int64
    pid*: int32
    title*: string
    className*: string
    rect*: wctypes.Rect
    minimized*: bool
    maximized*: bool

proc readWindowTextUtf8(hwnd: HWND): string =
  let n = GetWindowTextLengthW(hwnd)
  if n <= 0:
    return ""
  var buf = newSeq[WCHAR](n + 1)
  let got = GetWindowTextW(hwnd, cast[LPWSTR](addr buf[0]), int32(n + 1))
  if got <= 0:
    return ""
  let utf8Len = WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](addr buf[0]), got, nil, 0, nil, nil)
  if utf8Len <= 0:
    return ""
  result = newString(utf8Len)
  discard WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](addr buf[0]), got, cast[LPSTR](addr result[0]), utf8Len, nil, nil)

proc readClassNameUtf8(hwnd: HWND): string =
  var buf: array[256, WCHAR]
  let got = GetClassNameW(hwnd, cast[LPWSTR](addr buf[0]), int32(buf.len))
  if got <= 0:
    return ""
  let utf8Len = WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](addr buf[0]), got, nil, 0, nil, nil)
  if utf8Len <= 0:
    return ""
  result = newString(utf8Len)
  discard WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](addr buf[0]), got, cast[LPSTR](addr result[0]), utf8Len, nil, nil)

proc getWindowPid*(hwnd: HWND): int32 =
  if hwnd == 0:
    return 0'i32
  var pid: DWORD = 0
  discard GetWindowThreadProcessId(hwnd, addr pid)
  int32(pid)

proc getWindowRectPhysical*(hwnd: HWND): wctypes.Rect =
  var rc: windef.RECT
  if DwmGetWindowAttribute(hwnd, DwmwaExtendedFrameBounds, addr rc, DWORD(sizeof(windef.RECT))) == S_OK:
    return wctypes.Rect(left: int32(rc.left), top: int32(rc.top), right: int32(rc.right), bottom: int32(rc.bottom))
  if GetWindowRect(hwnd, addr rc) != 0:
    return wctypes.Rect(left: int32(rc.left), top: int32(rc.top), right: int32(rc.right), bottom: int32(rc.bottom))
  wctypes.Rect()

type
  EnumCtx = object
    filterLower: string
    items: seq[WindowSummary]

proc enumWindowsCb(hwnd: HWND, lParam: LPARAM): WINBOOL {.stdcall.} =
  let ctx = cast[ptr EnumCtx](lParam)
  if IsWindowVisible(hwnd) == 0:
    return 1
  let title = readWindowTextUtf8(hwnd)
  if title.len == 0:
    return 1
  let cls = readClassNameUtf8(hwnd)
  if ctx.filterLower.len > 0 and not title.toLowerAscii().contains(ctx.filterLower) and
     not cls.toLowerAscii().contains(ctx.filterLower):
    return 1
  ctx.items.add(WindowSummary(
    hwnd: cast[int64](hwnd),
    pid: getWindowPid(hwnd),
    title: title,
    className: cls,
    rect: getWindowRectPhysical(hwnd),
    minimized: IsIconic(hwnd) != 0,
    maximized: IsZoomed(hwnd) != 0
  ))
  1

proc listVisibleWindows*(filterText: string = ""): seq[WindowSummary] =
  var ctx = EnumCtx(filterLower: filterText.strip().toLowerAscii())
  discard EnumWindows(enumWindowsCb, cast[LPARAM](addr ctx))
  ctx.items

proc findWindowByFilter*(titleContains: string = "", hwndVal: int64 = 0): Option[WindowSummary] =
  if hwndVal != 0:
    let hw = cast[HWND](hwndVal)
    if IsWindow(hw) != 0:
      return some(WindowSummary(
        hwnd: hwndVal,
        pid: getWindowPid(hw),
        title: readWindowTextUtf8(hw),
        className: readClassNameUtf8(hw),
        rect: getWindowRectPhysical(hw),
        minimized: IsIconic(hw) != 0,
        maximized: IsZoomed(hw) != 0
      ))
    return none(WindowSummary)
  let needle = titleContains.strip()
  if needle.len == 0:
    return none(WindowSummary)
  let matches = listVisibleWindows(needle)
  if matches.len > 0:
    return some(matches[0])
  none(WindowSummary)

proc isOwnedOrSamePid*(candidate, target: HWND): bool =
  ## Allows Save As / confirmation / modal dialogs belonging to the locked window's process.
  if candidate == 0 or target == 0:
    return false
  let candRoot = GetAncestor(candidate, GaRoot)
  let targRoot = GetAncestor(target, GaRoot)
  if candRoot == targRoot or candidate == target:
    return true
  if GetWindow(candidate, GW_OWNER) == target or GetWindow(candRoot, GW_OWNER) == targRoot:
    return true
  let cPid = getWindowPid(candidate)
  let tPid = getWindowPid(target)
  cPid > 0 and cPid == tPid

proc ensureForeground*(targetHwnd: HWND, allowSamePidModal: bool = true): bool =
  ## Brings target window to foreground (unless an owned/same-PID modal dialog already has focus).
  if targetHwnd == 0 or IsWindow(targetHwnd) == 0:
    return false
  let fg = GetForegroundWindow()
  if fg == targetHwnd:
    return true
  if allowSamePidModal and isOwnedOrSamePid(fg, targetHwnd):
    return true
  if IsIconic(targetHwnd) != 0:
    discard ShowWindow(targetHwnd, SW_RESTORE)
  discard BringWindowToTop(targetHwnd)
  discard SetForegroundWindow(targetHwnd)
  for _ in 0 ..< 10:
    sleep(25)
    let cur = GetForegroundWindow()
    if cur == targetHwnd or (allowSamePidModal and isOwnedOrSamePid(cur, targetHwnd)):
      return true
  false

proc controlWindow*(hwnd: HWND, action: string): bool =
  if hwnd == 0 or IsWindow(hwnd) == 0:
    return false
  case action.toLowerAscii()
  of "maximize": discard ShowWindow(hwnd, SW_MAXIMIZE); true
  of "minimize": discard ShowWindow(hwnd, SW_MINIMIZE); true
  of "restore": discard ShowWindow(hwnd, SW_RESTORE); true
  of "close": PostMessageW(hwnd, WM_CLOSE, 0, 0) != 0
  else: raise newException(ValueError, "Unknown window action: " & action)

proc launchApp*(target: string, args: string = "", cwd: string = ""): bool =
  let tW = uiacom.toBstr(target)
  let aW = uiacom.toBstr(args)
  let dW = uiacom.toBstr(cwd)
  let hInst = ShellExecuteW(
    0,
    nil,
    cast[LPCWSTR](tW.raw),
    (if args.len > 0: cast[LPCWSTR](aW.raw) else: nil),
    (if cwd.len > 0: cast[LPCWSTR](dW.raw) else: nil),
    SW_SHOWNORMAL
  )
  cast[int](hInst) > 32

proc waitForWindow*(titleContains: string, timeoutMs: int = 5000): Option[WindowSummary] =
  let deadline = int64(GetTickCount64()) + int64(max(100, timeoutMs))
  while int64(GetTickCount64()) < deadline:
    let found = findWindowByFilter(titleContains = titleContains)
    if found.isSome:
      return found
    sleep(100)
  none(WindowSummary)
