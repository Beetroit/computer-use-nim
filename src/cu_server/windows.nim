## Window discovery, DWM bounds, focus/launch/control, and same-PID/owned modal check.

import std/[options, os, strutils]
import winim/lean
import winim/inc/[winuser, dwmapi, shellapi]
import nim_wincap/[types as wctypes, dpi as wcdpi]
import nim_winuia/com as uiacom

const
  DwmwaExtendedFrameBounds = DWORD(9)
  GaRoot = UINT(2)
  ProcessQueryLimitedInformation = DWORD(0x1000)

type
  WindowSummary* = object
    hwnd*: int64
    pid*: int32
    title*: string
    className*: string
    rect*: wctypes.Rect
    minimized*: bool
    maximized*: bool

  FocusResult* = object
    focused*: bool
    strategy*: string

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

proc getWindowProcessName*(hwnd: HWND): string =
  let pid = getWindowPid(hwnd)
  if pid <= 0:
    return ""
  let hProc = OpenProcess(ProcessQueryLimitedInformation, 0, DWORD(pid))
  if hProc == 0:
    return ""
  defer: discard CloseHandle(hProc)
  var buf: array[512, WCHAR]
  var sz = DWORD(buf.len)
  if QueryFullProcessImageNameW(hProc, 0, cast[LPWSTR](addr buf[0]), addr sz) != 0 and sz > 0:
    let utf8Len = WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](addr buf[0]), int32(sz), nil, 0, nil, nil)
    if utf8Len > 0:
      result = newString(utf8Len)
      discard WideCharToMultiByte(UINT(CP_UTF8), 0, cast[LPCWCH](addr buf[0]), int32(sz), cast[LPSTR](addr result[0]), utf8Len, nil, nil)
      result = extractFilename(result)

proc getActiveWindowSummary*(): Option[WindowSummary] =
  let hw = GetForegroundWindow()
  if hw == 0 or IsWindow(hw) == 0:
    return none(WindowSummary)
  some(WindowSummary(
    hwnd: cast[int64](hw),
    pid: getWindowPid(hw),
    title: readWindowTextUtf8(hw),
    className: readClassNameUtf8(hw),
    rect: getWindowRectPhysical(hw),
    minimized: IsIconic(hw) != 0,
    maximized: IsZoomed(hw) != 0
  ))

proc checkPrivacyBlock*(privateApps: openArray[string]): string =
  ## Returns matched app name if foreground window matches privacy blocklist, else "".
  if privateApps.len == 0:
    return ""
  let fg = GetForegroundWindow()
  if fg == 0 or IsWindow(fg) == 0:
    return ""
  let titleL = readWindowTextUtf8(fg).toLowerAscii()
  let procL = getWindowProcessName(fg).toLowerAscii()
  for pat in privateApps:
    let p = pat.toLowerAscii()
    if p.len > 0 and (p in titleL or p in procL):
      return (if procL.len > 0: procL else: titleL)
  ""

proc isUncPathServer*(path: string): bool {.inline.} =
  let p = path.strip()
  p.startsWith("\\\\") or p.startsWith("//") or p.toLowerAscii().startsWith("\\\\?\\unc\\")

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

proc isTargetOrModalFocused(targetHwnd: HWND, allowSamePidModal: bool): bool {.inline.} =
  let cur = GetForegroundWindow()
  cur == targetHwnd or (allowSamePidModal and isOwnedOrSamePid(cur, targetHwnd))

proc pollForeground(targetHwnd: HWND, allowSamePidModal: bool, attempts: int = 4, stepMs: int = 25): bool =
  for _ in 0 ..< attempts:
    if isTargetOrModalFocused(targetHwnd, allowSamePidModal):
      return true
    sleep(stepMs)
  isTargetOrModalFocused(targetHwnd, allowSamePidModal)

proc tapAltKey() =
  ## Brief synthetic Alt tap to satisfy Windows ForegroundLockTimeout restrictions.
  var inputs: array[2, INPUT]
  inputs[0].`type` = DWORD(INPUT_KEYBOARD)
  inputs[0].ki = KEYBDINPUT(wVk: uint16(VK_MENU), wScan: 0, dwFlags: DWORD(0), time: 0, dwExtraInfo: 0)
  inputs[1].`type` = DWORD(INPUT_KEYBOARD)
  inputs[1].ki = KEYBDINPUT(wVk: uint16(VK_MENU), wScan: 0, dwFlags: DWORD(KEYEVENTF_KEYUP), time: 0, dwExtraInfo: 0)
  discard SendInput(UINT(2), addr inputs[0], int32(sizeof(INPUT)))

proc ensureForegroundDetailed*(targetHwnd: HWND, allowSamePidModal: bool = true): FocusResult =
  ## Brings target window to foreground using a 4-step escalation ladder:
  ## already -> direct -> AttachThreadInput -> Alt unlock -> Z-order topmost bounce.
  if targetHwnd == 0 or IsWindow(targetHwnd) == 0:
    return FocusResult(focused: false, strategy: "invalid_hwnd")
  if isTargetOrModalFocused(targetHwnd, allowSamePidModal):
    return FocusResult(focused: true, strategy: "already")

  if IsIconic(targetHwnd) != 0:
    discard ShowWindow(targetHwnd, SW_RESTORE)

  # 1. Direct attempt
  discard BringWindowToTop(targetHwnd)
  discard SetForegroundWindow(targetHwnd)
  if pollForeground(targetHwnd, allowSamePidModal, attempts = 4, stepMs = 25):
    return FocusResult(focused: true, strategy: "direct")

  # 2. AttachThreadInput bypass (attach our thread to foreground and target threads)
  let fg = GetForegroundWindow()
  let curTid = GetCurrentThreadId()
  let fgTid = if fg != 0: GetWindowThreadProcessId(fg, nil) else: DWORD(0)
  let targTid = GetWindowThreadProcessId(targetHwnd, nil)
  var attachedFg = false
  var attachedTarg = false
  if fgTid != 0 and fgTid != curTid:
    attachedFg = AttachThreadInput(curTid, fgTid, TRUE) != 0
  if targTid != 0 and targTid != curTid and targTid != fgTid:
    attachedTarg = AttachThreadInput(curTid, targTid, TRUE) != 0
  try:
    discard BringWindowToTop(targetHwnd)
    discard SetForegroundWindow(targetHwnd)
    discard SetFocus(targetHwnd)
  finally:
    if attachedTarg:
      discard AttachThreadInput(curTid, targTid, FALSE)
    if attachedFg:
      discard AttachThreadInput(curTid, fgTid, FALSE)
  if pollForeground(targetHwnd, allowSamePidModal, attempts = 4, stepMs = 25):
    return FocusResult(focused: true, strategy: "attach_thread")

  # 3. Synthetic Alt tap unlock fallback
  tapAltKey()
  sleep(15)
  discard BringWindowToTop(targetHwnd)
  discard SetForegroundWindow(targetHwnd)
  if pollForeground(targetHwnd, allowSamePidModal, attempts = 6, stepMs = 25):
    return FocusResult(focused: true, strategy: "alt_unlock")

  # 4. Last-resort Z-order bounce so the window is at least visibly on top
  discard SetWindowPos(targetHwnd, HWND_TOPMOST, 0, 0, 0, 0, DWORD(SWP_NOMOVE or SWP_NOSIZE))
  discard SetWindowPos(targetHwnd, HWND_NOTOPMOST, 0, 0, 0, 0, DWORD(SWP_NOMOVE or SWP_NOSIZE))
  let ok = pollForeground(targetHwnd, allowSamePidModal, attempts = 2, stepMs = 20)
  FocusResult(focused: ok, strategy: "topmost_fallback")

proc ensureForeground*(targetHwnd: HWND, allowSamePidModal: bool = true): bool =
  ## Brings target window to foreground (unless an owned/same-PID modal dialog already has focus).
  ensureForegroundDetailed(targetHwnd, allowSamePidModal).focused

proc getMonitorsPhysical*(): seq[wctypes.MonitorInfo] =
  wcdpi.enableDpiAwareness()
  wcdpi.listMonitors()

proc getMonitorByIndex*(monitorIndex: int): Option[wctypes.MonitorInfo] =
  let monitors = getMonitorsPhysical()
  if monitors.len == 0:
    return none(wctypes.MonitorInfo)
  if monitorIndex <= 0:
    for m in monitors:
      if m.isPrimary:
        return some(m)
    return some(monitors[0])
  for m in monitors:
    if m.index == monitorIndex:
      return some(m)
  none(wctypes.MonitorInfo)

proc moveWindowToRect*(hwnd: HWND, x, y, w, h: int32, focus: bool = true): tuple[moved: bool, focusResult: FocusResult, rect: wctypes.Rect] =
  if hwnd == 0 or IsWindow(hwnd) == 0:
    return (false, FocusResult(focused: false, strategy: "invalid_hwnd"), wctypes.Rect())
  if IsZoomed(hwnd) != 0 or IsIconic(hwnd) != 0:
    discard ShowWindow(hwnd, SW_RESTORE)
  let ok = SetWindowPos(hwnd, 0, x, y, max(100'i32, w), max(100'i32, h), DWORD(SWP_NOZORDER or SWP_NOACTIVATE)) != 0
  let fr = if focus: ensureForegroundDetailed(hwnd) else: FocusResult(focused: isTargetOrModalFocused(hwnd, true), strategy: "skipped")
  (ok, fr, getWindowRectPhysical(hwnd))

proc moveWindowToMonitor*(hwnd: HWND, monitorIndex: int = 0, maximize: bool = false, focus: bool = true): tuple[moved: bool, focusResult: FocusResult, rect: wctypes.Rect, monitor: wctypes.MonitorInfo] =
  if hwnd == 0 or IsWindow(hwnd) == 0:
    return (false, FocusResult(focused: false, strategy: "invalid_hwnd"), wctypes.Rect(), wctypes.MonitorInfo())
  let monOpt = getMonitorByIndex(monitorIndex)
  if monOpt.isNone:
    raise newException(ValueError, "Monitor index not found: " & $monitorIndex)
  let mon = monOpt.get()
  let curRect = getWindowRectPhysical(hwnd)
  if IsZoomed(hwnd) != 0 or IsIconic(hwnd) != 0:
    discard ShowWindow(hwnd, SW_RESTORE)
  let mw = max(100'i32, mon.rect.width)
  let mh = max(100'i32, mon.rect.height)
  let pad = if maximize: 0'i32 else: 40'i32
  let w = clamp((if curRect.width > 100: curRect.width else: (mw * 3) div 4), 200'i32, max(200'i32, mw - pad * 2))
  let h = clamp((if curRect.height > 100: curRect.height else: (mh * 3) div 4), 200'i32, max(200'i32, mh - pad * 2))
  let x = mon.rect.left + (if maximize: 0'i32 else: max(0'i32, (mw - w) div 2))
  let y = mon.rect.top + (if maximize: 0'i32 else: max(0'i32, (mh - h) div 2))
  let moved = SetWindowPos(hwnd, 0, x, y, w, h, DWORD(SWP_NOZORDER or SWP_NOACTIVATE)) != 0
  if maximize:
    discard ShowWindow(hwnd, SW_MAXIMIZE)
  let fr = if focus: ensureForegroundDetailed(hwnd) else: FocusResult(focused: isTargetOrModalFocused(hwnd, true), strategy: "skipped")
  (moved, fr, getWindowRectPhysical(hwnd), mon)

proc controlWindow*(hwnd: HWND, action: string): bool =
  if hwnd == 0 or IsWindow(hwnd) == 0:
    return false
  case action.toLowerAscii()
  of "maximize": discard ShowWindow(hwnd, SW_MAXIMIZE); true
  of "minimize": discard ShowWindow(hwnd, SW_MINIMIZE); true
  of "restore": discard ShowWindow(hwnd, SW_RESTORE); true
  of "close": PostMessageW(hwnd, WM_CLOSE, 0, 0) != 0
  else: raise newException(ValueError, "Unknown window action: " & action)

proc launchApp*(target: string, args: string = "", cwd: string = "",
                allowUncPaths: bool = false): bool =
  if not allowUncPaths and (isUncPathServer(target) or (cwd.len > 0 and isUncPathServer(cwd))):
    raise newException(ValueError, "UNC paths are blocked by security policy (pass --allow-unc-paths to override).")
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

type
  WindowCancelCheck* = proc(): bool {.gcsafe.}

proc waitForWindow*(titleContains: string, timeoutMs: int = 5000,
                    cancelCheck: WindowCancelCheck = nil): Option[WindowSummary] =
  let deadline = int64(GetTickCount64()) + int64(max(100, timeoutMs))
  while int64(GetTickCount64()) < deadline:
    if cancelCheck != nil and cancelCheck():
      return none(WindowSummary)
    let found = findWindowByFilter(titleContains = titleContains)
    if found.isSome:
      return found
    sleep(60)
  none(WindowSummary)
