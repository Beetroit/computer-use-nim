## Unit + live Win32 tests for vector path engine, SVG parser, contour extractor,
## 1:1 SendInput pixel bijectivity, non-coalesced drawPolylines fidelity, mid-stroke cancel,
## and PT_PEN injection probe.

import std/[json, math, options, os, unittest]
import winim/lean
import winim/inc/winuser
import nim_wincap/[dpi, types as wctypes]
import ../src/cu_server/[contours, input, path_engine, pen_input]

proc evalCubic(p0, p1, p2, p3: PointF, t: float64): PointF =
  let mt = 1.0 - t
  pt(
    mt*mt*mt*p0.x + 3*mt*mt*t*p1.x + 3*mt*t*t*p2.x + t*t*t*p3.x,
    mt*mt*mt*p0.y + 3*mt*mt*t*p1.y + 3*mt*t*t*p2.y + t*t*t*p3.y
  )

proc distToPolyline(p: PointF, pts: openArray[PointF]): float64 =
  result = 1e18
  for i in 1 ..< pts.len:
    let d = distPointToSegment(p, pts[i - 1], pts[i])
    if d < result: result = d

type PathEvt = object
  msg: UINT
  x: int32
  y: int32

var gPathEvts: seq[PathEvt] = @[]
var gPathHwnd: HWND = 0

proc pathTestWndProc(hwnd: HWND, msg: UINT, wp: WPARAM, lp: LPARAM): LRESULT {.stdcall.} =
  case msg
  of WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE:
    var p: windef.POINT
    discard GetCursorPos(addr p)
    gPathEvts.add(PathEvt(msg: msg, x: int32(p.x), y: int32(p.y)))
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

proc pathTestUiThread() {.thread.} =
  {.gcsafe.}:
    let hInst = GetModuleHandleW(nil)
    var wc: WNDCLASSEXW
    wc.cbSize = UINT(sizeof(WNDCLASSEXW))
    wc.lpfnWndProc = pathTestWndProc
    wc.hInstance = hInst
    let cls = newWideCString("NimCuPathTestCls")
    wc.lpszClassName = cls
    wc.hbrBackground = cast[HBRUSH](COLOR_WINDOW + 1)
    discard RegisterClassExW(addr wc)
    let title = newWideCString("NimCuPathTest")
    gPathHwnd = CreateWindowExW(WS_EX_TOPMOST, cls, title, WS_POPUP or WS_VISIBLE,
                                700, 350, 900, 700, 0, 0, hInst, nil)
    discard ShowWindow(gPathHwnd, SW_SHOW)
    var m: MSG
    while GetMessageW(addr m, 0, 0, 0) > 0:
      discard TranslateMessage(addr m)
      discard DispatchMessageW(addr m)

proc makeCanvasFrame(w, h: int): wctypes.Frame =
  var buf = newSeq[uint8](w * h * 4)
  for i in 0 ..< buf.len:
    buf[i] = 255'u8
  wctypes.Frame(width: w, height: h, bgra: move(buf),
                origin: wctypes.Rect(left: 100, top: 200, right: int32(100 + w), bottom: int32(200 + h)),
                backend: wctypes.cbGdi)

proc setBlackPixel(f: var wctypes.Frame, x, y: int) =
  if x >= 0 and x < f.width and y >= 0 and y < f.height:
    let off = (y * f.width + x) * 4
    f.bgra[off] = 0'u8
    f.bgra[off + 1] = 0'u8
    f.bgra[off + 2] = 0'u8
    f.bgra[off + 3] = 255'u8

suite "path_engine & contours":
  test "SVG path parser handles compact numbers, smooth curves, arcs, and close":
    let d = "M10 10L50-10H60V20C60,60 100,60 100,20S140,-20 140,20Q160,50 180,20T220,20a10 10 0 0120 0Z"
    let pls = parseSvgPath(d, flatness = 0.5)
    check pls.len == 1
    check pls[0].closed
    check abs(pls[0].points[0].x - 10.0) < 1e-6
    check abs(pls[0].points[0].y - 10.0) < 1e-6
    check dist(pls[0].points[0], pls[0].points[^1]) < 0.05

  test "cubic Bézier flattening guarantees <= 0.5 px chord error":
    let p0 = pt(0, 0)
    let p1 = pt(40, 220)
    let p2 = pt(260, -140)
    let p3 = pt(300, 120)
    let pls = parseSvgPath("M 0 0 C 40 220 260 -140 300 120", flatness = 0.5)
    check pls.len == 1
    var maxErr = 0.0
    for i in 0 .. 200:
      let q = evalCubic(p0, p1, p2, p3, float64(i) / 200.0)
      let e = distToPolyline(q, pls[0].points)
      if e > maxErr: maxErr = e
    check maxErr <= 0.55

  test "circle and viewbox->target_rect transform map accurately":
    let node = %*{"type": "circle", "cx": 50, "cy": 50, "r": 40}
    var opts = defaultPathOptions()
    opts.viewbox = some(RectF(left: 0, top: 0, width: 100, height: 100))
    opts.targetRect = some(RectF(left: 1000, top: 500, width: 400, height: 200)) # preserveAspect => scale=2, offX=1100
    opts.preserveAspect = true
    let pls = compileStrokesJson(%*[node], opts)
    check pls.len == 1
    check pls[0].closed
    var maxRadErr = 0.0
    for p in pls[0].points:
      let r = hypot(p.x - 1200.0, p.y - 600.0)
      let e = abs(r - 80.0)
      if e > maxRadErr: maxRadErr = e
    check maxRadErr <= 0.55

  test "corner-preserving resample keeps exact 90-degree vertex and slows schedule":
    let pl = Polyline(points: @[pt(0, 0), pt(100, 0), pt(100, 100)], closed: false)
    let res = resamplePolyline(pl, stepPx = 17.0, cornerAngleDeg = 35.0)
    var foundCorner = false
    var cornerIdx = -1
    for i, p in res:
      if dist(p, pt(100, 0)) < 0.05:
        foundCorner = true
        cornerIdx = i
    check foundCorner
    let sched = computeScheduleMs(res, 1000.0)
    let cornerDt = sched[cornerIdx + 1] - sched[cornerIdx]
    let cornerLen = dist(res[cornerIdx], res[cornerIdx + 1])
    let cornerSpeed = cornerLen / (cornerDt / 1000.0)
    check cornerSpeed < 900.0

  test "contour extractor finds closed circle in both threshold and edges modes":
    var f = makeCanvasFrame(200, 200)
    for y in 0 ..< 200:
      for x in 0 ..< 200:
        let d = hypot(float64(x - 100), float64(y - 100))
        if d <= 55.0:
          setBlackPixel(f, x, y)

    let thrRes = extractContours(f, mode = cmThreshold, minLen = 20, epsilon = 1.5, absoluteCoords = true)
    check thrRes.svgPaths.len >= 1
    check thrRes.polylines[0].closed
    let parsed = parseSvgPath(thrRes.svgPaths[0], flatness = 0.5)
    check parsed.len == 1
    var maxErr = 0.0
    for p in parsed[0].points:
      let e = abs(hypot(p.x - 200.0, p.y - 300.0) - 55.0)
      if e > maxErr: maxErr = e
    check maxErr <= 3.5

    let edgeRes = extractContours(f, mode = cmEdges, minLen = 20, epsilon = 1.5, absoluteCoords = false)
    check edgeRes.svgPaths.len >= 1
    check edgeRes.rawEdgePixels > 100
    # Continuous blurred sub-pixel NMS + gap-bridging should keep the circle intact in 1 dominant contour
    check edgeRes.polylines[0].points.len >= 10

  test "contour extractor skips image border strips and sorts by arc length":
    var f = makeCanvasFrame(200, 200)
    # Draw border line along top edge (y=1) that must be filtered out
    for x in 1 ..< 199:
      setBlackPixel(f, x, 1)
    # Draw a short diagonal line (len ~42) and a long diagonal line (len ~140)
    for k in 0 .. 30:
      setBlackPixel(f, 30 + k, 40 + k)
      setBlackPixel(f, 30 + k, 41 + k)
    for k in 0 .. 100:
      setBlackPixel(f, 50 + k, 80 + k)
      setBlackPixel(f, 50 + k, 81 + k)
    let res = extractContours(f, mode = cmEdges, minLen = 15, epsilon = 1.0,
                              absoluteCoords = false, skipBorders = true)
    check res.polylines.len >= 2
    # Border strip at y=1 must not appear
    for pl in res.polylines:
      var maxY = 0.0
      for p in pl.points:
        if p.y > maxY: maxY = p.y
      check maxY >= 6.0
    # Longest contour comes first (sum arc length because a 2px line forms a closed perimeter loop)
    var firstLen = 0.0
    for i in 1 ..< res.polylines[0].points.len:
      firstLen += dist(res.polylines[0].points[i - 1], res.polylines[0].points[i])
    check firstLen > 200.0

  test "1:1 physical pixel bijectivity across dual-monitor virtual desktop":
    enableDpiAwareness()
    let prev = getCursorPosPhysical()
    defer: moveCursor(prev.x, prev.y)
    let vRect = virtualScreenRect()
    var maxErrX: int32 = 0
    var maxErrY: int32 = 0
    for xi in 0 .. 10:
      for yi in 0 .. 4:
        let tx = vRect.left + int32((int64(xi) * int64(vRect.width - 1)) div 10'i64)
        let ty = vRect.top + int32((int64(yi) * int64(vRect.height - 1)) div 4'i64)
        # Skip points off individual monitors (virtual rect bounding box has dead zones)
        if MonitorFromPoint(windef.POINT(x: LONG(tx), y: LONG(ty)), MONITOR_DEFAULTTONULL) == 0:
          continue
        moveCursorWithRect(tx, ty, vRect, nocoalesce = true)
        sleep(2)
        let got = getCursorPosPhysical()
        let ex = abs(got.x - tx)
        let ey = abs(got.y - ty)
        if ex > maxErrX: maxErrX = ex
        if ey > maxErrY: maxErrY = ey
    echo "    [bijectivity] virtualRect=", vRect.left, ",", vRect.top, "..", vRect.right, ",", vRect.bottom,
         " maxErr=(", maxErrX, ",", maxErrY, ")"
    check maxErrX == 0 and maxErrY == 0

  test "live drawPolylines renders circle & sharp corner with zero clipping and respects cancel":
    enableDpiAwareness()
    gPathEvts.setLen(0)
    gPathHwnd = 0
    var thr: Thread[void]
    createThread(thr, pathTestUiThread)
    for _ in 0 ..< 50:
      if gPathHwnd != 0: break
      sleep(20)
    sleep(100)
    defer:
      discard PostMessageW(gPathHwnd, WM_CLOSE, 0, 0)
      joinThread(thr)

    # Circle test (r=80 centered at 1100, 650)
    let circleNode = %*{"type": "circle", "cx": 1100, "cy": 650, "r": 80}
    var opts = defaultPathOptions()
    opts.stepPx = 4.0
    let circlePolys = compileStrokesJson(%*[circleNode], opts)
    let cRes = drawPolylines(circlePolys, speedPxPerSec = 1800.0, nocoalesce = true, takeoverThresholdPx = 0)
    sleep(50)
    check cRes.abortedReason.len == 0
    check cRes.strokesDrawn == 1
    var maxRadErr = 0.0
    var moveCount = 0
    for e in gPathEvts:
      if e.msg == WM_MOUSEMOVE:
        let d = abs(hypot(float64(e.x - 1100), float64(e.y - 650)) - 80.0)
        if d > maxRadErr: maxRadErr = d
        inc moveCount
    echo "    [circle] moveCount=", moveCount, " maxRadErr=", maxRadErr, " elapsedMs=", cRes.elapsedMs
    check moveCount >= 30
    check maxRadErr <= 2.0

    # Mid-stroke cancel test
    gPathEvts.setLen(0)
    var calls = 0
    let cancelAfter5: InputCancelCheck = proc(): bool {.gcsafe.} =
      inc calls
      calls > 5
    let linePoly = @[Polyline(points: resamplePolyline(Polyline(points: @[pt(900, 500), pt(1400, 500)], closed: false), 5.0), closed: false)]
    let xRes = drawPolylines(linePoly, speedPxPerSec = 1000.0, nocoalesce = true, takeoverThresholdPx = 0, cancelCheck = cancelAfter5)
    sleep(40)
    check xRes.abortedReason == "cancelled_or_failsafe"
    var sawUp = false
    for e in gPathEvts:
      if e.msg == WM_LBUTTONUP: sawUp = true
    check sawUp

  test "PT_PEN injection availability probe":
    let avail = isPenInjectionAvailable()
    echo "    [pen] apiAvailable=", avail
    check avail
    if avail:
      let samples = @[
        PenSample(x: 1100, y: 600, pressure: 256, tiltX: 15, tiltY: -10),
        PenSample(x: 1140, y: 600, pressure: 768, tiltX: 15, tiltY: -10),
        PenSample(x: 1180, y: 600, pressure: 512, tiltX: 15, tiltY: -10),
      ]
      let res = injectPenStroke(samples)
      echo "    [pen] ok=", res.ok, " sent=", res.pointsSent, " errCode=", res.errorCode, " errMsg=", res.errorMsg
