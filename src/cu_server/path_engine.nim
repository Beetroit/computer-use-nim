## Pure-Nim vector path engine for hair-accurate desktop drawing.
## Supports full SVG path `d` syntax (M/L/H/V/C/S/Q/T/A/Z), structured JSON primitives
## (polyline, cubic/quad Bézier, centripetal Catmull-Rom, circle, ellipse, arc, rounded rect),
## adaptive De Casteljau flattening (<= 0.5 px), corner-preserving arc-length resampling,
## viewbox -> target_rect mapping, and curvature-aware velocity profiling.

import std/[json, math, options, strutils]

type
  PointF* = object
    x*: float64
    y*: float64

  RectF* = object
    left*: float64
    top*: float64
    width*: float64
    height*: float64

  Polyline* = object
    points*: seq[PointF]
    closed*: bool

  PathOptions* = object
    flatness*: float64
    stepPx*: float64
    cornerAngleDeg*: float64
    viewbox*: Option[RectF]
    targetRect*: Option[RectF]
    preserveAspect*: bool

proc defaultPathOptions*(): PathOptions =
  PathOptions(
    flatness: 0.5,
    stepPx: 2.0,
    cornerAngleDeg: 35.0,
    viewbox: none(RectF),
    targetRect: none(RectF),
    preserveAspect: true
  )

proc pt*(x, y: float64): PointF {.inline.} =
  PointF(x: x, y: y)

proc dist*(a, b: PointF): float64 {.inline.} =
  hypot(b.x - a.x, b.y - a.y)

proc distPointToSegment*(p, a, b: PointF): float64 =
  let vx = b.x - a.x
  let vy = b.y - a.y
  let wx = p.x - a.x
  let wy = p.y - a.y
  let lenSq = vx * vx + vy * vy
  if lenSq <= 1e-12:
    return hypot(wx, wy)
  let t = clamp((wx * vx + wy * vy) / lenSq, 0.0, 1.0)
  hypot(p.x - (a.x + t * vx), p.y - (a.y + t * vy))

proc midpoint(a, b: PointF): PointF {.inline.} =
  pt((a.x + b.x) * 0.5, (a.y + b.y) * 0.5)

proc flattenQuadRec(p0, p1, p2: PointF, flatness: float64, depth: int, outPts: var seq[PointF]) =
  if depth >= 12 or distPointToSegment(p1, p0, p2) <= flatness:
    outPts.add(p2)
    return
  let p01 = midpoint(p0, p1)
  let p12 = midpoint(p1, p2)
  let p012 = midpoint(p01, p12)
  flattenQuadRec(p0, p01, p012, flatness, depth + 1, outPts)
  flattenQuadRec(p012, p12, p2, flatness, depth + 1, outPts)

proc flattenCubicRec(p0, p1, p2, p3: PointF, flatness: float64, depth: int, outPts: var seq[PointF]) =
  if depth >= 12 or (distPointToSegment(p1, p0, p3) <= flatness and distPointToSegment(p2, p0, p3) <= flatness):
    outPts.add(p3)
    return
  let p01 = midpoint(p0, p1)
  let p12 = midpoint(p1, p2)
  let p23 = midpoint(p2, p3)
  let p012 = midpoint(p01, p12)
  let p123 = midpoint(p12, p23)
  let p0123 = midpoint(p012, p123)
  flattenCubicRec(p0, p01, p012, p0123, flatness, depth + 1, outPts)
  flattenCubicRec(p0123, p123, p23, p3, flatness, depth + 1, outPts)

proc sampleEllipseArc*(cx, cy, rxIn, ryIn, startRad, deltaRad, rotRad, flatness: float64,
                       includeStart: bool, outPts: var seq[PointF]) =
  let rx = abs(rxIn)
  let ry = abs(ryIn)
  if rx <= 1e-9 and ry <= 1e-9:
    if includeStart:
      outPts.add(pt(cx, cy))
    return
  let rMax = max(rx, ry)
  let safeFlat = max(0.05, min(flatness, rMax * 0.5))
  # Maximum angle where chord error r*(1 - cos(dtheta/2)) <= safeFlat.
  let cosArg = clamp(1.0 - safeFlat / rMax, -1.0, 1.0)
  let maxStepAngle = max(0.015, 2.0 * arccos(cosArg))
  let segs = max(1, int(ceil(abs(deltaRad) / maxStepAngle)))
  let cosRot = cos(rotRad)
  let sinRot = sin(rotRad)
  let startIdx = if includeStart: 0 else: 1
  for i in startIdx .. segs:
    let theta = startRad + deltaRad * (float64(i) / float64(segs))
    let lx = rx * cos(theta)
    let ly = ry * sin(theta)
    let wx = cx + cosRot * lx - sinRot * ly
    let wy = cy + sinRot * lx + cosRot * ly
    outPts.add(pt(wx, wy))

proc vecAngle(ux, uy, vx, vy: float64): float64 =
  let dot = ux * vx + uy * vy
  let nu = hypot(ux, uy)
  let nv = hypot(vx, vy)
  if nu <= 1e-12 or nv <= 1e-12:
    return 0.0
  let c = clamp(dot / (nu * nv), -1.0, 1.0)
  let ang = arccos(c)
  if ux * vy - uy * vx < 0.0: -ang else: ang

proc flattenSvgArc(p0, p1: PointF, rxIn, ryIn, xAxisRotDeg: float64,
                   largeArcFlag, sweepFlag: bool, flatness: float64,
                   outPts: var seq[PointF]) =
  ## W3C SVG 1.1 Appendix F.6.5 endpoint-to-center arc parameterization.
  if dist(p0, p1) <= 1e-9:
    outPts.add(p1)
    return
  var rx = abs(rxIn)
  var ry = abs(ryIn)
  if rx <= 1e-9 or ry <= 1e-9:
    outPts.add(p1)
    return
  let phi = degToRad(xAxisRotDeg mod 360.0)
  let cosPhi = cos(phi)
  let sinPhi = sin(phi)

  let dx2 = (p0.x - p1.x) * 0.5
  let dy2 = (p0.y - p1.y) * 0.5
  let x1p = cosPhi * dx2 + sinPhi * dy2
  let y1p = -sinPhi * dx2 + cosPhi * dy2

  # Scale radii up if endpoints are farther apart than ellipse diameter.
  let lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
  if lam > 1.0:
    let s = sqrt(lam)
    rx *= s
    ry *= s

  let rx2 = rx * rx
  let ry2 = ry * ry
  let x1p2 = x1p * x1p
  let y1p2 = y1p * y1p
  let denom = rx2 * y1p2 + ry2 * x1p2
  var num = rx2 * ry2 - denom
  if num < 0.0: num = 0.0
  var factor = if denom > 1e-12: sqrt(num / denom) else: 0.0
  if largeArcFlag == sweepFlag:
    factor = -factor

  let cxp = factor * ((rx * y1p) / ry)
  let cyp = factor * (-(ry * x1p) / rx)
  let cx = cosPhi * cxp - sinPhi * cyp + (p0.x + p1.x) * 0.5
  let cy = sinPhi * cxp + cosPhi * cyp + (p0.y + p1.y) * 0.5

  let ux = (x1p - cxp) / rx
  let uy = (y1p - cyp) / ry
  let vx = (-x1p - cxp) / rx
  let vy = (-y1p - cyp) / ry
  let theta1 = vecAngle(1.0, 0.0, ux, uy)
  var dtheta = vecAngle(ux, uy, vx, vy)
  if not sweepFlag and dtheta > 0.0:
    dtheta -= 2.0 * PI
  elif sweepFlag and dtheta < 0.0:
    dtheta += 2.0 * PI

  sampleEllipseArc(cx, cy, rx, ry, theta1, dtheta, phi, flatness, includeStart = false, outPts)

# ---------------------------------------------------------------------------
# SVG path `d` parser
# ---------------------------------------------------------------------------

type SvgLexer = object
  src: string
  pos: int

proc skipSep(lex: var SvgLexer) =
  while lex.pos < lex.src.len and lex.src[lex.pos] in {' ', '\t', '\r', '\n', ','}:
    inc lex.pos

proc hasNumber(lex: var SvgLexer): bool =
  lex.skipSep()
  if lex.pos >= lex.src.len:
    return false
  lex.src[lex.pos] in {'0'..'9', '+', '-', '.'}

proc readNumber(lex: var SvgLexer): float64 =
  lex.skipSep()
  if lex.pos >= lex.src.len:
    raise newException(ValueError, "Unexpected end of SVG path while reading number.")
  let start = lex.pos
  if lex.src[lex.pos] in {'+', '-'}:
    inc lex.pos
  var hasDigits = false
  var hasDot = false
  while lex.pos < lex.src.len:
    let ch = lex.src[lex.pos]
    if ch in {'0'..'9'}:
      hasDigits = true
      inc lex.pos
    elif ch == '.' and not hasDot:
      hasDot = true
      inc lex.pos
    else:
      break
  if lex.pos < lex.src.len and lex.src[lex.pos] in {'e', 'E'}:
    let expPos = lex.pos
    inc lex.pos
    if lex.pos < lex.src.len and lex.src[lex.pos] in {'+', '-'}:
      inc lex.pos
    var expDigits = false
    while lex.pos < lex.src.len and lex.src[lex.pos] in {'0'..'9'}:
      expDigits = true
      inc lex.pos
    if not expDigits:
      lex.pos = expPos
  if not hasDigits:
    raise newException(ValueError, "Invalid number in SVG path at offset " & $start)
  parseFloat(lex.src[start ..< lex.pos])

proc readFlag(lex: var SvgLexer): bool =
  lex.skipSep()
  if lex.pos >= lex.src.len:
    raise newException(ValueError, "Unexpected end of SVG path while reading arc flag.")
  let ch = lex.src[lex.pos]
  if ch == '0':
    inc lex.pos
    return false
  elif ch == '1':
    inc lex.pos
    return true
  raise newException(ValueError, "Invalid SVG arc flag '" & $ch & "' at offset " & $lex.pos)

proc parseSvgPath*(d: string, flatness: float64 = 0.5): seq[Polyline] =
  ## Parse an SVG `d` path string into flattened polylines.
  let safeFlat = max(0.05, flatness)
  var lex = SvgLexer(src: d, pos: 0)
  var cur = pt(0.0, 0.0)
  var subStart = pt(0.0, 0.0)
  var lastCtrl = pt(0.0, 0.0)
  var prevCmd = '\0'
  var cmd = '\0'
  var active: seq[PointF] = @[]
  var hasActive = false

  template flushActive(isClosed: bool) =
    if hasActive and active.len > 0:
      result.add(Polyline(points: move(active), closed: isClosed))
      active = @[]
    hasActive = false

  while true:
    lex.skipSep()
    if lex.pos >= lex.src.len:
      break
    if lex.src[lex.pos] in {'A'..'Z', 'a'..'z'}:
      cmd = lex.src[lex.pos]
      inc lex.pos
    elif cmd == '\0':
      raise newException(ValueError, "SVG path must begin with a command letter (got '" & $lex.src[lex.pos] & "').")

    case cmd
    of 'M', 'm':
      let isRel = cmd == 'm'
      var first = true
      while lex.hasNumber():
        let x = lex.readNumber()
        let y = lex.readNumber()
        let target = if isRel: pt(cur.x + x, cur.y + y) else: pt(x, y)
        if first:
          flushActive(false)
          active = @[target]
          hasActive = true
          subStart = target
          first = false
        else:
          active.add(target)
        cur = target
        prevCmd = cmd
      cmd = if isRel: 'l' else: 'L'
    of 'L', 'l':
      let isRel = cmd == 'l'
      while lex.hasNumber():
        let x = lex.readNumber()
        let y = lex.readNumber()
        let target = if isRel: pt(cur.x + x, cur.y + y) else: pt(x, y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        active.add(target)
        cur = target
        prevCmd = cmd
    of 'H', 'h':
      let isRel = cmd == 'h'
      while lex.hasNumber():
        let x = lex.readNumber()
        let target = pt(if isRel: cur.x + x else: x, cur.y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        active.add(target)
        cur = target
        prevCmd = cmd
    of 'V', 'v':
      let isRel = cmd == 'v'
      while lex.hasNumber():
        let y = lex.readNumber()
        let target = pt(cur.x, if isRel: cur.y + y else: y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        active.add(target)
        cur = target
        prevCmd = cmd
    of 'C', 'c':
      let isRel = cmd == 'c'
      while lex.hasNumber():
        let x1 = lex.readNumber(); let y1 = lex.readNumber()
        let x2 = lex.readNumber(); let y2 = lex.readNumber()
        let x = lex.readNumber(); let y = lex.readNumber()
        let c1 = if isRel: pt(cur.x + x1, cur.y + y1) else: pt(x1, y1)
        let c2 = if isRel: pt(cur.x + x2, cur.y + y2) else: pt(x2, y2)
        let p3 = if isRel: pt(cur.x + x, cur.y + y) else: pt(x, y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        flattenCubicRec(cur, c1, c2, p3, safeFlat, 0, active)
        lastCtrl = c2
        cur = p3
        prevCmd = cmd
    of 'S', 's':
      let isRel = cmd == 's'
      while lex.hasNumber():
        let x2 = lex.readNumber(); let y2 = lex.readNumber()
        let x = lex.readNumber(); let y = lex.readNumber()
        let c1 =
          if prevCmd in {'C', 'c', 'S', 's'}:
            pt(2.0 * cur.x - lastCtrl.x, 2.0 * cur.y - lastCtrl.y)
          else:
            cur
        let c2 = if isRel: pt(cur.x + x2, cur.y + y2) else: pt(x2, y2)
        let p3 = if isRel: pt(cur.x + x, cur.y + y) else: pt(x, y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        flattenCubicRec(cur, c1, c2, p3, safeFlat, 0, active)
        lastCtrl = c2
        cur = p3
        prevCmd = cmd
    of 'Q', 'q':
      let isRel = cmd == 'q'
      while lex.hasNumber():
        let x1 = lex.readNumber(); let y1 = lex.readNumber()
        let x = lex.readNumber(); let y = lex.readNumber()
        let c1 = if isRel: pt(cur.x + x1, cur.y + y1) else: pt(x1, y1)
        let p2 = if isRel: pt(cur.x + x, cur.y + y) else: pt(x, y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        flattenQuadRec(cur, c1, p2, safeFlat, 0, active)
        lastCtrl = c1
        cur = p2
        prevCmd = cmd
    of 'T', 't':
      let isRel = cmd == 't'
      while lex.hasNumber():
        let x = lex.readNumber(); let y = lex.readNumber()
        let c1 =
          if prevCmd in {'Q', 'q', 'T', 't'}:
            pt(2.0 * cur.x - lastCtrl.x, 2.0 * cur.y - lastCtrl.y)
          else:
            cur
        let p2 = if isRel: pt(cur.x + x, cur.y + y) else: pt(x, y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        flattenQuadRec(cur, c1, p2, safeFlat, 0, active)
        lastCtrl = c1
        cur = p2
        prevCmd = cmd
    of 'A', 'a':
      let isRel = cmd == 'a'
      while lex.hasNumber():
        let rx = lex.readNumber(); let ry = lex.readNumber()
        let rot = lex.readNumber()
        let largeArc = lex.readFlag()
        let sweep = lex.readFlag()
        let x = lex.readNumber(); let y = lex.readNumber()
        let target = if isRel: pt(cur.x + x, cur.y + y) else: pt(x, y)
        if not hasActive:
          active = @[cur]
          hasActive = true
        flattenSvgArc(cur, target, rx, ry, rot, largeArc, sweep, safeFlat, active)
        cur = target
        prevCmd = cmd
    of 'Z', 'z':
      if hasActive and active.len > 0:
        if dist(active[^1], subStart) > 0.01:
          active.add(subStart)
        flushActive(true)
      cur = subStart
      prevCmd = cmd
    else:
      raise newException(ValueError, "Unsupported SVG path command: '" & $cmd & "'")

  flushActive(false)

# ---------------------------------------------------------------------------
# Centripetal Catmull-Rom spline, transforms, resampling, velocity profiling
# ---------------------------------------------------------------------------

proc evalCatmullRom*(points: openArray[PointF], closed: bool = false,
                     alpha: float64 = 0.5, flatness: float64 = 0.5): Polyline =
  ## Interpolate points with a centripetal Catmull-Rom spline (alpha=0.5 prevents cusps/overshoot).
  let n = points.len
  if n < 2:
    return Polyline(points: @points, closed: closed)
  if n == 2 and not closed:
    return Polyline(points: @points, closed: false)

  template getPt(idx: int): PointF =
    block:
      let gi = idx
      if closed:
        points[((gi mod n) + n) mod n]
      else:
        if gi < 0:
          pt(2.0 * points[0].x - points[1].x, 2.0 * points[0].y - points[1].y)
        elif gi >= n:
          pt(2.0 * points[n - 1].x - points[n - 2].x, 2.0 * points[n - 1].y - points[n - 2].y)
        else:
          points[gi]

  proc knotDelta(a, b: PointF): float64 =
    max(1e-4, pow(max(1e-8, (b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)), 0.5 * alpha))

  let segCount = if closed: n else: n - 1
  var outPts: seq[PointF] = @[points[0]]
  for i in 0 ..< segCount:
    let p0 = getPt(i - 1)
    let p1 = getPt(i)
    let p2 = getPt(i + 1)
    let p3 = getPt(i + 2)
    let segLen = dist(p1, p2)
    if segLen <= 1e-6:
      continue
    let t0 = 0.0
    let t1 = t0 + knotDelta(p0, p1)
    let t2 = t1 + knotDelta(p1, p2)
    let t3 = t2 + knotDelta(p2, p3)
    let steps = max(4, min(128, int(ceil(segLen / max(1.0, flatness * 4.0)))))
    for s in 1 .. steps:
      let t = t1 + (t2 - t1) * (float64(s) / float64(steps))
      let a1 = pt((t1 - t) / (t1 - t0) * p0.x + (t - t0) / (t1 - t0) * p1.x,
                  (t1 - t) / (t1 - t0) * p0.y + (t - t0) / (t1 - t0) * p1.y)
      let a2 = pt((t2 - t) / (t2 - t1) * p1.x + (t - t1) / (t2 - t1) * p2.x,
                  (t2 - t) / (t2 - t1) * p1.y + (t - t1) / (t2 - t1) * p2.y)
      let a3 = pt((t3 - t) / (t3 - t2) * p2.x + (t - t2) / (t3 - t2) * p3.x,
                  (t3 - t) / (t3 - t2) * p2.y + (t - t2) / (t3 - t2) * p3.y)
      let b1 = pt((t2 - t) / (t2 - t0) * a1.x + (t - t0) / (t2 - t0) * a2.x,
                  (t2 - t) / (t2 - t0) * a1.y + (t - t0) / (t2 - t0) * a2.y)
      let b2 = pt((t3 - t) / (t3 - t1) * a2.x + (t - t1) / (t3 - t1) * a3.x,
                  (t3 - t) / (t3 - t1) * a2.y + (t - t1) / (t3 - t1) * a3.y)
      let c = pt((t2 - t) / (t2 - t1) * b1.x + (t - t1) / (t2 - t1) * b2.x,
                 (t2 - t) / (t2 - t1) * b1.y + (t - t1) / (t2 - t1) * b2.y)
      outPts.add(c)
  Polyline(points: outPts, closed: closed)

proc mapPoint*(p: PointF, viewbox, targetRect: Option[RectF], preserveAspect: bool = true): PointF =
  if viewbox.isSome and targetRect.isSome:
    let vb = viewbox.get()
    let tr = targetRect.get()
    let vw = max(1e-9, vb.width)
    let vh = max(1e-9, vb.height)
    if preserveAspect:
      let scale = min(tr.width / vw, tr.height / vh)
      let offX = tr.left + (tr.width - vw * scale) * 0.5
      let offY = tr.top + (tr.height - vh * scale) * 0.5
      return pt(offX + (p.x - vb.left) * scale, offY + (p.y - vb.top) * scale)
    else:
      return pt(tr.left + ((p.x - vb.left) / vw) * tr.width,
                tr.top + ((p.y - vb.top) / vh) * tr.height)
  elif targetRect.isSome:
    let tr = targetRect.get()
    return pt(tr.left + p.x, tr.top + p.y)
  p

proc mapPolyline*(pl: Polyline, viewbox, targetRect: Option[RectF], preserveAspect: bool = true): Polyline =
  if viewbox.isNone and targetRect.isNone:
    return pl
  var mapped = newSeqOfCap[PointF](pl.points.len)
  for p in pl.points:
    mapped.add(mapPoint(p, viewbox, targetRect, preserveAspect))
  Polyline(points: mapped, closed: pl.closed)

proc turningAngleRad*(a, b, c: PointF): float64 =
  let ux = b.x - a.x
  let uy = b.y - a.y
  let vx = c.x - b.x
  let vy = c.y - b.y
  let nu = hypot(ux, uy)
  let nv = hypot(vx, vy)
  if nu <= 1e-9 or nv <= 1e-9:
    return 0.0
  arccos(clamp((ux * vx + uy * vy) / (nu * nv), -1.0, 1.0))

proc resamplePolyline*(pl: Polyline, stepPx: float64 = 2.0, cornerAngleDeg: float64 = 35.0): seq[PointF] =
  ## Resample polyline to uniform spacing while keeping sharp corners exact.
  if pl.points.len == 0:
    return @[]
  if pl.points.len == 1 or stepPx <= 0.0:
    return pl.points

  let cornerRad = degToRad(cornerAngleDeg)
  result.add(pl.points[0])
  var accum = 0.0
  for i in 1 ..< pl.points.len:
    var a = pl.points[i - 1]
    let b = pl.points[i]
    let segLen = dist(a, b)
    if segLen <= 1e-9:
      continue
    let ux = (b.x - a.x) / segLen
    let uy = (b.y - a.y) / segLen
    var remaining = segLen
    var cursor = a
    while accum + remaining >= stepPx:
      let take = stepPx - accum
      cursor = pt(cursor.x + ux * take, cursor.y + uy * take)
      result.add(cursor)
      remaining -= take
      accum = 0.0
    accum += remaining
    if i + 1 < pl.points.len:
      let ang = turningAngleRad(pl.points[i - 1], b, pl.points[i + 1])
      if ang >= cornerRad and dist(result[^1], b) > 0.25:
        result.add(b)
        accum = 0.0

  let lastPt = pl.points[^1]
  if dist(result[^1], lastPt) > 0.05:
    result.add(lastPt)

proc computeScheduleMs*(pts: openArray[PointF], speedPxPerSec: float64): seq[float64] =
  ## Return cumulative target times (ms) with curvature-aware slowdown into and out of bends/corners.
  if pts.len == 0:
    return @[]
  result = newSeq[float64](pts.len)
  result[0] = 0.0
  let baseSpeed = max(50.0, speedPxPerSec)
  var tMs = 0.0
  for i in 1 ..< pts.len:
    let d = dist(pts[i - 1], pts[i])
    var ang = 0.0
    if i + 1 < pts.len:
      ang = max(ang, turningAngleRad(pts[i - 1], pts[i], pts[i + 1]))
    if i >= 2:
      ang = max(ang, turningAngleRad(pts[i - 2], pts[i - 1], pts[i]))
    let factor =
      if ang >= PI * 0.25: 0.35
      else: 1.0 / (1.0 + 2.5 * (ang / PI))
    let localSpeed = max(40.0, baseSpeed * factor)
    tMs += (d / localSpeed) * 1000.0
    result[i] = tMs

proc toPixelPoints*(pts: openArray[PointF]): seq[tuple[x: int32, y: int32]] =
  ## Round float points to integer physical pixels and drop consecutive duplicates.
  result = newSeqOfCap[tuple[x: int32, y: int32]](pts.len)
  for p in pts:
    let ip = (x: int32(round(p.x)), y: int32(round(p.y)))
    if result.len == 0 or result[^1] != ip:
      result.add(ip)

# ---------------------------------------------------------------------------
# JSON stroke decoding
# ---------------------------------------------------------------------------

proc parseJsonPoint(n: JsonNode): PointF =
  if n.kind == JArray and n.len >= 2:
    return pt(n[0].getFloat(), n[1].getFloat())
  elif n.kind == JObject and n.hasKey("x") and n.hasKey("y"):
    return pt(n["x"].getFloat(), n["y"].getFloat())
  raise newException(ValueError, "Invalid point JSON (expected [x, y] or {\"x\": ..., \"y\": ...}).")

proc parseJsonPointList(n: JsonNode): seq[PointF] =
  if n.kind != JArray:
    raise newException(ValueError, "Expected array of points.")
  result = newSeqOfCap[PointF](n.len)
  for item in n:
    result.add(parseJsonPoint(item))

proc jFloat(n: JsonNode, key: string, defaultVal: float64 = 0.0): float64 =
  if n.hasKey(key) and n[key].kind in {JFloat, JInt}: n[key].getFloat() else: defaultVal

proc jBool(n: JsonNode, key: string, defaultVal: bool = false): bool =
  if n.hasKey(key) and n[key].kind == JBool: n[key].getBool() else: defaultVal

proc parseRectFJson*(n: JsonNode): RectF =
  if n.kind == JArray and n.len >= 4:
    return RectF(left: n[0].getFloat(), top: n[1].getFloat(), width: n[2].getFloat(), height: n[3].getFloat())
  elif n.kind == JObject:
    let l = jFloat(n, "left", jFloat(n, "x", 0.0))
    let t = jFloat(n, "top", jFloat(n, "y", 0.0))
    let w = if n.hasKey("width"): n["width"].getFloat() elif n.hasKey("right"): n["right"].getFloat() - l else: 0.0
    let h = if n.hasKey("height"): n["height"].getFloat() elif n.hasKey("bottom"): n["bottom"].getFloat() - t else: 0.0
    if w <= 0.0 or h <= 0.0:
      raise newException(ValueError, "Rectangle width and height must be positive.")
    return RectF(left: l, top: t, width: w, height: h)
  raise newException(ValueError, "Invalid rectangle JSON.")

proc parseStrokeJson*(node: JsonNode, flatness: float64 = 0.5): seq[Polyline] =
  let safeFlat = max(0.05, flatness)
  if node.kind == JString:
    return parseSvgPath(node.getStr(), safeFlat)
  if node.kind != JObject:
    raise newException(ValueError, "Each stroke must be an SVG path string or JSON object.")

  if node.hasKey("d") and node["d"].kind == JString:
    return parseSvgPath(node["d"].getStr(), safeFlat)

  let kind = if node.hasKey("type") and node["type"].kind == JString: node["type"].getStr().toLowerAscii() else: "polyline"
  case kind
  of "polyline", "line":
    var pts = parseJsonPointList(node["points"])
    let closed = jBool(node, "closed", false)
    if closed and pts.len >= 2 and dist(pts[^1], pts[0]) > 0.01:
      pts.add(pts[0])
    result.add(Polyline(points: pts, closed: closed))
  of "cubic_bezier", "cubic":
    var pts: seq[PointF] = @[]
    if node.hasKey("points"):
      let cp = parseJsonPointList(node["points"])
      if cp.len < 4 or ((cp.len - 1) mod 3) != 0:
        raise newException(ValueError, "cubic_bezier 'points' length must be 4, 7, 10, ...")
      pts.add(cp[0])
      var i = 0
      while i + 3 < cp.len:
        flattenCubicRec(cp[i], cp[i + 1], cp[i + 2], cp[i + 3], safeFlat, 0, pts)
        i += 3
    else:
      let p0 = parseJsonPoint(node["p0"])
      let p1 = parseJsonPoint(node["p1"])
      let p2 = parseJsonPoint(node["p2"])
      let p3 = parseJsonPoint(node["p3"])
      pts.add(p0)
      flattenCubicRec(p0, p1, p2, p3, safeFlat, 0, pts)
    result.add(Polyline(points: pts, closed: false))
  of "quad_bezier", "quad":
    let p0 = parseJsonPoint(node["p0"])
    let p1 = parseJsonPoint(node["p1"])
    let p2 = parseJsonPoint(node["p2"])
    var pts: seq[PointF] = @[p0]
    flattenQuadRec(p0, p1, p2, safeFlat, 0, pts)
    result.add(Polyline(points: pts, closed: false))
  of "catmull_rom", "spline":
    let cp = parseJsonPointList(node["points"])
    let closed = jBool(node, "closed", false)
    let alpha = clamp(jFloat(node, "alpha", 0.5), 0.0, 1.0)
    result.add(evalCatmullRom(cp, closed = closed, alpha = alpha, flatness = safeFlat))
  of "circle":
    let cx = jFloat(node, "cx")
    let cy = jFloat(node, "cy")
    let r = jFloat(node, "r")
    if r <= 0.0:
      raise newException(ValueError, "circle radius 'r' must be > 0.")
    var pts: seq[PointF] = @[]
    sampleEllipseArc(cx, cy, r, r, 0.0, 2.0 * PI, 0.0, safeFlat, includeStart = true, pts)
    result.add(Polyline(points: pts, closed: true))
  of "ellipse":
    let cx = jFloat(node, "cx")
    let cy = jFloat(node, "cy")
    let rx = jFloat(node, "rx")
    let ry = jFloat(node, "ry")
    let rot = degToRad(jFloat(node, "rotation_deg", 0.0))
    if rx <= 0.0 or ry <= 0.0:
      raise newException(ValueError, "ellipse radii 'rx' and 'ry' must be > 0.")
    var pts: seq[PointF] = @[]
    sampleEllipseArc(cx, cy, rx, ry, 0.0, 2.0 * PI, rot, safeFlat, includeStart = true, pts)
    result.add(Polyline(points: pts, closed: true))
  of "arc":
    let cx = jFloat(node, "cx")
    let cy = jFloat(node, "cy")
    let rx = jFloat(node, "rx", jFloat(node, "r"))
    let ry = jFloat(node, "ry", jFloat(node, "r"))
    let startDeg = jFloat(node, "start_deg", 0.0)
    let endDeg = jFloat(node, "end_deg", 180.0)
    let rot = degToRad(jFloat(node, "rotation_deg", 0.0))
    var pts: seq[PointF] = @[]
    sampleEllipseArc(cx, cy, rx, ry, degToRad(startDeg), degToRad(endDeg - startDeg), rot, safeFlat, includeStart = true, pts)
    result.add(Polyline(points: pts, closed: false))
  of "rect":
    let x = jFloat(node, "x")
    let y = jFloat(node, "y")
    let w = jFloat(node, "width")
    let h = jFloat(node, "height")
    let rx = min(min(abs(w), abs(h)) * 0.5, max(0.0, jFloat(node, "rx", 0.0)))
    var pts: seq[PointF] = @[]
    if rx <= 0.25:
      pts = @[pt(x, y), pt(x + w, y), pt(x + w, y + h), pt(x, y + h), pt(x, y)]
    else:
      sampleEllipseArc(x + w - rx, y + rx, rx, rx, -PI * 0.5, PI * 0.5, 0.0, safeFlat, true, pts)
      sampleEllipseArc(x + w - rx, y + h - rx, rx, rx, 0.0, PI * 0.5, 0.0, safeFlat, false, pts)
      sampleEllipseArc(x + rx, y + h - rx, rx, rx, PI * 0.5, PI * 0.5, 0.0, safeFlat, false, pts)
      sampleEllipseArc(x + rx, y + rx, rx, rx, PI, PI * 0.5, 0.0, safeFlat, false, pts)
      pts.add(pts[0])
    result.add(Polyline(points: pts, closed: true))
  else:
    raise newException(ValueError, "Unknown stroke type: " & kind)

proc effectiveFlatness(opts: PathOptions): float64 =
  result = max(0.05, opts.flatness)
  if opts.viewbox.isSome and opts.targetRect.isSome:
    let vb = opts.viewbox.get()
    let tr = opts.targetRect.get()
    let sx = tr.width / max(1e-9, vb.width)
    let sy = tr.height / max(1e-9, vb.height)
    let scale = if opts.preserveAspect: min(sx, sy) else: max(sx, sy)
    if scale > 1.0:
      result = max(0.02, result / scale)

proc compileStrokesJson*(strokesNode: JsonNode, opts: PathOptions): seq[Polyline] =
  if strokesNode.kind != JArray:
    raise newException(ValueError, "'strokes' must be an array.")
  let flatInSource = effectiveFlatness(opts)
  for item in strokesNode:
    let rawPls = parseStrokeJson(item, flatInSource)
    for raw in rawPls:
      let mapped = mapPolyline(raw, opts.viewbox, opts.targetRect, opts.preserveAspect)
      let resampled = resamplePolyline(mapped, opts.stepPx, opts.cornerAngleDeg)
      if resampled.len > 0:
        result.add(Polyline(points: resampled, closed: mapped.closed))
