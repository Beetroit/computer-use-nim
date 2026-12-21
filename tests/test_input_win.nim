## Tests for key/chord parsing, virtual-screen coord normalization, clipboard round-trip (restores prior text),
## and visible window discovery.

import std/[math, options, os, unittest]
import winim/lean
import winim/inc/winuser
import nim_wincap/[dpi, types as wctypes]
import ../src/cu_server/[input, windows]

type DragEvt = object
  msg: UINT
  tMs: uint64
  x: int32
  y: int32

var gDragEvts: seq[DragEvt] = @[]
var gDragHwnd: HWND = 0

proc dragTestWndProc(hwnd: HWND, msg: UINT, wp: WPARAM, lp: LPARAM): LRESULT {.stdcall.} =
  case msg
  of WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE:
    var pt: windef.POINT
    discard GetCursorPos(addr pt)
    gDragEvts.add(DragEvt(msg: msg, tMs: uint64(GetTickCount64()), x: int32(pt.x), y: int32(pt.y)))
    if msg == WM_LBUTTONDOWN:
      discard SetCapture(hwnd)
    elif msg == WM_LBUTTONUP:
      discard ReleaseCapture()
    return 0
  of WM_DESTROY:
    PostQuitMessage(0)
    return 0
  else:
    return DefWindowProcW(hwnd, msg, wp, lp)

proc dragTestUiThread() {.thread.} =
  {.gcsafe.}:
    let hInst = GetModuleHandleW(nil)
    var wc: WNDCLASSEXW
    wc.cbSize = UINT(sizeof(WNDCLASSEXW))
    wc.lpfnWndProc = dragTestWndProc
    wc.hInstance = hInst
    let cls = newWideCString("NimCuDragTestCls")
    wc.lpszClassName = cls
    wc.hbrBackground = cast[HBRUSH](COLOR_WINDOW + 1)
    discard RegisterClassExW(addr wc)
    let title = newWideCString("NimCuDragTest")
    gDragHwnd = CreateWindowExW(WS_EX_TOPMOST, cls, title, WS_POPUP or WS_VISIBLE,
                                800, 400, 900, 600, 0, 0, hInst, nil)
    discard ShowWindow(gDragHwnd, SW_SHOW)
    var m: MSG
    while GetMessageW(addr m, 0, 0, 0) > 0:
      discard TranslateMessage(addr m)
      discard DispatchMessageW(addr m)

suite "computer-use-nim input & windows":
  test "key names and chords resolve cleanly":
    let chord = parseKeyChord("ctrl+shift+s")
    check chord.len == 3
    check resolveKeyName("enter") == 0x0D
    check resolveKeyName("f5") == 0x74
    var caught = false
    try:
      discard resolveKeyName("not_a_real_key_xyz")
    except ValueError:
      caught = true
    check caught

  test "toAbsVirtualCoord handles negative dual-monitor coordinates":
    let v = wctypes.Rect(left: -1920, top: -135, right: 3840, bottom: 2160)
    let (ax0, ay0) = toAbsVirtualCoord(-1920, -135, v)
    check ax0 == 0 and ay0 == 0
    let (ax1, ay1) = toAbsVirtualCoord(3839, 2159, v)
    check ax1 == 65535 and ay1 == 65535

  test "clipboard round-trips Unicode and restores previous text":
    let prev = clipboardGetText()
    defer:
      try: clipboardSetText(prev)
      except OSError: discard
    let sample = "nim-cu clipboard test 🚀 Café"
    clipboardSetText(sample)
    check clipboardGetText() == sample

  test "listVisibleWindows returns non-empty list with valid metadata":
    let wins = listVisibleWindows()
    check wins.len > 0
    check wins[0].hwnd != 0
    check wins[0].pid > 0

  test "getMonitorsPhysical finds primary monitor":
    let mons = getMonitorsPhysical()
    check mons.len >= 1
    let prim = getMonitorByIndex(0)
    check prim.isSome
    check prim.get().rect.width > 0
    check prim.get().rect.height > 0

  test "ensureForegroundDetailed handles invalid hwnd cleanly":
    let bad = ensureForegroundDetailed(cast[HWND](0))
    check not bad.focused
    check bad.strategy == "invalid_hwnd"

  test "computeDragSteps scales adaptively and respects explicit override":
    check computeDragSteps(0, 0, 0, 0, 200, 0) == 1
    check computeDragSteps(0, 0, 960, 0, 350, 0) == 48
    check computeDragSteps(0, 0, 5000, 0, 200, 0) == 120
    check computeDragSteps(0, 0, 100, 0, 200, 7) == 7

  test "dragBetweenDetailed enforces hold settle and breakaway micro-step":
    enableDpiAwareness()
    gDragEvts.setLen(0)
    gDragHwnd = 0
    var thr: Thread[void]
    createThread(thr, dragTestUiThread)
    for _ in 0 ..< 50:
      if gDragHwnd != 0: break
      sleep(20)
    sleep(120)
    let res = dragBetweenDetailed(900, 500, 1500, 800, "left", steps = 0, durationMs = 250, hoverSettleMs = 20, holdMs = 60, releaseDelayMs = 40)
    sleep(80)
    discard PostMessageW(gDragHwnd, WM_CLOSE, 0, 0)
    joinThread(thr)

    check abs(res.startActual.x - 900) <= 1
    check abs(res.startActual.y - 500) <= 1
    check abs(res.endActual.x - 1500) <= 1
    check abs(res.endActual.y - 800) <= 1
    check res.stepsSent >= 20

    var downIdx = -1
    var upIdx = -1
    for i, e in gDragEvts:
      if e.msg == WM_LBUTTONDOWN and downIdx < 0: downIdx = i
      if e.msg == WM_LBUTTONUP: upIdx = i
    check downIdx >= 0
    check upIdx > downIdx
    check abs(gDragEvts[downIdx].x - 900) <= 1
    check abs(gDragEvts[downIdx].y - 500) <= 1
    check abs(gDragEvts[upIdx].x - 1500) <= 1
    check abs(gDragEvts[upIdx].y - 800) <= 1

    # Verify hold gap before first *actual* cursor movement (ignoring Windows zero-delta WM_MOUSEMOVE)
    # and gentle 1px micro-ramp start instead of an 80px teleport.
    var firstMoveIdx = -1
    for i in (downIdx + 1) ..< upIdx:
      if gDragEvts[i].msg == WM_MOUSEMOVE and (gDragEvts[i].x != gDragEvts[downIdx].x or gDragEvts[i].y != gDragEvts[downIdx].y):
        firstMoveIdx = i
        break
    check firstMoveIdx > downIdx
    let holdGap = gDragEvts[firstMoveIdx].tMs - gDragEvts[downIdx].tMs
    let firstDist = hypot(float(gDragEvts[firstMoveIdx].x - gDragEvts[downIdx].x),
                          float(gDragEvts[firstMoveIdx].y - gDragEvts[downIdx].y))
    check holdGap >= 40'u64
    check firstDist <= 4.0
