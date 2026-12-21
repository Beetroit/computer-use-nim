## Pure-Nim contour & edge extractor for turning captured screen regions into
## simplified polylines / SVG `d` paths ready for `draw_path`.
## Modes:
##   - "edges": 3x3 Sobel gradient magnitude + non-maximum suppression + auto threshold (default)
##   - "threshold": grayscale dark-ink threshold (good for line art / sketches / silhouettes)

import std/[algorithm, math, strutils]
import nim_wincap/types as wctypes
import ./path_engine

type
  ContourMode* = enum
    cmEdges = "edges"
    cmThreshold = "threshold"

  ContourResult* = object
    polylines*: seq[Polyline]
    svgPaths*: seq[string]
    thresholdUsed*: int
    rawEdgePixels*: int
    totalPoints*: int
    width*: int
    height*: int
    originLeft*: int32
    originTop*: int32

proc rdpRec(pts: openArray[PointF], i0, i1: int, eps: float64, keep: var seq[bool]) =
  if i1 <= i0 + 1:
    return
  var maxDist = -1.0
  var maxIdx = i0
  let a = pts[i0]
  let b = pts[i1]
  for i in (i0 + 1) ..< i1:
    let d = distPointToSegment(pts[i], a, b)
    if d > maxDist:
      maxDist = d
      maxIdx = i
  if maxDist > eps:
    keep[maxIdx] = true
    rdpRec(pts, i0, maxIdx, eps, keep)
    rdpRec(pts, maxIdx, i1, eps, keep)

proc simplifyRdp*(pts: openArray[PointF], epsilon: float64 = 1.5): seq[PointF] =
  ## Ramer-Douglas-Peucker polyline simplification.
  if pts.len <= 2 or epsilon <= 0.0:
    return @pts
  var keep = newSeq[bool](pts.len)
  keep[0] = true
  keep[^1] = true
  rdpRec(pts, 0, pts.len - 1, epsilon, keep)
  result = newSeqOfCap[PointF](pts.len)
  for i in 0 ..< pts.len:
    if keep[i]:
      result.add(pts[i])

proc toGray(frame: wctypes.Frame): seq[uint8] =
  let n = frame.width * frame.height
  result = newSeq[uint8](n)
  for i in 0 ..< n:
    let off = i * 4
    let b = int(frame.bgra[off])
    let g = int(frame.bgra[off + 1])
    let r = int(frame.bgra[off + 2])
    result[i] = uint8((r * 77 + g * 150 + b * 29) shr 8)

proc otsuThreshold(gray: openArray[uint8]): int =
  var hist: array[256, int]
  for v in gray:
    inc hist[int(v)]
  let total = gray.len
  if total == 0:
    return 128
  var sumAll = 0.0
  for i in 0 .. 255:
    sumAll += float64(i * hist[i])
  var sumB = 0.0
  var wB = 0
  var maxVar = -1.0
  var bestT = 128
  for t in 0 .. 255:
    wB += hist[t]
    if wB == 0: continue
    let wF = total - wB
    if wF == 0: break
    sumB += float64(t * hist[t])
    let mB = sumB / float64(wB)
    let mF = (sumAll - sumB) / float64(wF)
    let v = float64(wB) * float64(wF) * (mB - mF) * (mB - mF)
    if v > maxVar:
      maxVar = v
      bestT = t
  bestT

proc buildEdgeMask(gray: openArray[uint8], w, h: int, threshold: int): tuple[mask: seq[uint8], thrUsed: int, count: int] =
  let n = w * h
  var mag = newSeq[float32](n)
  var dir = newSeq[uint8](n) # 0=H, 1=45, 2=V, 3=135
  var mags: seq[float32] = @[]
  if w >= 3 and h >= 3:
    for y in 1 ..< (h - 1):
      let row = y * w
      for x in 1 ..< (w - 1):
        let idx = row + x
        let tl = float32(gray[idx - w - 1])
        let tc = float32(gray[idx - w])
        let tr = float32(gray[idx - w + 1])
        let ml = float32(gray[idx - 1])
        let mr = float32(gray[idx + 1])
        let bl = float32(gray[idx + w - 1])
        let bc = float32(gray[idx + w])
        let br = float32(gray[idx + w + 1])
        let gx = -tl + tr - 2.0'f32 * ml + 2.0'f32 * mr - bl + br
        let gy = -tl - 2.0'f32 * tc - tr + bl + 2.0'f32 * bc + br
        let m = hypot(gx, gy)
        mag[idx] = m
        if m > 12.0'f32:
          var deg = radToDeg(arctan2(gy, gx))
          if deg < 0.0: deg += 180.0
          if deg < 22.5 or deg >= 157.5: dir[idx] = 0
          elif deg < 67.5: dir[idx] = 1
          elif deg < 112.5: dir[idx] = 2
          else: dir[idx] = 3

  # Non-maximum suppression
  var nms = newSeq[float32](n)
  for y in 1 ..< (h - 1):
    let row = y * w
    for x in 1 ..< (w - 1):
      let idx = row + x
      let m = mag[idx]
      if m <= 1.0'f32: continue
      var a = 0.0'f32
      var b = 0.0'f32
      case dir[idx]
      of 0:
        a = mag[idx - 1]; b = mag[idx + 1]
      of 1:
        a = mag[idx - w + 1]; b = mag[idx + w - 1]
      of 2:
        a = mag[idx - w]; b = mag[idx + w]
      else:
        a = mag[idx - w - 1]; b = mag[idx + w + 1]
      if m >= a and m >= b:
        nms[idx] = m
        if threshold <= 0 and m > 12.0'f32:
          mags.add(m)

  var thr = threshold
  if thr <= 0:
    if mags.len > 0:
      mags.sort()
      let pIdx = min(mags.len - 1, int(float64(mags.len) * 0.72))
      thr = max(35, min(220, int(mags[pIdx])))
    else:
      thr = 80

  var mask = newSeq[uint8](n)
  var cnt = 0
  let tLow = float32(thr) * 0.5'f32
  let tHigh = float32(thr)
  for i in 0 ..< n:
    if nms[i] >= tHigh:
      mask[i] = 2'u8
      inc cnt
    elif nms[i] >= tLow:
      mask[i] = 1'u8

  # One-pass hysteresis promotion of weak pixels touching strong pixels
  if w >= 3 and h >= 3:
    var stack: seq[int] = @[]
    for y in 1 ..< (h - 1):
      let row = y * w
      for x in 1 ..< (w - 1):
        let idx = row + x
        if mask[idx] == 2'u8:
          stack.add(idx)
    while stack.len > 0:
      let idx = stack.pop()
      let x = idx mod w
      let y = idx div w
      for dy in -1 .. 1:
        let ny = y + dy
        if ny < 0 or ny >= h: continue
        for dx in -1 .. 1:
          if dx == 0 and dy == 0: continue
          let nx = x + dx
          if nx < 0 or nx >= w: continue
          let nIdx = ny * w + nx
          if mask[nIdx] == 1'u8:
            mask[nIdx] = 2'u8
            inc cnt
            stack.add(nIdx)

  for i in 0 ..< n:
    mask[i] = if mask[i] == 2'u8: 1'u8 else: 0'u8
  (mask, thr, cnt)

proc buildThresholdMask(gray: openArray[uint8], w, h: int, threshold: int, invert: bool): tuple[mask: seq[uint8], thrUsed: int, count: int] =
  let thr = if threshold <= 0: otsuThreshold(gray) else: clamp(threshold, 1, 254)
  var bin = newSeq[uint8](w * h)
  for i in 0 ..< bin.len:
    let dark = int(gray[i]) <= thr
    bin[i] = if (dark and not invert) or ((not dark) and invert): 1'u8 else: 0'u8

  # Extract 4-connected boundary pixels of the binary mask
  var mask = newSeq[uint8](w * h)
  var cnt = 0
  for y in 0 ..< h:
    for x in 0 ..< w:
      let idx = y * w + x
      if bin[idx] == 0'u8: continue
      let edge = x == 0 or x == w - 1 or y == 0 or y == h - 1 or
                 bin[idx - 1] == 0'u8 or bin[idx + 1] == 0'u8 or
                 bin[idx - w] == 0'u8 or bin[idx + w] == 0'u8
      if edge:
        mask[idx] = 1'u8
        inc cnt
  (mask, thr, cnt)

const N8: array[8, tuple[dx, dy: int]] = [
  (1, 0), (1, 1), (0, 1), (-1, 1),
  (-1, 0), (-1, -1), (0, -1), (1, -1)
]

proc neighborCountAt(mask: openArray[uint8], w, h, x, y: int): int =
  for d in N8:
    let nx = x + d.dx
    let ny = y + d.dy
    if nx >= 0 and nx < w and ny >= 0 and ny < h:
      if mask[ny * w + nx] != 0'u8:
        inc result

proc traceFromAt(mask: openArray[uint8], visited: var seq[uint8], w, h, sx, sy: int,
                 scaleX, scaleY, offsetX, offsetY: float64): seq[PointF] =
  var x = sx
  var y = sy
  var prevDx = 0
  var prevDy = 0
  while true:
    visited[y * w + x] = 1'u8
    result.add(pt(offsetX + float64(x) * scaleX, offsetY + float64(y) * scaleY))
    var bestX = -1
    var bestY = -1
    var bestScore = -1000
    for d in N8:
      let nx = x + d.dx
      let ny = y + d.dy
      if nx < 0 or nx >= w or ny < 0 or ny >= h: continue
      let nIdx = ny * w + nx
      if mask[nIdx] == 0'u8 or visited[nIdx] != 0'u8: continue
      # Prefer continuing straight along the current tangent.
      let dot = if prevDx == 0 and prevDy == 0: 0 else: prevDx * d.dx + prevDy * d.dy
      let score = dot * 10 - (abs(d.dx) + abs(d.dy))
      if score > bestScore:
        bestScore = score
        bestX = nx
        bestY = ny
    if bestX < 0:
      break
    prevDx = bestX - x
    prevDy = bestY - y
    x = bestX
    y = bestY

proc traceContours(mask: openArray[uint8], w, h: int, minLen: int, epsilon: float64,
                   maxContours: int, scaleX, scaleY: float64, offsetX, offsetY: float64): seq[Polyline] =
  var visited = newSeq[uint8](w * h)
  var rawPolys: seq[Polyline] = @[]
  # Pass 1: endpoints (1 neighbor) first for clean open strokes
  for pass in 0 .. 1:
    for y in 0 ..< h:
      for x in 0 ..< w:
        let idx = y * w + x
        if mask[idx] == 0'u8 or visited[idx] != 0'u8: continue
        if pass == 0 and neighborCountAt(mask, w, h, x, y) != 1: continue
        let chain = traceFromAt(mask, visited, w, h, x, y, scaleX, scaleY, offsetX, offsetY)
        if chain.len >= minLen:
          let closed = chain.len >= 6 and dist(chain[0], chain[^1]) <= max(2.5, max(scaleX, scaleY) * 2.5)
          var simp = simplifyRdp(chain, epsilon)
          if closed and simp.len >= 3 and dist(simp[0], simp[^1]) > 0.5:
            simp.add(simp[0])
          if simp.len >= 2:
            rawPolys.add(Polyline(points: simp, closed: closed))

  # Sort longest first so maxContours keeps the most important shapes
  rawPolys.sort(proc(a, b: Polyline): int = cmp(b.points.len, a.points.len))
  if maxContours > 0 and rawPolys.len > maxContours:
    rawPolys.setLen(maxContours)
  rawPolys

proc polylineToSvgPath*(pl: Polyline, decimals: int = 1): string =
  if pl.points.len == 0:
    return ""
  proc fmt(v: float64): string = formatFloat(v, ffDecimal, decimals)
  result = "M " & fmt(pl.points[0].x) & " " & fmt(pl.points[0].y)
  for i in 1 ..< pl.points.len:
    result.add(" L " & fmt(pl.points[i].x) & " " & fmt(pl.points[i].y))
  if pl.closed:
    result.add(" Z")

proc extractContours*(frame: wctypes.Frame,
                      mode: ContourMode = cmEdges,
                      threshold: int = 0,
                      invert: bool = false,
                      minLen: int = 12,
                      epsilon: float64 = 1.5,
                      maxContours: int = 120,
                      absoluteCoords: bool = true): ContourResult =
  ## Extract simplified vector contours and SVG `d` paths from a captured Frame.
  let w = frame.width
  let h = frame.height
  let gray = toGray(frame)
  let (mask, thrUsed, edgeCount) =
    case mode
    of cmEdges: buildEdgeMask(gray, w, h, threshold)
    of cmThreshold: buildThresholdMask(gray, w, h, threshold, invert)

  let scaleX = float64(max(1'i32, frame.origin.width)) / float64(max(1, w))
  let scaleY = float64(max(1'i32, frame.origin.height)) / float64(max(1, h))
  let offX = if absoluteCoords: float64(frame.origin.left) else: 0.0
  let offY = if absoluteCoords: float64(frame.origin.top) else: 0.0

  let polys = traceContours(mask, w, h, max(3, minLen), max(0.25, epsilon), maxContours, scaleX, scaleY, offX, offY)
  var svgs = newSeqOfCap[string](polys.len)
  var totalPts = 0
  for pl in polys:
    svgs.add(polylineToSvgPath(pl))
    totalPts += pl.points.len

  ContourResult(
    polylines: polys,
    svgPaths: svgs,
    thresholdUsed: thrUsed,
    rawEdgePixels: edgeCount,
    totalPoints: totalPts,
    width: w,
    height: h,
    originLeft: frame.origin.left,
    originTop: frame.origin.top
  )
