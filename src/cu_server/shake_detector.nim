## Pure-Nim, zero-allocation violent horizontal mouse-shake takeover detector.
## Supports both absolute screen coordinates (`feedSample`) and relative Raw Input
## hardware deltas (`feedDelta`, immune to monitor-edge clamping!).
## Violently shaking the physical mouse left-to-right at least twice (2 full cycles =
## 4 alternating horizontal swings) trips human takeover in < 1 ms without false
## triggers on normal navigation, dragging, circles, or vertical scrolling.

import std/[json, math]

type
  ShakeConfig* = object
    enabled*: bool
    minCycles*: int             ## Full left-right cycles required (default: 2 => >= 4 alternating swings)
    minSwingPx*: int            ## Minimum horizontal distance (px/counts) per swing (default: 90)
    maxWindowMs*: int           ## Rolling time window (ms) for all swings (default: 850)
    minVelocityPxPerSec*: float64 ## Minimum horizontal speed (px/s) per swing (default: 700.0)
    horizontalRatio*: float64   ## Required |dx| / max(1, |dy|) dominance per swing (default: 1.35)
    reversalDeadzonePx*: int    ## Ignore micro-jitter reversals smaller than this (default: 14)
    maxSampleGapMs*: int        ## Pause longer than this resets the active swing (default: 260)
    cooldownMs*: int            ## Cooldown after triggering to prevent double-fires (default: 1200)

  ShakeEvent* = object
    triggered*: bool
    cycles*: int
    reversals*: int
    peakVelocityPxPerSec*: float64
    totalHorizontalPx*: int
    windowMs*: int
    timestampMs*: int64

  SwingRecord = object
    dir: int8           ## -1 = left, +1 = right
    startMs: int64
    endMs: int64
    distPx: int32
    absDyPx: int32
    velocity: float64

  ShakeDetector* = object
    cfg*: ShakeConfig
    hasLast: bool
    lastX: int32
    lastY: int32
    lastMs: int64
    virtX: int32
    virtY: int32
    curDir: int8        ## 0 = none, -1 = left, +1 = right
    swingStartX: int32
    swingStartY: int32
    swingStartMs: int64
    extremeX: int32
    extremeY: int32
    extremeMs: int64
    swings: array[16, SwingRecord]
    swingCount: int
    lastTriggerMs: int64
    hasTriggered: bool

proc defaultShakeConfig*(): ShakeConfig {.gcsafe, raises: [].} =
  ShakeConfig(
    enabled: true,
    minCycles: 2,
    minSwingPx: 90,
    maxWindowMs: 850,
    minVelocityPxPerSec: 700.0,
    horizontalRatio: 1.35,
    reversalDeadzonePx: 14,
    maxSampleGapMs: 260,
    cooldownMs: 1200
  )

proc sanitizeShakeConfig*(cfg: ShakeConfig): ShakeConfig {.gcsafe, raises: [].} =
  result = cfg
  result.minCycles = clamp(cfg.minCycles, 1, 6)
  result.minSwingPx = clamp(cfg.minSwingPx, 25, 800)
  result.maxWindowMs = clamp(cfg.maxWindowMs, 250, 3000)
  result.minVelocityPxPerSec = clamp(cfg.minVelocityPxPerSec, 150.0, 10000.0)
  result.horizontalRatio = clamp(cfg.horizontalRatio, 1.0, 5.0)
  result.reversalDeadzonePx = clamp(cfg.reversalDeadzonePx, 4, 80)
  result.maxSampleGapMs = clamp(cfg.maxSampleGapMs, 80, 1000)
  result.cooldownMs = clamp(cfg.cooldownMs, 200, 10000)

proc toJson*(cfg: ShakeConfig): JsonNode {.gcsafe.} =
  %*{
    "enabled": cfg.enabled,
    "min_cycles": cfg.minCycles,
    "min_swing_px": cfg.minSwingPx,
    "max_window_ms": cfg.maxWindowMs,
    "min_velocity_px_per_sec": cfg.minVelocityPxPerSec,
    "horizontal_ratio": cfg.horizontalRatio,
    "cooldown_ms": cfg.cooldownMs
  }

proc toJson*(ev: ShakeEvent): JsonNode {.gcsafe.} =
  %*{
    "triggered": ev.triggered,
    "cycles": ev.cycles,
    "reversals": ev.reversals,
    "peak_velocity_px_per_sec": round(ev.peakVelocityPxPerSec),
    "total_horizontal_px": ev.totalHorizontalPx,
    "window_ms": ev.windowMs,
    "timestamp_ms": ev.timestampMs
  }

proc parseShakeConfigJson*(node: JsonNode, base: ShakeConfig = defaultShakeConfig()): ShakeConfig {.gcsafe.} =
  result = base
  if node == nil or node.kind != JObject:
    return sanitizeShakeConfig(result)
  if node.hasKey("enabled") and node["enabled"].kind == JBool:
    result.enabled = node["enabled"].getBool()
  if node.hasKey("min_cycles") and node["min_cycles"].kind == JInt:
    result.minCycles = node["min_cycles"].getInt()
  if node.hasKey("min_swing_px") and node["min_swing_px"].kind == JInt:
    result.minSwingPx = node["min_swing_px"].getInt()
  if node.hasKey("max_window_ms") and node["max_window_ms"].kind == JInt:
    result.maxWindowMs = node["max_window_ms"].getInt()
  if node.hasKey("min_velocity_px_per_sec") and node["min_velocity_px_per_sec"].kind in {JFloat, JInt}:
    result.minVelocityPxPerSec = node["min_velocity_px_per_sec"].getFloat()
  if node.hasKey("horizontal_ratio") and node["horizontal_ratio"].kind in {JFloat, JInt}:
    result.horizontalRatio = node["horizontal_ratio"].getFloat()
  if node.hasKey("cooldown_ms") and node["cooldown_ms"].kind == JInt:
    result.cooldownMs = node["cooldown_ms"].getInt()
  result = sanitizeShakeConfig(result)

proc initShakeDetector*(cfg: ShakeConfig = defaultShakeConfig()): ShakeDetector {.gcsafe, raises: [].} =
  ShakeDetector(cfg: sanitizeShakeConfig(cfg))

proc reset*(d: var ShakeDetector) {.gcsafe, raises: [].} =
  d.hasLast = false
  d.curDir = 0
  d.swingCount = 0
  d.virtX = 0
  d.virtY = 0

proc setConfig*(d: var ShakeDetector, cfg: ShakeConfig) {.gcsafe, raises: [].} =
  d.cfg = sanitizeShakeConfig(cfg)
  d.reset()

proc pruneOldSwings(d: var ShakeDetector, nowMs: int64) {.inline, gcsafe, raises: [].} =
  let cutoff = nowMs - int64(d.cfg.maxWindowMs)
  var keepFrom = 0
  while keepFrom < d.swingCount and d.swings[keepFrom].startMs < cutoff:
    inc keepFrom
  if keepFrom > 0:
    let remain = d.swingCount - keepFrom
    for i in 0 ..< remain:
      d.swings[i] = d.swings[keepFrom + i]
    d.swingCount = remain

proc pushSwing(d: var ShakeDetector, rec: SwingRecord) {.inline, gcsafe, raises: [].} =
  if d.swingCount > 0 and d.swings[d.swingCount - 1].dir == rec.dir:
    d.swings[d.swingCount - 1] = rec
    return
  if d.swingCount >= d.swings.len:
    for i in 1 ..< d.swings.len:
      d.swings[i - 1] = d.swings[i]
    d.swings[d.swings.len - 1] = rec
  else:
    d.swings[d.swingCount] = rec
    inc d.swingCount

proc tryQualifySwing(d: ShakeDetector, dir: int8, sx, sy: int32, sMs: int64,
                     ex, ey: int32, eMs: int64): tuple[ok: bool, rec: SwingRecord] {.inline, gcsafe, raises: [].} =
  let absDx = abs(int64(ex) - int64(sx))
  let absDy = abs(int64(ey) - int64(sy))
  if absDx < int64(d.cfg.minSwingPx):
    return (false, SwingRecord())
  let effDy = max(1'i64, absDy)
  if float64(absDx) < float64(effDy) * d.cfg.horizontalRatio:
    return (false, SwingRecord())
  let dtMs = max(1'i64, eMs - sMs)
  let vel = (float64(absDx) * 1000.0) / float64(dtMs)
  if vel < d.cfg.minVelocityPxPerSec:
    return (false, SwingRecord())
  (true, SwingRecord(
    dir: dir,
    startMs: sMs,
    endMs: eMs,
    distPx: int32(min(absDx, int64(high(int32)))),
    absDyPx: int32(min(absDy, int64(high(int32)))),
    velocity: vel
  ))

proc checkTrigger(d: var ShakeDetector, nowMs: int64, includePending: bool,
                  pendingRec: SwingRecord): ShakeEvent {.gcsafe, raises: [].} =
  let neededSwings = d.cfg.minCycles * 2
  let totalCount = d.swingCount + (if includePending: 1 else: 0)
  if totalCount < neededSwings:
    return ShakeEvent()

  var peakVel = 0.0
  var totalDx = 0
  var firstStartMs: int64 = 0
  var lastEndMs: int64 = 0
  var prevDir: int8 = 0
  let startIdx = totalCount - neededSwings

  for k in 0 ..< neededSwings:
    let idx = startIdx + k
    let rec =
      if idx < d.swingCount: d.swings[idx]
      else: pendingRec
    if k == 0:
      firstStartMs = rec.startMs
    elif rec.dir == prevDir or rec.dir == 0:
      return ShakeEvent()
    prevDir = rec.dir
    lastEndMs = rec.endMs
    totalDx += int(rec.distPx)
    if rec.velocity > peakVel:
      peakVel = rec.velocity

  let spanMs = int(max(0'i64, lastEndMs - firstStartMs))
  if spanMs > d.cfg.maxWindowMs:
    return ShakeEvent()

  if d.hasTriggered and (nowMs - d.lastTriggerMs) < int64(d.cfg.cooldownMs):
    return ShakeEvent()

  d.hasTriggered = true
  d.lastTriggerMs = nowMs
  d.swingCount = 0
  d.curDir = 0

  ShakeEvent(
    triggered: true,
    cycles: neededSwings div 2,
    reversals: neededSwings - 1,
    peakVelocityPxPerSec: peakVel,
    totalHorizontalPx: totalDx,
    windowMs: spanMs,
    timestampMs: nowMs
  )

proc feedSample*(d: var ShakeDetector, x, y: int32, timestampMs: int64): ShakeEvent {.gcsafe, raises: [].} =
  ## Feed one physical mouse position sample (x, y, timestampMs). Zero heap allocations.
  if not d.cfg.enabled:
    return ShakeEvent()

  if not d.hasLast:
    d.hasLast = true
    d.lastX = x
    d.lastY = y
    d.lastMs = timestampMs
    d.curDir = 0
    return ShakeEvent()

  let dt = timestampMs - d.lastMs
  if dt < 0:
    return ShakeEvent()

  if dt > int64(d.cfg.maxSampleGapMs):
    d.curDir = 0
    d.swingStartX = x
    d.swingStartY = y
    d.swingStartMs = timestampMs
    d.extremeX = x
    d.extremeY = y
    d.extremeMs = timestampMs
    d.lastX = x
    d.lastY = y
    d.lastMs = timestampMs
    d.pruneOldSwings(timestampMs)
    return ShakeEvent()

  let dx = x - d.lastX
  d.lastX = x
  d.lastY = y
  d.lastMs = timestampMs
  d.pruneOldSwings(timestampMs)

  if dx == 0:
    return ShakeEvent()

  let stepDir: int8 = if dx > 0: 1'i8 else: -1'i8

  if d.curDir == 0:
    d.curDir = stepDir
    d.swingStartX = x - dx
    d.swingStartY = y
    d.swingStartMs = timestampMs - dt
    d.extremeX = x
    d.extremeY = y
    d.extremeMs = timestampMs
  elif stepDir == d.curDir:
    if (d.curDir > 0 and x >= d.extremeX) or (d.curDir < 0 and x <= d.extremeX):
      d.extremeX = x
      d.extremeY = y
      d.extremeMs = timestampMs
  else:
    let backtrack = abs(int64(x) - int64(d.extremeX))
    if backtrack >= int64(d.cfg.reversalDeadzonePx):
      let (ok, rec) = d.tryQualifySwing(d.curDir, d.swingStartX, d.swingStartY, d.swingStartMs,
                                        d.extremeX, d.extremeY, d.extremeMs)
      if ok:
        d.pushSwing(rec)
        let ev = d.checkTrigger(timestampMs, includePending = false, pendingRec = SwingRecord())
        if ev.triggered:
          return ev
      d.curDir = stepDir
      d.swingStartX = d.extremeX
      d.swingStartY = d.extremeY
      d.swingStartMs = d.extremeMs
      d.extremeX = x
      d.extremeY = y
      d.extremeMs = timestampMs

  if d.curDir != 0:
    let (okPend, pendRec) = d.tryQualifySwing(d.curDir, d.swingStartX, d.swingStartY, d.swingStartMs,
                                              d.extremeX, d.extremeY, d.extremeMs)
    if okPend and (d.swingCount == 0 or d.swings[d.swingCount - 1].dir != pendRec.dir):
      let ev = d.checkTrigger(timestampMs, includePending = true, pendingRec = pendRec)
      if ev.triggered:
        return ev

  ShakeEvent()

proc feedDelta*(d: var ShakeDetector, dx, dy: int32, timestampMs: int64): ShakeEvent {.gcsafe, raises: [].} =
  ## Feed one relative hardware mouse delta (from Win32 Raw Input WM_INPUT).
  ## Works even when the cursor is pinned against a monitor edge!
  if not d.cfg.enabled or (dx == 0 and dy == 0):
    return ShakeEvent()
  if not d.hasLast:
    discard d.feedSample(0, 0, timestampMs)
  d.virtX += dx
  d.virtY += dy
  d.feedSample(d.virtX, d.virtY, timestampMs)
