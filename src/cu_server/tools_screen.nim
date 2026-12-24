## Screen capture (delta/auto/full + zero double-grab settle), loupe_at, get_screen_state,
## wait_for_screen_change, find_color, hair-accurate mouse/keyboard/vector/PT_PEN input,
## and supercharged run_actions batch executor.

import std/[base64, json, locks, math, monotimes, options, os, strutils, times]
import winim/lean
import winim/inc/uiautomation
import nim_wincap/[types as wctypes, dpi, capture, diff, resize]
import nim_winuia/[com as uiacom, types as uiatypes, patterns as uiapat, snapshot as uiasnap]
import nim_mcp/[types as mcptypes, server]
import ./[audit, contours, failsafe, input, path_engine, pen_input, state, vision_fast, windows]

proc getIntOr(args: JsonNode, key: string, defaultVal: int): int {.gcsafe.} =
  if args != nil and args.hasKey(key):
    case args[key].kind
    of JInt: return args[key].getInt()
    of JFloat: return int(round(args[key].getFloat()))
    else: discard
  defaultVal

proc getCoordInt(args: JsonNode, key: string): int32 {.gcsafe.} =
  if args == nil or not args.hasKey(key):
    raise newException(ValueError, "Missing required coordinate: " & key)
  case args[key].kind
  of JInt: int32(args[key].getInt())
  of JFloat: int32(round(args[key].getFloat()))
  else:
    raise newException(ValueError, "Coordinate '" & key & "' must be a number.")

proc getCoordPairInt(item: JsonNode, idx: int): int32 {.gcsafe.} =
  case item[idx].kind
  of JInt: int32(item[idx].getInt())
  of JFloat: int32(round(item[idx].getFloat()))
  else:
    raise newException(ValueError, "Point coordinate must be a number.")

proc getFloatOr(args: JsonNode, key: string, defaultVal: float): float {.gcsafe.} =
  if args != nil and args.hasKey(key) and args[key].kind in {JFloat, JInt}: args[key].getFloat()
  else: defaultVal

proc getBoolOr(args: JsonNode, key: string, defaultVal: bool): bool {.gcsafe.} =
  if args != nil and args.hasKey(key) and args[key].kind == JBool: args[key].getBool()
  else: defaultVal

proc getStrOr(args: JsonNode, key: string, defaultVal: string = ""): string {.gcsafe.} =
  if args != nil and args.hasKey(key) and args[key].kind == JString: args[key].getStr()
  else: defaultVal

proc getStrArrOr(args: JsonNode, key: string): seq[string] {.gcsafe.} =
  if args != nil and args.hasKey(key) and args[key].kind == JArray:
    for item in args[key]:
      if item.kind == JString and item.getStr().len > 0:
        result.add(item.getStr())

proc ensureNotPrivateScreen(st: AppState) {.gcsafe.} =
  let blocked = checkPrivacyBlock(st.cfg.privateApps)
  if blocked.len > 0:
    raise newException(CatchableError, "Blocked by privacy rule while '" & blocked & "' is foreground.")

proc parseRegionArg(args: JsonNode): Option[wctypes.Rect] {.gcsafe.} =
  if args == nil or not args.hasKey("region") or args["region"].kind notin {JObject, JArray}:
    return none(wctypes.Rect)
  let rf = parseRectFJson(args["region"])
  let l = int32(rf.left)
  let t = int32(rf.top)
  let r = l + max(1'i32, int32(rf.width))
  let b = t + max(1'i32, int32(rf.height))
  some(wctypes.Rect(left: l, top: t, right: r, bottom: b))

proc resolveCaptureRegionLocked(st: AppState, args: JsonNode): wctypes.Rect {.gcsafe.} =
  let explicit = parseRegionArg(args)
  if explicit.isSome:
    return explicit.get()
  if args != nil and args.hasKey("monitor") and args["monitor"].kind == JInt:
    let monIdx = args["monitor"].getInt()
    var monOpt: Option[wctypes.MonitorInfo]
    {.gcsafe.}:
      monOpt = getMonitorByIndex(monIdx)
    if monOpt.isSome:
      return monOpt.get().rect
    raise newException(ValueError, "Monitor index not found: " & $monIdx)
  if st.lockedTarget.isSome:
    let r = getWindowRectPhysical(cast[HWND](st.lockedTarget.get().hwnd))
    if not r.isEmpty:
      return r
  primaryMonitor().rect

proc encodeWithModeLocked(
  st: AppState,
  args: JsonNode,
  rawFrame: wctypes.Frame,
  region: wctypes.Rect,
  clickPos: Option[wctypes.Point] = none(wctypes.Point),
  drawGridDefault: bool = false,
  startTime: MonoTime = getMonoTime()
): tuple[hasImage: bool, img: McpContent, meta: JsonNode] {.gcsafe.} =
  let explicitRegion = parseRegionArg(args)
  let fmtStr = args.getStrOr("format", st.cfg.defaultFormat)
  let fmt = parseImageFormat(fmtStr)
  let quality = clamp(args.getIntOr("quality", st.cfg.defaultQuality), 1, 100)
  let hasMaxWidth = args != nil and args.hasKey("max_width") and args["max_width"].kind == JInt
  let maxWidth =
    if hasMaxWidth:
      max(16, args["max_width"].getInt())
    elif explicitRegion.isSome:
      max(16, int(region.width))
    else:
      max(160, st.cfg.defaultMaxWidth)
  let modeStr = args.getStrOr("mode", st.cfg.defaultShotMode).toLowerAscii()
  let wantDelta = modeStr in ["delta", "auto"]

  let drawGrid = args.getBoolOr("draw_grid", drawGridDefault)
  let gridModeStr = args.getStrOr("grid_mode", "physical").toLowerAscii()
  let gridMode = if gridModeStr == "normalized": wctypes.gmNormalized else: wctypes.gmPhysical
  let defaultStep = if gridMode == wctypes.gmPhysical: 0 else: 100
  let gridStep = args.getIntOr("grid_step", defaultStep)

  var ann = defaultAnnotateOptions()
  ann.drawGrid = drawGrid
  ann.gridMode = gridMode
  ann.gridStep = gridStep
  ann.clickPos = clickPos
  ann.markerStyle = msBracket
  var cursorPt: windef.POINT
  if GetCursorPos(addr cursorPt) != 0 and clickPos.isNone:
    ann.cursorPos = some(wctypes.Point(x: int32(cursorPt.x), y: int32(cursorPt.y)))

  let currScaled = if maxWidth > 0 and rawFrame.width > maxWidth: downscaleFrame(rawFrame, maxWidth) else: rawFrame
  let newHash = frameHash64(currScaled)

  if wantDelta and st.lastFrame.isSome:
    let prev = st.lastFrame.get()
    if newHash == st.lastFrameHash and prev.width == currScaled.width and prev.height == currScaled.height and prev.origin == currScaled.origin:
      let meta = %*{
        "unchanged": true,
        "delta": false,
        "frame_hash": $newHash,
        "elapsed_ms": int(inMilliseconds(getMonoTime() - startTime)),
        "region": {"left": region.left, "top": region.top, "right": region.right, "bottom": region.bottom}
      }
      return (false, McpContent(kind: mcText, text: ""), meta)

    let plan = computeDeltaCrop(prev, currScaled, padPx = 32, maxAreaRatio = 0.35)
    if plan.kind == dckUnchanged:
      let meta = %*{
        "unchanged": true,
        "delta": false,
        "frame_hash": $newHash,
        "elapsed_ms": int(inMilliseconds(getMonoTime() - startTime)),
        "region": {"left": region.left, "top": region.top, "right": region.right, "bottom": region.bottom}
      }
      return (false, McpContent(kind: mcText, text: ""), meta)
    elif plan.kind == dckDelta and modeStr in ["delta", "auto"]:
      let cropSub = cropFrame(currScaled, plan.crop)
      var deltaAnn = ann
      deltaAnn.drawGrid = false
      var cap: CaptureResult
      {.gcsafe.}:
        cap = encodeExistingFrame(cropSub, maxWidth = 0, format = fmt, quality = quality, annotate = deltaAnn, startTime = startTime)
      st.lastFrame = some(currScaled)
      st.lastFrameHash = newHash
      let b64 = encode(cap.encoded.data)
      let meta = %*{
        "width": cap.encoded.width,
        "height": cap.encoded.height,
        "format": $cap.encoded.format,
        "bytes": cap.encoded.data.len,
        "elapsed_ms": cap.elapsedMs,
        "delta": true,
        "unchanged": false,
        "area_ratio": plan.areaRatio,
        "frame_hash": $newHash,
        "dirty_rects": rawFrame.dirtyRects.len,
        "scale": float64(currScaled.width) / float64(max(1'i32, region.width)),
        "region": {"left": plan.crop.left, "top": plan.crop.top, "right": plan.crop.right, "bottom": plan.crop.bottom},
        "full_region": {"left": region.left, "top": region.top, "right": region.right, "bottom": region.bottom}
      }
      return (true, imageContent(b64, cap.encoded.mimeType), meta)

  # Full frame encode (zero extra grab!)
  var cap: CaptureResult
  {.gcsafe.}:
    cap = encodeExistingFrame(currScaled, maxWidth = 0, format = fmt, quality = quality, annotate = ann, startTime = startTime)
  st.lastFrame = some(currScaled)
  st.lastFrameHash = newHash
  let b64 = encode(cap.encoded.data)
  let meta = %*{
    "width": cap.encoded.width,
    "height": cap.encoded.height,
    "format": $cap.encoded.format,
    "bytes": cap.encoded.data.len,
    "elapsed_ms": cap.elapsedMs,
    "delta": false,
    "unchanged": false,
    "frame_hash": $newHash,
    "dirty_rects": rawFrame.dirtyRects.len,
    "scale": float64(cap.encoded.width) / float64(max(1'i32, region.width)),
    "region": {"left": region.left, "top": region.top, "right": region.right, "bottom": region.bottom}
  }
  (true, imageContent(b64, cap.encoded.mimeType), meta)

proc captureRegionLocked(st: AppState, args: JsonNode,
                         clickPos: Option[wctypes.Point] = none(wctypes.Point),
                         drawGridDefault: bool = false): tuple[hasImage: bool, img: McpContent, meta: JsonNode] {.gcsafe.} =
  let t0 = getMonoTime()
  st.ensureCaptureLocked()
  let explicitRegion = parseRegionArg(args)
  let region = resolveCaptureRegionLocked(st, args)
  let hasMaxWidth = args != nil and args.hasKey("max_width") and args["max_width"].kind == JInt
  let maxWidth =
    if hasMaxWidth: max(16, args["max_width"].getInt())
    elif explicitRegion.isSome: max(16, int(region.width))
    else: max(160, st.cfg.defaultMaxWidth)
  let raw = st.capSession.grabFrame(region = region, maxWidth = maxWidth)
  encodeWithModeLocked(st, args, raw, region, clickPos = clickPos, drawGridDefault = drawGridDefault, startTime = t0)

proc maybeSettleAndCaptureLocked(st: AppState, args: JsonNode,
                                 clickPos: Option[wctypes.Point],
                                 defaultReturnShot: bool): McpToolResult {.gcsafe.} =
  let returnShot = args.getBoolOr("return_screenshot", defaultReturnShot)
  if not returnShot:
    return okText($(%*{"ok": true}))
  ensureNotPrivateScreen(st)
  let t0 = getMonoTime()
  let region = resolveCaptureRegionLocked(st, args)
  let explicitRegion = parseRegionArg(args)
  let hasMaxWidth = args != nil and args.hasKey("max_width") and args["max_width"].kind == JInt
  let maxWidth =
    if hasMaxWidth: max(16, args["max_width"].getInt())
    elif explicitRegion.isSome: max(16, int(region.width))
    else: max(160, st.cfg.defaultMaxWidth)
  let settleMs = clamp(args.getIntOr("settle_ms", 40), 0, 1500)
  st.ensureCaptureLocked()
  let settle = st.capSession.waitForSettle(region = region, baseline = st.lastFrame, minWaitMs = settleMs, pollMs = 45, maxWaitMs = 500, maxWidth = maxWidth)
  # Reuse settle.frame directly — zero duplicate frame grab!
  let (hasImg, img, meta) = encodeWithModeLocked(st, args, settle.frame, region, clickPos = clickPos, startTime = t0)
  meta["screen_changed"] = %settle.diff.changed
  meta["settled"] = %settle.settled
  meta["max_tile_diff"] = %settle.diff.maxTileDiff
  if hasImg:
    okResult(@[textContent($meta), img])
  else:
    okText($meta)

proc compilePathOptionsFromJson(args: JsonNode): PathOptions {.gcsafe.} =
  result = defaultPathOptions()
  if args == nil:
    return
  result.flatness = max(0.05, args.getFloatOr("flatness", result.flatness))
  result.stepPx = max(0.0, args.getFloatOr("step_px", result.stepPx))
  result.cornerAngleDeg = clamp(args.getFloatOr("corner_angle_deg", result.cornerAngleDeg), 5.0, 179.0)
  result.preserveAspect = args.getBoolOr("preserve_aspect", true)
  if args.hasKey("viewbox") and args["viewbox"].kind in {JObject, JArray}:
    result.viewbox = some(parseRectFJson(args["viewbox"]))
  if args.hasKey("target_rect") and args["target_rect"].kind in {JObject, JArray}:
    result.targetRect = some(parseRectFJson(args["target_rect"]))

proc execDrawPathNodeLocked(st: AppState, ctx: McpRequestContext, node: JsonNode): StrokeExecResult {.gcsafe.} =
  let opts = compilePathOptionsFromJson(node)
  let polys = compileStrokesJson(node["strokes"], opts)
  let btn = node.getStrOr("button", "left")
  let mods = node.getStrArrOr("modifiers")
  let speed = max(50.0, node.getFloatOr("speed_px_per_sec", 1200.0))
  let nocoalesce = node.getBoolOr("nocoalesce", true)
  let downSettle = max(0, node.getIntOr("down_settle_ms", 15))
  let upSettle = max(0, node.getIntOr("up_settle_ms", 20))
  let strokeGap = max(0, node.getIntOr("stroke_gap_ms", 25))
  let syncEvery = max(0, node.getIntOr("sync_every", 0))
  let takeoverPx = max(0, node.getIntOr("takeover_threshold_px", 45))
  let backend = node.getStrOr("backend", "mouse")
  let pStart = int32(clamp(node.getIntOr("pressure_start", 768), 0, 1024))
  let pEnd = int32(clamp(node.getIntOr("pressure_end", 768), 0, 1024))
  let tiltX = int32(clamp(node.getIntOr("tilt_x", 0), -90, 90))
  let tiltY = int32(clamp(node.getIntOr("tilt_y", 0), -90, 90))

  let cancelFn: InputCancelCheck = proc(): bool {.gcsafe.} =
    ctx.isCancelled() or st.failsafe.isTripped

  drawPolylines(
    polys, button = btn, modifiers = mods, speedPxPerSec = speed, nocoalesce = nocoalesce,
    downSettleMs = downSettle, upSettleMs = upSettle, strokeGapMs = strokeGap,
    syncEvery = syncEvery, takeoverThresholdPx = takeoverPx, backend = backend,
    pressureStart = pStart, pressureEnd = pEnd, tiltX = tiltX, tiltY = tiltY, cancelCheck = cancelFn
  )

proc ensureLockedForegroundLocked(st: AppState) {.gcsafe.} =
  if st.lockedTarget.isSome:
    let hw = cast[HWND](st.lockedTarget.get().hwnd)
    if not ensureForeground(hw, allowSamePidModal = true):
      raise newException(CatchableError, "Failed to focus locked target window: " & st.lockedTarget.get().title)

proc registerScreenTools*(mcp: McpServer, st: AppState) =
  mcp.registerTool(
    "screenshot",
    "Capture a monitor, locked window, or 1:1 physical region crop. Supports mode='full'|'delta'|'auto' (auto/delta skip unchanged frames and crop localized changes for 5-15x fewer bytes/tokens).",
    %*{
      "type": "object",
      "properties": {
        "format": {"type": "string", "enum": ["jpeg", "png", "webp_lossy", "webp_lossless"]},
        "quality": {"type": "integer", "minimum": 1, "maximum": 100},
        "max_width": {"type": "integer", "minimum": 16},
        "monitor": {"type": "integer", "minimum": 0},
        "region": {"type": "object", "properties": {"left": {"type": "number"}, "top": {"type": "number"}, "width": {"type": "number"}, "height": {"type": "number"}}},
        "mode": {"type": "string", "enum": ["full", "auto", "delta"]},
        "draw_grid": {"type": "boolean"},
        "grid_mode": {"type": "string", "enum": ["physical", "normalized"], "default": "physical"},
        "grid_step": {"type": "integer", "minimum": 0}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateScreen(st)
      let t0 = epochTime()
      var hasImg = false
      var img: McpContent
      var meta: JsonNode
      {.gcsafe.}:
        withLock st.desktopLock:
          (hasImg, img, meta) = captureRegionLocked(st, args)
      st.audit.record(ctx.clientLabel, "screenshot", "ok", int((epochTime() - t0) * 1000.0), args)
      if hasImg: okResult(@[textContent($meta), img]) else: okText($meta),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "loupe_at",
    "Capture a tiny 1:1 native-resolution square zoom crop around physical (x, y) (~3-5 KB JPEG) for pixel-exact CAD/Figma/spreadsheet verification.",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "number"}, "y": {"type": "number"},
        "size": {"type": "integer", "minimum": 32, "maximum": 640, "default": 160},
        "format": {"type": "string", "enum": ["jpeg", "png", "webp_lossy", "webp_lossless"], "default": "jpeg"},
        "quality": {"type": "integer", "minimum": 1, "maximum": 100, "default": 85},
        "draw_crosshair": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateScreen(st)
      let t0 = getMonoTime()
      let cx = getCoordInt(args, "x")
      let cy = getCoordInt(args, "y")
      let sz = int32(clamp(args.getIntOr("size", 160), 32, 640))
      let half = sz div 2'i32
      let region = wctypes.Rect(left: cx - half, top: cy - half, right: cx - half + sz, bottom: cy - half + sz)
      let fmt = parseImageFormat(args.getStrOr("format", "jpeg"))
      let quality = clamp(args.getIntOr("quality", 85), 1, 100)
      var ann = defaultAnnotateOptions()
      if args.getBoolOr("draw_crosshair", true):
        ann.clickPos = some(wctypes.Point(x: cx, y: cy))
        ann.markerStyle = msBracket
      var cap: CaptureResult
      {.gcsafe.}:
        withLock st.desktopLock:
          st.ensureCaptureLocked()
          cap = st.capSession.captureAndEncode(region = region, maxWidth = int(sz), format = fmt, quality = quality, annotate = ann)
      let b64 = encode(cap.encoded.data)
      let meta = %*{
        "x": cx, "y": cy, "width": cap.encoded.width, "height": cap.encoded.height,
        "bytes": cap.encoded.data.len, "scale": 1.0,
        "elapsed_ms": int(inMilliseconds(getMonoTime() - t0)),
        "region": {"left": region.left, "top": region.top, "right": region.right, "bottom": region.bottom}
      }
      st.audit.record(ctx.clientLabel, "loupe_at", "ok", int(inMilliseconds(getMonoTime() - t0)), args)
      okResult(@[textContent($meta), imageContent(b64, cap.encoded.mimeType)]),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "get_cursor_pos",
    "Return exact physical desktop cursor coordinates (x, y) without capturing a screenshot.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let p = getCursorPosPhysical()
      okText($(%*{"x": p.x, "y": p.y, "pen_injection_available": isPenInjectionAvailable()})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "get_screen_state",
    "Ultra-fast fused desktop snapshot in one call (~1-2 ms, zero screenshot): active window, cursor position, pen availability, locked target window, failsafe/shake state, and primary monitor bounds.",
    %*{"type": "object", "properties": {"include_monitors": {"type": "boolean", "default": false}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let p = getCursorPosPhysical()
      let active = getActiveWindowSummary()
      var activeNode = newJNull()
      if active.isSome:
        let w = active.get()
        activeNode = %*{
          "hwnd": w.hwnd, "pid": w.pid, "title": w.title, "class_name": w.className,
          "minimized": w.minimized, "maximized": w.maximized,
          "rect": {"left": w.rect.left, "top": w.rect.top, "right": w.rect.right, "bottom": w.rect.bottom}
        }
      var lockedNode = newJNull()
      {.gcsafe.}:
        withLock st.desktopLock:
          if st.lockedTarget.isSome:
            let lt = st.lockedTarget.get()
            lockedNode = %*{"hwnd": lt.hwnd, "pid": lt.pid, "title": lt.title}
      let pm = primaryMonitor()
      var payload = %*{
        "cursor": {"x": p.x, "y": p.y},
        "pen_injection_available": isPenInjectionAvailable(),
        "active_window": activeNode,
        "locked_window": lockedNode,
        "failsafe_tripped": st.failsafe.isTripped,
        "failsafe_reason": $st.failsafe.getTripReason(),
        "event_seq": st.failsafe.getEventSeq(),
        "primary_monitor": {
          "left": pm.rect.left, "top": pm.rect.top, "right": pm.rect.right, "bottom": pm.rect.bottom,
          "width": pm.rect.width, "height": pm.rect.height
        }
      }
      if args.getBoolOr("include_monitors", false):
        var mons = newJArray()
        {.gcsafe.}:
          for m in getMonitorsPhysical():
            mons.add(%*{
              "index": m.index, "is_primary": m.isPrimary, "device_name": m.deviceName,
              "rect": {"left": m.rect.left, "top": m.rect.top, "right": m.rect.right, "bottom": m.rect.bottom, "width": m.rect.width, "height": m.rect.height}
            })
        payload["monitors"] = mons
      okText($payload),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "wait_for_screen_change",
    "Wait until a screen region changes by >= min_change_ratio (DXGI polling). Returns changed_ratio, dirty_bbox, elapsed_ms, and optional final screenshot.",
    %*{
      "type": "object",
      "properties": {
        "region": {"type": "object"}, "monitor": {"type": "integer", "minimum": 0},
        "timeout_ms": {"type": "integer", "minimum": 50, "maximum": 30000, "default": 5000},
        "poll_ms": {"type": "integer", "minimum": 15, "maximum": 1000, "default": 40},
        "channel_threshold": {"type": "integer", "minimum": 1, "maximum": 255, "default": 14},
        "min_change_ratio": {"type": "number", "minimum": 0.0001, "maximum": 1.0, "default": 0.003},
        "stride": {"type": "integer", "minimum": 1, "maximum": 8, "default": 2},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateScreen(st)
      let t0 = epochTime()
      let timeoutMs = clamp(args.getIntOr("timeout_ms", 5000), 50, 30000)
      let pollMs = clamp(args.getIntOr("poll_ms", 40), 15, 1000)
      let chanThr = clamp(args.getIntOr("channel_threshold", 14), 1, 255)
      let minRatio = clamp(args.getFloatOr("min_change_ratio", 0.003), 0.0001, 1.0)
      let stride = clamp(args.getIntOr("stride", 2), 1, 8)
      let returnShot = args.getBoolOr("return_screenshot", false)

      var baseline: wctypes.Frame
      var lastFrame: wctypes.Frame
      var region: wctypes.Rect
      {.gcsafe.}:
        withLock st.desktopLock:
          region = resolveCaptureRegionLocked(st, args)
          st.ensureCaptureLocked()
          baseline = st.capSession.grabFrame(region = region)
          lastFrame = baseline

      var changed = false
      var cancelled = false
      var lastDiff = FrameDiffStats()
      var polls = 0

      while int((epochTime() - t0) * 1000.0) < timeoutMs:
        if ctx.isCancelled() or st.failsafe.isTripped:
          cancelled = true
          break
        sleep(pollMs)
        var cur: wctypes.Frame
        {.gcsafe.}:
          withLock st.desktopLock:
            st.ensureCaptureLocked()
            cur = st.capSession.grabFrame(region = region, timeoutMs = uint32(pollMs))
        lastFrame = cur
        inc polls
        if cur.width == baseline.width and cur.height == baseline.height:
          lastDiff = computeFrameDiff(baseline.bgra, cur.bgra, cur.width, cur.height, channelThreshold = chanThr, stride = stride)
          if lastDiff.changedRatio >= minRatio:
            changed = true
            break

      var meta = %*{
        "changed": changed, "cancelled": cancelled, "polls": polls,
        "elapsed_ms": int((epochTime() - t0) * 1000.0),
        "changed_ratio": lastDiff.changedRatio, "max_channel_diff": lastDiff.maxChannelDiff,
        "region": {"left": region.left, "top": region.top, "width": region.width, "height": region.height}
      }
      if lastDiff.hasChange:
        meta["dirty_bbox"] = %*{
          "left": int(region.left) + lastDiff.diffLeft, "top": int(region.top) + lastDiff.diffTop,
          "right": int(region.left) + lastDiff.diffRight, "bottom": int(region.top) + lastDiff.diffBottom
        }
      if returnShot and not cancelled:
        var hasImg = false
        var img: McpContent
        var capMeta: JsonNode
        {.gcsafe.}:
          withLock st.desktopLock:
            (hasImg, img, capMeta) = encodeWithModeLocked(st, args, lastFrame, region)
        meta["screenshot"] = capMeta
        if hasImg:
          return okResult(@[textContent($meta), img])
      okText($meta),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "find_color",
    "Ultra-fast clustered RGB/#RRGGBB color locator returning physical desktop centroids and bounding boxes sorted by cluster size.",
    %*{
      "type": "object",
      "required": ["color"],
      "properties": {
        "color": {"type": "string"},
        "tolerance": {"type": "integer", "minimum": 0, "maximum": 128, "default": 12},
        "max_matches": {"type": "integer", "minimum": 1, "maximum": 128, "default": 16},
        "min_cluster_dist": {"type": "integer", "minimum": 2, "maximum": 200, "default": 14},
        "stride": {"type": "integer", "minimum": 1, "maximum": 8, "default": 1},
        "region": {"type": "object"}, "monitor": {"type": "integer", "minimum": 0}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateScreen(st)
      let t0 = epochTime()
      let (tr, tg, tb) = parseHexColor(args["color"].getStr())
      let tol = clamp(args.getIntOr("tolerance", 12), 0, 128)
      let maxMatches = clamp(args.getIntOr("max_matches", 16), 1, 128)
      let minDist = clamp(args.getIntOr("min_cluster_dist", 14), 2, 200)
      let stride = clamp(args.getIntOr("stride", 1), 1, 8)
      var frame: wctypes.Frame
      {.gcsafe.}:
        withLock st.desktopLock:
          let region = resolveCaptureRegionLocked(st, args)
          st.ensureCaptureLocked()
          frame = st.capSession.grabFrame(region = region)
      let matches = findColorMatches(frame.bgra, frame.width, frame.height, tr, tg, tb,
                                     tolerance = tol, maxMatches = maxMatches, minClusterDist = minDist, stride = stride)
      var arr = newJArray()
      for m in matches:
        arr.add(%*{
          "x": int(frame.origin.left) + m.x, "y": int(frame.origin.top) + m.y,
          "pixels": m.pixelCount,
          "rect": {
            "left": int(frame.origin.left) + m.left, "top": int(frame.origin.top) + m.top,
            "right": int(frame.origin.left) + m.right + 1, "bottom": int(frame.origin.top) + m.bottom + 1
          },
          "avg_hex": "#" & toHex(m.avgR, 2) & toHex(m.avgG, 2) & toHex(m.avgB, 2)
        })
      okText($(%*{"count": matches.len, "elapsed_ms": int((epochTime() - t0) * 1000.0), "matches": arr})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "sample_pixels",
    "Sample exact RGB and #RRGGBB colors at one or more physical desktop coordinates.",
    %*{
      "type": "object",
      "required": ["points"],
      "properties": {"points": {"type": "array", "items": {"type": "array", "items": {"type": "number"}, "minItems": 2}}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateScreen(st)
      let ptsNode = args["points"]
      if ptsNode.kind != JArray or ptsNode.len == 0:
        return errorResult("'points' must be a non-empty array of [x, y] pairs.")
      var reqPts = newSeqOfCap[tuple[x, y: int32]](ptsNode.len)
      var minX = high(int32); var minY = high(int32); var maxX = low(int32); var maxY = low(int32)
      for item in ptsNode:
        if item.kind != JArray or item.len < 2:
          return errorResult("Each point must be [x, y].")
        let x = getCoordPairInt(item, 0)
        let y = getCoordPairInt(item, 1)
        reqPts.add((x, y))
        if x < minX: minX = x
        if y < minY: minY = y
        if x > maxX: maxX = x
        if y > maxY: maxY = y
      let bboxArea = int64(maxX - minX + 1'i32) * int64(maxY - minY + 1'i32)
      var outArr = newJArray()
      {.gcsafe.}:
        withLock st.desktopLock:
          st.ensureCaptureLocked()
          if bboxArea > 4_000_000'i64 and reqPts.len <= 16:
            for p in reqPts:
              let frame = st.capSession.grabFrame(region = wctypes.Rect(left: p.x, top: p.y, right: p.x + 1'i32, bottom: p.y + 1'i32))
              if frame.bgra.len >= 4:
                outArr.add(%*{"x": p.x, "y": p.y, "r": frame.bgra[2], "g": frame.bgra[1], "b": frame.bgra[0],
                             "hex": "#" & toHex(frame.bgra[2], 2) & toHex(frame.bgra[1], 2) & toHex(frame.bgra[0], 2)})
          else:
            let frame = st.capSession.grabFrame(region = wctypes.Rect(left: minX, top: minY, right: maxX + 1'i32, bottom: maxY + 1'i32))
            for p in reqPts:
              let lx = clamp(int(p.x - frame.origin.left), 0, frame.width - 1)
              let ly = clamp(int(p.y - frame.origin.top), 0, frame.height - 1)
              let off = (ly * frame.width + lx) * 4
              outArr.add(%*{"x": p.x, "y": p.y, "r": frame.bgra[off + 2], "g": frame.bgra[off + 1], "b": frame.bgra[off],
                           "hex": "#" & toHex(frame.bgra[off + 2], 2) & toHex(frame.bgra[off + 1], 2) & toHex(frame.bgra[off], 2)})
      okText($(%*{"pixels": outArr})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "extract_contours",
    "Extract simplified vector contours (SVG `d` paths) from a screen region or monitor using Canny/NMS edges or Otsu dark-ink thresholding. Feed svg_paths straight into draw_path.",
    %*{
      "type": "object",
      "properties": {
        "region": {"type": "object"}, "monitor": {"type": "integer", "minimum": 0},
        "mode": {"type": "string", "enum": ["edges", "threshold"], "default": "edges"},
        "threshold": {"type": "integer", "minimum": 0, "maximum": 255},
        "invert": {"type": "boolean", "default": false},
        "min_len": {"type": "integer", "minimum": 3, "default": 12},
        "epsilon": {"type": "number", "minimum": 0.25, "default": 1.5},
        "max_contours": {"type": "integer", "minimum": 1, "default": 120},
        "max_width": {"type": "integer", "minimum": 0, "default": 0},
        "absolute_coords": {"type": "boolean", "default": true},
        "blur": {"type": "boolean", "default": true},
        "bridge_gap_px": {"type": "number", "minimum": 0, "maximum": 20, "default": 4.5},
        "skip_borders": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateScreen(st)
      let t0 = epochTime()
      let mode = if args.getStrOr("mode", "edges").toLowerAscii() == "threshold": cmThreshold else: cmEdges
      let maxW = max(0, args.getIntOr("max_width", 0))
      var res: ContourResult
      var region: wctypes.Rect
      {.gcsafe.}:
        withLock st.desktopLock:
          region = resolveCaptureRegionLocked(st, args)
          st.ensureCaptureLocked()
          let raw = st.capSession.grabFrame(region = region, maxWidth = maxW)
          let frame = if maxW > 0 and raw.width > maxW: downscaleFrame(raw, maxW) else: raw
          res = extractContours(
            frame, mode = mode, threshold = args.getIntOr("threshold", 0),
            invert = args.getBoolOr("invert", false), minLen = max(3, args.getIntOr("min_len", 12)),
            epsilon = max(0.25, args.getFloatOr("epsilon", 1.5)), maxContours = max(1, args.getIntOr("max_contours", 120)),
            absoluteCoords = args.getBoolOr("absolute_coords", true), blur = args.getBoolOr("blur", true),
            bridgeGapPx = max(0.0, args.getFloatOr("bridge_gap_px", 4.5)), skipBorders = args.getBoolOr("skip_borders", true)
          )
      var pathsArr = newJArray()
      for p in res.svgPaths: pathsArr.add(%p)
      st.audit.record(ctx.clientLabel, "extract_contours", "ok", int((epochTime() - t0) * 1000.0), %*{"contours": res.svgPaths.len})
      okText($(%*{
        "mode": $mode, "threshold_used": res.thresholdUsed, "raw_edge_pixels": res.rawEdgePixels,
        "contour_count": res.svgPaths.len, "total_points": res.totalPoints,
        "absolute_coords": args.getBoolOr("absolute_coords", true),
        "region": {"left": region.left, "top": region.top, "width": region.width, "height": region.height},
        "svg_paths": pathsArr
      })),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "click",
    "Move to physical desktop coordinates (x, y) and click with optional modifiers, hold_ms, WM_NULL UI sync, and zero-double-grab post-action capture.",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "number"}, "y": {"type": "number"},
        "button": {"type": "string", "enum": ["left", "right", "middle"]},
        "double_click": {"type": "boolean"},
        "modifiers": {"type": "array", "items": {"type": "string"}},
        "hold_ms": {"type": "integer", "minimum": 0},
        "sync": {"type": "boolean", "default": true},
        "settle_ms": {"type": "integer", "minimum": 0, "maximum": 1500, "default": 40},
        "mode": {"type": "string", "enum": ["full", "auto", "delta"]},
        "return_screenshot": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = getCoordInt(args, "x")
      let y = getCoordInt(args, "y")
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          clickAt(x, y, args.getStrOr("button", "left"), args.getBoolOr("double_click", false),
                  modifiers = args.getStrArrOr("modifiers"), holdMs = max(0, args.getIntOr("hold_ms", 0)),
                  syncUi = args.getBoolOr("sync", true))
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x, y: y)), defaultReturnShot = true)
      st.audit.record(ctx.clientLabel, "click", "ok", int((epochTime() - t0) * 1000.0), args),
    annotations = some(McpToolAnnotations(destructiveHint: some(false))),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "move",
    "Move cursor to physical desktop coordinates (x, y).",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {"x": {"type": "number"}, "y": {"type": "number"}, "return_screenshot": {"type": "boolean", "default": false}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = getCoordInt(args, "x")
      let y = getCoordInt(args, "y")
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          moveCursor(x, y)
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x, y: y)), defaultReturnShot = false)
      st.audit.record(ctx.clientLabel, "move", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "drag",
    "Drag mouse from (x1, y1) to (x2, y2) with hold settle, SM_CXDRAG breakaway step, WM_NULL UI sync, try/finally button release, and mid-drag cancel/takeover abort.",
    %*{
      "type": "object",
      "required": ["x1", "y1", "x2", "y2"],
      "properties": {
        "x1": {"type": "number"}, "y1": {"type": "number"},
        "x2": {"type": "number"}, "y2": {"type": "number"},
        "button": {"type": "string", "enum": ["left", "right", "middle"]},
        "modifiers": {"type": "array", "items": {"type": "string"}},
        "duration_ms": {"type": "integer", "minimum": 0},
        "steps": {"type": "integer", "minimum": 0},
        "hold_ms": {"type": "integer", "minimum": 0},
        "takeover_threshold_px": {"type": "integer", "minimum": 0, "default": 45},
        "mode": {"type": "string", "enum": ["full", "auto", "delta"]},
        "return_screenshot": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x1 = getCoordInt(args, "x1"); let y1 = getCoordInt(args, "y1")
      let x2 = getCoordInt(args, "x2"); let y2 = getCoordInt(args, "y2")
      let cancelFn: InputCancelCheck = proc(): bool {.gcsafe.} = ctx.isCancelled() or st.failsafe.isTripped
      var dr: DragResult
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          dr = dragBetweenDetailed(x1, y1, x2, y2, args.getStrOr("button", "left"),
                                   steps = args.getIntOr("steps", 0), durationMs = args.getIntOr("duration_ms", 300),
                                   holdMs = args.getIntOr("hold_ms", 60), modifiers = args.getStrArrOr("modifiers"),
                                   takeoverThresholdPx = max(0, args.getIntOr("takeover_threshold_px", 45)), cancelCheck = cancelFn)
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x2, y: y2)), defaultReturnShot = true)
          if result.content.len > 0 and result.content[0].kind == mcText:
            var meta = parseJson(result.content[0].text)
            meta["drag"] = %*{
              "start_actual": [dr.startActual.x, dr.startActual.y],
              "end_actual": [dr.endActual.x, dr.endActual.y],
              "steps_sent": dr.stepsSent, "elapsed_ms": dr.elapsedMs,
              "max_sync_wait_ms": dr.maxSyncWaitMs, "aborted_reason": dr.abortedReason
            }
            result.content[0] = textContent($meta)
      st.audit.record(ctx.clientLabel, "drag", if dr.abortedReason.len == 0: "ok" else: "aborted", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "draw_path",
    "Draw hair-accurate continuous curves and multi-stroke paths in one call (SVG `d` strings or typed primitives). Supports viewbox->target_rect, NOCOALESCE, curvature pacing, modifiers, mid-stroke failsafe/takeover abort, and pooled PT_PEN pressure/tilt injection.",
    %*{
      "type": "object",
      "required": ["strokes"],
      "properties": {
        "strokes": {"type": "array"}, "viewbox": {"type": "object"}, "target_rect": {"type": "object"},
        "preserve_aspect": {"type": "boolean", "default": true},
        "flatness": {"type": "number", "minimum": 0.05, "default": 0.5},
        "step_px": {"type": "number", "minimum": 0, "default": 2.0},
        "corner_angle_deg": {"type": "number", "minimum": 5, "maximum": 179, "default": 35.0},
        "speed_px_per_sec": {"type": "number", "minimum": 50, "default": 1200.0},
        "button": {"type": "string", "enum": ["left", "right", "middle"], "default": "left"},
        "modifiers": {"type": "array", "items": {"type": "string"}},
        "nocoalesce": {"type": "boolean", "default": true},
        "down_settle_ms": {"type": "integer", "minimum": 0, "default": 15},
        "up_settle_ms": {"type": "integer", "minimum": 0, "default": 20},
        "stroke_gap_ms": {"type": "integer", "minimum": 0, "default": 25},
        "sync_every": {"type": "integer", "minimum": 0, "default": 0},
        "takeover_threshold_px": {"type": "integer", "minimum": 0, "default": 45},
        "backend": {"type": "string", "enum": ["mouse", "pen"], "default": "mouse"},
        "pressure_start": {"type": "integer", "minimum": 0, "maximum": 1024, "default": 768},
        "pressure_end": {"type": "integer", "minimum": 0, "maximum": 1024, "default": 768},
        "tilt_x": {"type": "integer", "minimum": -90, "maximum": 90, "default": 0},
        "tilt_y": {"type": "integer", "minimum": -90, "maximum": 90, "default": 0},
        "region": {"type": "object"}, "return_screenshot": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      var sr: StrokeExecResult
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          sr = execDrawPathNodeLocked(st, ctx, args)
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = true)
          if result.content.len > 0 and result.content[0].kind == mcText:
            var meta = parseJson(result.content[0].text)
            meta["draw"] = %*{
              "strokes_drawn": sr.strokesDrawn, "points_sent": sr.pointsSent,
              "elapsed_ms": sr.elapsedMs, "max_sync_wait_ms": sr.maxSyncWaitMs,
              "end_actual": [sr.endActual.x, sr.endActual.y],
              "aborted_reason": sr.abortedReason, "backend_used": sr.backendUsed
            }
            result.content[0] = textContent($meta)
      st.audit.record(ctx.clientLabel, "draw_path", if sr.abortedReason.len == 0: "ok" else: "aborted",
                      int((epochTime() - t0) * 1000.0), %*{"strokes": sr.strokesDrawn, "points": sr.pointsSent, "backend": sr.backendUsed}),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "scroll",
    "Scroll vertically/horizontally at (x, y) with optional modifiers.",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "number"}, "y": {"type": "number"},
        "delta_y": {"type": "integer"}, "delta_x": {"type": "integer"},
        "modifiers": {"type": "array", "items": {"type": "string"}},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = getCoordInt(args, "x"); let y = getCoordInt(args, "y")
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          scrollAt(x, y, int32(args.getIntOr("delta_y", 0)), int32(args.getIntOr("delta_x", 0)), modifiers = args.getStrArrOr("modifiers"))
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false)
      st.audit.record(ctx.clientLabel, "scroll", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "type_text",
    "Type Unicode text into the currently focused control (chunked SendInput bursts, \\t -> VK_TAB, cancellable).",
    %*{
      "type": "object",
      "required": ["text"],
      "properties": {"text": {"type": "string"}, "delay_ms": {"type": "integer"}, "return_screenshot": {"type": "boolean", "default": false}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let cancelFn: InputCancelCheck = proc(): bool {.gcsafe.} = ctx.isCancelled() or st.failsafe.isTripped
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          typeUnicodeText(args["text"].getStr(), args.getIntOr("delay_ms", 0), cancelCheck = cancelFn)
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false)
      st.audit.record(ctx.clientLabel, "type_text", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "click_and_type",
    "Click (x, y), sync UI, verify foreground focus, type Unicode text, and optionally press Enter.",
    %*{
      "type": "object",
      "required": ["x", "y", "text"],
      "properties": {
        "x": {"type": "number"}, "y": {"type": "number"}, "text": {"type": "string"},
        "press_enter": {"type": "boolean", "default": false},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = getCoordInt(args, "x"); let y = getCoordInt(args, "y")
      let cancelFn: InputCancelCheck = proc(): bool {.gcsafe.} = ctx.isCancelled() or st.failsafe.isTripped
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          clickAt(x, y, "left", false, syncUi = true)
          sleep(25)
          ensureLockedForegroundLocked(st)
          typeUnicodeText(args["text"].getStr(), 0, cancelCheck = cancelFn)
          if args.getBoolOr("press_enter", false):
            pressChord("enter")
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x, y: y)), defaultReturnShot = false)
      st.audit.record(ctx.clientLabel, "click_and_type", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "press_key",
    "Send a key or chord (e.g. 'enter', 'ctrl+s', 'alt+tab', 'ctrl+shift+p') with optional hold_ms.",
    %*{
      "type": "object",
      "required": ["key"],
      "properties": {"key": {"type": "string"}, "hold_ms": {"type": "integer", "minimum": 0, "maximum": 5000}, "return_screenshot": {"type": "boolean", "default": false}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          pressChord(args["key"].getStr(), holdMs = clamp(args.getIntOr("hold_ms", 0), 0, 5000))
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false)
      st.audit.record(ctx.clientLabel, "press_key", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "wait",
    "Cancellable sleep (capped at 10000 ms, polls failsafe/cancel every 25 ms) with optional screenshot.",
    %*{
      "type": "object",
      "properties": {"ms": {"type": "integer", "minimum": 0, "maximum": 10000}, "return_screenshot": {"type": "boolean", "default": false}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      var rem = clamp(args.getIntOr("ms", 300), 0, 10000)
      while rem > 0:
        if ctx.isCancelled() or st.failsafe.isTripped:
          return errorResult("wait interrupted by cancel or failsafe.")
        let sl = min(25, rem)
        sleep(sl)
        rem -= sl
      {.gcsafe.}:
        withLock st.desktopLock:
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "run_actions",
    "Execute a batch of actions in ONE round-trip (click, move, drag, draw_path, scroll, mouse_down, mouse_up, key_down, key_up, type, key, wait, focus_window, wait_for_window, clipboard_set, clipboard_get, uia_click_ref, uia_invoke, uia_set_value, uia_toggle, uia_select) with guaranteed release of held inputs and per-step timing telemetry.",
    %*{
      "type": "object",
      "required": ["actions"],
      "properties": {
        "actions": {"type": "array", "items": {"type": "object"}},
        "region": {"type": "object"},
        "abort_if_foreground_changes": {"type": "boolean", "default": false},
        "mode": {"type": "string", "enum": ["full", "auto", "delta"]},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let actions = args["actions"]
      if actions.kind != JArray:
        return errorResult("'actions' must be an array.")
      let abortOnFgChange = args.getBoolOr("abort_if_foreground_changes", false)
      let startFg = GetForegroundWindow()
      let cancelFn: InputCancelCheck = proc(): bool {.gcsafe.} = ctx.isCancelled() or st.failsafe.isTripped
      let winCancelFn: WindowCancelCheck = proc(): bool {.gcsafe.} = ctx.isCancelled() or st.failsafe.isTripped
      var executed = 0
      var stepTimings = newJArray()
      var capturedOutputs = newJArray()
      {.gcsafe.}:
        withLock st.desktopLock:
          var held = HeldInputState()
          defer: held.releaseAll()
          for step in actions:
            let stepT0 = epochTime()
            if ctx.isCancelled():
              return errorResult("Batch cancelled after " & $executed & " actions.")
            st.failsafe.checkAndGuard()
            if abortOnFgChange and executed > 0 and GetForegroundWindow() != startFg:
              return errorResult("Batch aborted at step " & $executed & ": foreground window changed.")
            let op = step.getStrOr("op").toLowerAscii()
            case op
            of "click":
              ensureLockedForegroundLocked(st)
              clickAt(getCoordInt(step, "x"), getCoordInt(step, "y"),
                      step.getStrOr("button", "left"), step.getBoolOr("double_click", false),
                      modifiers = step.getStrArrOr("modifiers"), holdMs = max(0, step.getIntOr("hold_ms", 0)),
                      syncUi = step.getBoolOr("sync", true))
            of "move":
              moveCursor(getCoordInt(step, "x"), getCoordInt(step, "y"))
            of "drag":
              ensureLockedForegroundLocked(st)
              let dr = dragBetweenDetailed(getCoordInt(step, "x1"), getCoordInt(step, "y1"),
                                           getCoordInt(step, "x2"), getCoordInt(step, "y2"),
                                           step.getStrOr("button", "left"),
                                           steps = step.getIntOr("steps", 0), durationMs = step.getIntOr("duration_ms", 300),
                                           holdMs = step.getIntOr("hold_ms", 60), modifiers = step.getStrArrOr("modifiers"),
                                           takeoverThresholdPx = max(0, step.getIntOr("takeover_threshold_px", 45)), cancelCheck = cancelFn)
              if dr.abortedReason.len > 0:
                return errorResult("drag aborted after " & $executed & " actions: " & dr.abortedReason)
            of "draw_path":
              ensureLockedForegroundLocked(st)
              let sr = execDrawPathNodeLocked(st, ctx, step)
              if sr.abortedReason.len > 0:
                return errorResult("draw_path aborted after " & $executed & " actions: " & sr.abortedReason)
            of "scroll":
              ensureLockedForegroundLocked(st)
              scrollAt(getCoordInt(step, "x"), getCoordInt(step, "y"),
                       int32(step.getIntOr("delta_y", 0)), int32(step.getIntOr("delta_x", 0)),
                       modifiers = step.getStrArrOr("modifiers"))
            of "mouse_down":
              ensureLockedForegroundLocked(st)
              held.mouseDown(step.getStrOr("button", "left"))
            of "mouse_up":
              held.mouseUp(step.getStrOr("button", "left"))
            of "key_down":
              ensureLockedForegroundLocked(st)
              held.keyDown(step["key"].getStr())
            of "key_up":
              held.keyUp(step["key"].getStr())
            of "type":
              ensureLockedForegroundLocked(st)
              typeUnicodeText(step["text"].getStr(), step.getIntOr("delay_ms", 0), cancelCheck = cancelFn)
            of "key":
              ensureLockedForegroundLocked(st)
              pressChord(step["key"].getStr(), holdMs = clamp(step.getIntOr("hold_ms", 0), 0, 5000))
            of "wait":
              var rem = clamp(step.getIntOr("ms", 100), 0, 10000)
              while rem > 0:
                if cancelFn():
                  return errorResult("Batch wait interrupted after " & $executed & " actions.")
                let sl = min(25, rem)
                sleep(sl)
                rem -= sl
            of "focus_window":
              let hw = if step.hasKey("hwnd") and step["hwnd"].kind == JInt: step["hwnd"].getBiggestInt() else: 0'i64
              let found = findWindowByFilter(step.getStrOr("title"), hw)
              if found.isNone:
                return errorResult("focus_window failed at step " & $executed & ": window not found.")
              discard ensureForegroundDetailed(cast[HWND](found.get().hwnd))
            of "wait_for_window":
              let found = waitForWindow(step.getStrOr("title"), clamp(step.getIntOr("timeout_ms", 5000), 100, 30000), cancelCheck = winCancelFn)
              if found.isNone:
                return errorResult("wait_for_window timed out at step " & $executed)
            of "clipboard_set":
              clipboardSetText(step["text"].getStr())
            of "clipboard_get":
              ensureNotPrivateScreen(st)
              capturedOutputs.add(%*{"step": executed, "op": "clipboard_get", "text": clipboardGetText()})
            of "uia_click_ref":
              let refId = step.getIntOr("ref", 0)
              var nodeInfo: uiasnap.SnapshotNode
              var el: uiacom.ComPtr[IUIAutomationElement]
              withLock st.uiaLock:
                el = st.snapshotStore.resolveRef(refId)
                nodeInfo = st.snapshotStore.resolveRefNode(refId)
              let ptOpt = el.resolveClickPoint(nodeInfo.rect)
              if ptOpt.isNone:
                return errorResult("uia_click_ref failed at step " & $executed & ": no click point for ref " & $refId)
              clickAt(ptOpt.get().x + int32(step.getIntOr("offset_x", 0)),
                      ptOpt.get().y + int32(step.getIntOr("offset_y", 0)),
                      step.getStrOr("button", "left"), step.getBoolOr("double_click", false),
                      modifiers = step.getStrArrOr("modifiers"))
            of "uia_invoke":
              withLock st.uiaLock:
                let el = st.snapshotStore.resolveRef(step.getIntOr("ref", 0))
                discard el.invoke()
            of "uia_set_value":
              withLock st.uiaLock:
                let el = st.snapshotStore.resolveRef(step.getIntOr("ref", 0))
                discard el.setValue(step.getStrOr("value"))
            of "uia_toggle":
              let target = step.getStrOr("target").toLowerAscii()
              withLock st.uiaLock:
                let el = st.snapshotStore.resolveRef(step.getIntOr("ref", 0))
                case target
                of "on": discard el.setToggle(tsOn)
                of "off": discard el.setToggle(tsOff)
                else: discard el.toggle()
            of "uia_select":
              withLock st.uiaLock:
                let el = st.snapshotStore.resolveRef(step.getIntOr("ref", 0))
                discard el.selectItem()
            else:
              return errorResult("Unknown batch op: " & op)
            stepTimings.add(%int((epochTime() - stepT0) * 1000.0))
            inc executed
          if args.getBoolOr("return_screenshot", false):
            let (hasImg, img, meta) = captureRegionLocked(st, args)
            meta["executed"] = %executed
            meta["step_timings_ms"] = stepTimings
            if capturedOutputs.len > 0:
              meta["outputs"] = capturedOutputs
            if hasImg:
              result = okResult(@[textContent($meta), img])
            else:
              result = okText($meta)
          else:
            var payload = %*{"ok": true, "executed": executed, "step_timings_ms": stepTimings}
            if capturedOutputs.len > 0:
              payload["outputs"] = capturedOutputs
            result = okText($payload)
      st.audit.record(ctx.clientLabel, "run_actions", "ok", int((epochTime() - t0) * 1000.0), %*{"count": executed}),
    requiredScopes = ["input"]
  )
