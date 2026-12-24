## Pure-Nim high-speed BGRA vision primitives:
## - Strided frame diff with dirty bounding box (for wait_for_screen_change)
## - Clustered RGB / #RRGGBB color locator (find_color)
## - Coarse-to-fine grayscale Normalized Cross-Correlation (NCC) template matcher

import std/[algorithm, math, strutils]

type
  FrameDiffStats* = object
    changedPixels*: int
    sampledPixels*: int
    changedRatio*: float64
    maxChannelDiff*: int
    hasChange*: bool
    diffLeft*: int
    diffTop*: int
    diffRight*: int
    diffBottom*: int

  ColorMatch* = object
    x*: int
    y*: int
    pixelCount*: int
    left*: int
    top*: int
    right*: int
    bottom*: int
    avgR*: uint8
    avgG*: uint8
    avgB*: uint8

  TemplateMatch* = object
    x*: int
    y*: int
    centerX*: int
    centerY*: int
    score*: float64

proc parseHexColor*(s: string): tuple[r, g, b: uint8] {.gcsafe.} =
  var clean = s.strip()
  if clean.startsWith("#"):
    clean = clean[1 .. ^1]
  if clean.len != 6:
    raise newException(ValueError, "Expected #RRGGBB hex color, got: " & s)
  (uint8(parseHexInt(clean[0 .. 1])),
   uint8(parseHexInt(clean[2 .. 3])),
   uint8(parseHexInt(clean[4 .. 5])))

proc computeFrameDiff*(a, b: openArray[uint8], w, h: int,
                       channelThreshold: int = 12,
                       stride: int = 2): FrameDiffStats {.gcsafe.} =
  if w <= 0 or h <= 0 or a.len < w * h * 4 or b.len < w * h * 4:
    return FrameDiffStats()
  let step = max(1, stride)
  var minX = w
  var minY = h
  var maxX = -1
  var maxY = -1
  var changed = 0
  var sampled = 0
  var maxD = 0

  var y = 0
  while y < h:
    let rowOff = y * w * 4
    var x = 0
    while x < w:
      let off = rowOff + x * 4
      let db = abs(int(a[off]) - int(b[off]))
      let dg = abs(int(a[off + 1]) - int(b[off + 1]))
      let dr = abs(int(a[off + 2]) - int(b[off + 2]))
      let d = max(dr, max(dg, db))
      if d > maxD: maxD = d
      inc sampled
      if d >= channelThreshold:
        inc changed
        if x < minX: minX = x
        if x > maxX: maxX = x
        if y < minY: minY = y
        if y > maxY: maxY = y
      x += step
    y += step

  let ratio = if sampled > 0: float64(changed) / float64(sampled) else: 0.0
  FrameDiffStats(
    changedPixels: changed,
    sampledPixels: sampled,
    changedRatio: ratio,
    maxChannelDiff: maxD,
    hasChange: changed > 0,
    diffLeft: if changed > 0: minX else: 0,
    diffTop: if changed > 0: minY else: 0,
    diffRight: if changed > 0: min(w, maxX + step) else: 0,
    diffBottom: if changed > 0: min(h, maxY + step) else: 0
  )

proc findColorMatches*(bgra: openArray[uint8], w, h: int,
                       targetR, targetG, targetB: uint8,
                       tolerance: int = 10,
                       maxMatches: int = 32,
                       minClusterDist: int = 12,
                       stride: int = 1): seq[ColorMatch] {.gcsafe.} =
  if w <= 0 or h <= 0 or bgra.len < w * h * 4:
    return @[]
  let tol = max(0, tolerance)
  let step = max(1, stride)
  let mergeDistSq = minClusterDist * minClusterDist

  type AccCluster = object
    sumX, sumY: int64
    sumR, sumG, sumB: int64
    cnt: int
    left, top, right, bottom: int

  var clusters: seq[AccCluster] = @[]

  var y = 0
  while y < h:
    let rowOff = y * w * 4
    var x = 0
    while x < w:
      let off = rowOff + x * 4
      let b = int(bgra[off])
      let g = int(bgra[off + 1])
      let r = int(bgra[off + 2])
      if abs(r - int(targetR)) <= tol and abs(g - int(targetG)) <= tol and abs(b - int(targetB)) <= tol:
        var merged = false
        for i in 0 ..< clusters.len:
          let cx = int(clusters[i].sumX div int64(clusters[i].cnt))
          let cy = int(clusters[i].sumY div int64(clusters[i].cnt))
          let nearBox = x >= clusters[i].left - minClusterDist and x <= clusters[i].right + minClusterDist and
                        y >= clusters[i].top - minClusterDist and y <= clusters[i].bottom + minClusterDist
          if nearBox or ((x - cx) * (x - cx) + (y - cy) * (y - cy) <= mergeDistSq):
            clusters[i].sumX += x
            clusters[i].sumY += y
            clusters[i].sumR += r
            clusters[i].sumG += g
            clusters[i].sumB += b
            inc clusters[i].cnt
            if x < clusters[i].left: clusters[i].left = x
            if x > clusters[i].right: clusters[i].right = x
            if y < clusters[i].top: clusters[i].top = y
            if y > clusters[i].bottom: clusters[i].bottom = y
            merged = true
            break
        if not merged and clusters.len < max(maxMatches * 4, 256):
          clusters.add(AccCluster(
            sumX: x, sumY: y, sumR: r, sumG: g, sumB: b, cnt: 1,
            left: x, top: y, right: x, bottom: y
          ))
      x += step
    y += step

  clusters.sort(proc(a, b: AccCluster): int = cmp(b.cnt, a.cnt))
  let limit = if maxMatches > 0: min(maxMatches, clusters.len) else: clusters.len
  result = newSeqOfCap[ColorMatch](limit)
  for i in 0 ..< limit:
    let c = clusters[i]
    result.add(ColorMatch(
      x: int(c.sumX div int64(c.cnt)),
      y: int(c.sumY div int64(c.cnt)),
      pixelCount: c.cnt,
      left: c.left,
      top: c.top,
      right: c.right,
      bottom: c.bottom,
      avgR: uint8(c.sumR div int64(c.cnt)),
      avgG: uint8(c.sumG div int64(c.cnt)),
      avgB: uint8(c.sumB div int64(c.cnt))
    ))
