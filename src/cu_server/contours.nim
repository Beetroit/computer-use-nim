## Pure-Nim contour & edge extractor for turning captured screen regions into
## simplified polylines / SVG `d` paths ready for `draw_path`.
## Modes:
##   - "edges": 5x5 separable Gaussian blur -> Sobel -> bilinear sub-pixel NMS ->
##              8-connected hysteresis -> chain trace -> endpoint gap-bridging ->
##              arc-length sort -> RDP simplification (default)
##   - "threshold": Otsu grayscale dark-ink boundary tracing (good for line art/silhouettes)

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

const N8: array[8, tuple[dx, dy: int]] = [
  (1, 0), (1, 1), (0, 1), (-1, 1),
  (-1, 0), (-1, -1), (0, -1), (1, -1)
]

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

proc polyArcLength(pts: openArray[PointF]): float64 =
  for i in 1 ..< pts.len:
    result += dist(pts[i - 1], pts[i])

proc toGrayFloat(frame: wctypes.Frame): seq[float32] =
  let n = frame.width * frame.height
  result = newSeq[float32](n)
  for i in 0 ..< n:
    let off = i * 4
    let b = float32(frame.bgra[off])
    let g = float32(frame.bgra[off + 1])
    let r = float32(frame.bgra[off + 2])
    result[i] = r * 0.299'f32 + g * 0.587'f32 + b * 0.114'f32

proc gaussBlur5(src: seq[float32], w, h: int): seq[float32] =
  ## Separable 5x5 Gaussian smoothing ([1, 4, 6, 4, 1] / 16) to suppress JPEG/texture noise.
  const K = [1.0'f32, 4.0'f32, 6.0'f32, 4.0'f32, 1.0'f32]
  var tmp = newSeq[float32](w * h)
  for y in 0 ..< h:
    let row = y * w
    for x in 0 ..< w:
      var s = 0.0'f32
      for i in -2 .. 2:
        s += src[row + clamp(x + i, 0, w - 1)] * K[i + 2]
      tmp[row + x] = s * 0.0625'f32
  result = newSeq[float32](w * h)
  for y in 0 ..< h:
    let row = y * w
    for x in 0 ..< w:
      var s = 0.0'f32
      for i in -2 .. 2:
        s += tmp[clamp(y + i, 0, h - 1) * w + x] * K[i + 2]
      result[row + x] = s * 0.0625'f32

proc otsuThreshold(gray: openArray[float32]): int =
  var hist: array[256, int]
  for v in gray:
    inc hist[clamp(int(v), 0, 255)]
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

proc buildEdgeMask(grayIn: seq[float32], w, h: int, threshold: int,
                   useBlur: bool): tuple[mask: seq[uint8], thrUsed: int, count: int] =
  let n = w * h
  let gray = if useBlur and w >= 5 and h >= 5: gaussBlur5(grayIn, w, h) else: grayIn
  var mag = newSeq[float32](n)
  var gxBuf = newSeq[float32](n)
  var gyBuf = newSeq[float32](n)
  if w >= 3 and h >= 3:
    for y in 1 ..< (h - 1):
      let row = y * w
      for x in 1 ..< (w - 1):
        let idx = row + x
        let gx = -gray[idx - w - 1] + gray[idx - w + 1] -
                 2.0'f32 * gray[idx - 1] + 2.0'f32 * gray[idx + 1] -
                 gray[idx + w - 1] + gray[idx + w + 1]
        let gy = -gray[idx - w - 1] - 2.0'f32 * gray[idx - w] - gray[idx - w + 1] +
                 gray[idx + w - 1] + 2.0'f32 * gray[idx + w] + gray[idx + w + 1]
        gxBuf[idx] = gx
        gyBuf[idx] = gy
        mag[idx] = hypot(gx, gy)

  # Bilinear sub-pixel NMS along exact gradient normal (preserves diagonal curves cleanly)
  var nms = newSeq[float32](n)
  var mags: seq[float32] = @[]
  if w >= 3 and h >= 3:
    for y in 1 ..< (h - 1):
      let row = y * w
      for x in 1 ..< (w - 1):
        let idx = row + x
        let m = mag[idx]
        if m < 8.0'f32: continue
        let ux = gxBuf[idx] / m
        let uy = gyBuf[idx] / m
        template sampleBilin(fx, fy: float32): float32 =
          let x0 = clamp(int(floor(fx)), 0, w - 1)
          let y0 = clamp(int(floor(fy)), 0, h - 1)
          let x1 = min(x0 + 1, w - 1)
          let y1 = min(y0 + 1, h - 1)
          let ax = fx - float32(x0)
          let ay = fy - float32(y0)
          let v00 = mag[y0 * w + x0]
          let v10 = mag[y0 * w + x1]
          let v01 = mag[y1 * w + x0]
          let v11 = mag[y1 * w + x1]
          (v00 * (1.0'f32 - ax) + v10 * ax) * (1.0'f32 - ay) +
          (v01 * (1.0'f32 - ax) + v11 * ax) * ay
        let m1 = sampleBilin(float32(x) + ux, float32(y) + uy)
        let m2 = sampleBilin(float32(x) - ux, float32(y) - uy)
        if m >= m1 and m >= m2:
          nms[idx] = m
          if threshold <= 0 and m > 10.0'f32:
            mags.add(m)

  var thr = threshold
  if thr <= 0:
    if mags.len > 0:
      mags.sort()
      let pIdx = min(mags.len - 1, int(float64(mags.len) * 0.72))
      thr = max(28, min(180, int(mags[pIdx])))
    else:
      thr = 45

  var mask = newSeq[uint8](n)
  var stack: seq[int] = @[]
  var cnt = 0
  let tHigh = float32(thr)
  let tLow = tHigh * 0.45'f32
  for i in 0 ..< n:
    if nms[i] >= tHigh:
      mask[i] = 2'u8
      inc cnt
      stack.add(i)
    elif nms[i] >= tLow:
      mask[i] = 1'u8

  # Full 8-connected hysteresis promotion of weak edges linked to strong edges
  while stack.len > 0:
    let idx = stack.pop()
    let x = idx mod w
    let y = idx div w
    for d in N8:
      let nx = x + d.dx
      let ny = y + d.dy
      if nx >= 0 and nx < w and ny >= 0 and ny < h:
        let nIdx = ny * w + nx
        if mask[nIdx] == 1'u8:
          mask[nIdx] = 2'u8
          inc cnt
          stack.add(nIdx)

  for i in 0 ..< n:
    mask[i] = if mask[i] == 2'u8: 1'u8 else: 0'u8
  (mask, thr, cnt)

proc buildThresholdMask(gray: openArray[float32], w, h: int, threshold: int,
                        invert: bool): tuple[mask: seq[uint8], thrUsed: int, count: int] =
  let thr = if threshold <= 0: otsuThreshold(gray) else: clamp(threshold, 1, 254)
  var bin = newSeq[uint8](w * h)
  for i in 0 ..< bin.len:
    let dark = int(gray[i]) <= thr
    bin[i] = if (dark and not invert) or ((not dark) and invert): 1'u8 else: 0'u8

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

proc neighborCountAt(mask: openArray[uint8], w, h, x, y: int): int =
  for d in N8:
    let nx = x + d.dx
    let ny = y + d.dy
    if nx >= 0 and nx < w and ny >= 0 and ny < h:
      if mask[ny * w + nx] != 0'u8:
        inc result

proc traceFromAt(mask: openArray[uint8], visited: var seq[uint8], w, h, sx, sy: int): seq[PointF] =
  var x = sx
  var y = sy
  var prevDx = 0
  var prevDy = 0
  while true:
    visited[y * w + x] = 1'u8
    result.add(pt(float64(x), float64(y)))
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

proc bridgeEndpoints(chainsIn: seq[seq[PointF]], maxGapPx: float64): seq[seq[PointF]] =
  ## Greedily stitch open chain endpoints separated by <= maxGapPx (in frame-pixel space).
  result = chainsIn
  if maxGapPx <= 0.0 or result.len < 2:
    return
  var changed = true
  while changed:
    changed = false
    var i = 0
    while i < result.len:
      var bestJ = -1
      var bestMode = 0 # 0: a1-b0, 1: a1-b1, 2: a0-b0, 3: a0-b1
      var bestD = maxGapPx
      let pa0 = result[i][0]
      let pa1 = result[i][^1]
      for j in (i + 1) ..< result.len:
        let pb0 = result[j][0]
        let pb1 = result[j][^1]
        for mode, d in [dist(pa1, pb0), dist(pa1, pb1), dist(pa0, pb0), dist(pa0, pb1)]:
          if d < bestD:
            bestD = d
            bestJ = j
            bestMode = mode
      if bestJ >= 0:
        var b = move(result[bestJ])
        result.delete(bestJ)
        case bestMode
        of 0:
          result[i].add(b)
        of 1:
          b.reverse()
          result[i].add(b)
        of 2:
          result[i].reverse()
          result[i].add(b)
        else:
          b.add(result[i])
          result[i] = move(b)
        changed = true
      else:
        inc i

proc isBorderStrip(pts: openArray[PointF], w, h: int, margin: float64 = 6.0): bool =
  var minX = 1e18
  var maxX = -1e18
  var minY = 1e18
  var maxY = -1e18
  for p in pts:
    if p.x < minX: minX = p.x
    if p.x > maxX: maxX = p.x
    if p.y < minY: minY = p.y
    if p.y > maxY: maxY = p.y
  maxX < margin or minX > float64(w) - margin or
  maxY < margin or minY > float64(h) - margin

proc traceContours(mask: openArray[uint8], w, h: int, minLen: int, epsilon: float64,
                   maxContours: int, scaleX, scaleY, offsetX, offsetY: float64,
                   bridgeGapPx: float64, skipBorders: bool): seq[Polyline] =
  var visited = newSeq[uint8](w * h)
  var rawChains: seq[seq[PointF]] = @[]
  # Pass 1: endpoints (1 neighbor) first for clean open strokes
  for pass in 0 .. 1:
    for y in 0 ..< h:
      for x in 0 ..< w:
        let idx = y * w + x
        if mask[idx] == 0'u8 or visited[idx] != 0'u8: continue
        if pass == 0 and neighborCountAt(mask, w, h, x, y) != 1: continue
        let chain = traceFromAt(mask, visited, w, h, x, y)
        if chain.len >= max(3, min(minLen, 8)):
          rawChains.add(chain)

  let merged =
    if bridgeGapPx > 0.0: bridgeEndpoints(move(rawChains), bridgeGapPx)
    else: move(rawChains)

  type PolyItem = object
    poly: Polyline
    length: float64

  let minArc = float64(max(3, minLen))
  var items: seq[PolyItem] = @[]
  for ch in merged:
    if ch.len < 2: continue
    if skipBorders and isBorderStrip(ch, w, h, 6.0):
      continue
    let rawLen = polyArcLength(ch)
    if rawLen < minArc:
      continue
    let closedPx = ch.len >= 6 and dist(ch[0], ch[^1]) <= max(2.5, bridgeGapPx)
    var scaled = newSeqOfCap[PointF](ch.len)
    for p in ch:
      scaled.add(pt(offsetX + p.x * scaleX, offsetY + p.y * scaleY))
    var simp = simplifyRdp(scaled, epsilon)
    if closedPx and simp.len >= 3 and dist(simp[0], simp[^1]) > 0.5:
      simp.add(simp[0])
    if simp.len >= 2:
      items.add(PolyItem(poly: Polyline(points: move(simp), closed: closedPx), length: polyArcLength(scaled)))

  # Sort by true arc length descending so maxContours retains major continuous shapes
  items.sort(proc(a, b: PolyItem): int = cmp(b.length, a.length))
  if maxContours > 0 and items.len > maxContours:
    items.setLen(maxContours)
  result = newSeqOfCap[Polyline](items.len)
  for it in items:
    result.add(it.poly)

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
                      absoluteCoords: bool = true,
                      blur: bool = true,
                      bridgeGapPx: float64 = 4.5,
                      skipBorders: bool = true): ContourResult =
  ## Extract simplified vector contours and SVG `d` paths from a captured Frame.
  let w = frame.width
  let h = frame.height
  let gray = toGrayFloat(frame)
  let (mask, thrUsed, edgeCount) =
    case mode
    of cmEdges: buildEdgeMask(gray, w, h, threshold, useBlur = blur)
    of cmThreshold: buildThresholdMask(gray, w, h, threshold, invert)

  let scaleX = float64(max(1'i32, frame.origin.width)) / float64(max(1, w))
  let scaleY = float64(max(1'i32, frame.origin.height)) / float64(max(1, h))
  let offX = if absoluteCoords: float64(frame.origin.left) else: 0.0
  let offY = if absoluteCoords: float64(frame.origin.top) else: 0.0

  let polys = traceContours(
    mask, w, h, max(3, minLen), max(0.25, epsilon), maxContours,
    scaleX, scaleY, offX, offY,
    bridgeGapPx = max(0.0, bridgeGapPx),
    skipBorders = skipBorders
  )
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
