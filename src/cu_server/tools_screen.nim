## Screen capture, mouse/keyboard input, wait, and run_actions batch tools.
## Fixes Python v1 flaws: DXGI dirty rects, non-occluding msBracket click markers,
## click_and_type foreground verification, and default JPEG q=78 fast capture.

import std/[base64, json, locks, options, os, strutils, times]
import winim/lean
import nim_wincap/[types as wctypes, dpi, capture]
import nim_winuia/[patterns as uiapat, snapshot as uiasnap]
import nim_mcp/[types as mcptypes, server]
import ./[audit, contours, failsafe, input, path_engine, pen_input, state, windows]

proc getIntOr(args: JsonNode, key: string, defaultVal: int): int {.gcsafe.} =
  if args != nil and args.hasKey(key) and args[key].kind == JInt: args[key].getInt()
  else: defaultVal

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

proc captureRegionLocked(st: AppState, args: JsonNode,
                         clickPos: Option[wctypes.Point] = none(wctypes.Point),
                         drawGridDefault: bool = false): tuple[img: McpContent, meta: JsonNode] {.gcsafe.} =
  st.ensureCaptureLocked()
  let explicitRegion = parseRegionArg(args)
  let region = resolveCaptureRegionLocked(st, args)

  let fmtStr = args.getStrOr("format", st.cfg.defaultFormat)
  let fmt = parseImageFormat(fmtStr)
  let quality = clamp(args.getIntOr("quality", st.cfg.defaultQuality), 1, 100)
  # When zooming into an explicit region, preserve native 1:1 pixels unless caller caps max_width.
  let hasMaxWidth = args != nil and args.hasKey("max_width") and args["max_width"].kind == JInt
  let maxWidth =
    if hasMaxWidth:
      max(16, args["max_width"].getInt())
    elif explicitRegion.isSome:
      max(16, int(region.width))
    else:
      max(160, st.cfg.defaultMaxWidth)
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

  var cap: CaptureResult
  {.gcsafe.}:
    # Serialized strictly under st.desktopLock; vp8enc uses a module-global scratch table.
    cap = st.capSession.captureAndEncode(
      region = region,
      maxWidth = maxWidth,
      format = fmt,
      quality = quality,
      annotate = ann
    )
  st.lastFrame = some(cap.frame)
  let b64 = encode(cap.encoded.data)
  let meta = %*{
    "width": cap.encoded.width,
    "height": cap.encoded.height,
    "format": $cap.encoded.format,
    "bytes": cap.encoded.data.len,
    "elapsed_ms": cap.elapsedMs,
    "dirty_rects": cap.dirtyRectCount,
    "scale": float64(cap.encoded.width) / float64(max(1'i32, region.width)),
    "region": {"left": region.left, "top": region.top, "right": region.right, "bottom": region.bottom}
  }
  (imageContent(b64, cap.encoded.mimeType), meta)

proc maybeSettleAndCaptureLocked(st: AppState, args: JsonNode,
                                 clickPos: Option[wctypes.Point],
                                 defaultReturnShot: bool): McpToolResult {.gcsafe.} =
  let returnShot = args.getBoolOr("return_screenshot", defaultReturnShot)
  if not returnShot:
    return okText($(%*{"ok": true}))
  let region = resolveCaptureRegionLocked(st, args)
  st.ensureCaptureLocked()
  let settle = st.capSession.waitForSettle(region = region, baseline = st.lastFrame, minWaitMs = 80, pollMs = 60, maxWaitMs = 700)
  let (img, meta) = captureRegionLocked(st, args, clickPos = clickPos)
  meta["screen_changed"] = %settle.diff.changed
  meta["settled"] = %settle.settled
  meta["max_tile_diff"] = %settle.diff.maxTileDiff
  okResult(@[textContent($meta), img])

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
    polys,
    button = btn,
    modifiers = mods,
    speedPxPerSec = speed,
    nocoalesce = nocoalesce,
    downSettleMs = downSettle,
    upSettleMs = upSettle,
    strokeGapMs = strokeGap,
    syncEvery = syncEvery,
    takeoverThresholdPx = takeoverPx,
    backend = backend,
    pressureStart = pStart,
    pressureEnd = pEnd,
    tiltX = tiltX,
    tiltY = tiltY,
    cancelCheck = cancelFn
  )

proc ensureLockedForegroundLocked(st: AppState) {.gcsafe.} =
  if st.lockedTarget.isSome:
    let hw = cast[HWND](st.lockedTarget.get().hwnd)
    if not ensureForeground(hw, allowSamePidModal = true):
      raise newException(CatchableError, "Failed to focus locked target window: " & st.lockedTarget.get().title)

proc registerScreenTools*(mcp: McpServer, st: AppState) =
  mcp.registerTool(
    "screenshot",
    "Capture a monitor, locked window, or exact physical region crop (1:1 native zoom when region is given) as JPEG (default), PNG, or WebP. draw_grid defaults to physical desktop pixel coordinates.",
    %*{
      "type": "object",
      "properties": {
        "format": {"type": "string", "enum": ["jpeg", "png", "webp_lossy", "webp_lossless"]},
        "quality": {"type": "integer", "minimum": 1, "maximum": 100},
        "max_width": {"type": "integer", "minimum": 16},
        "monitor": {"type": "integer", "minimum": 0},
        "region": {"type": "object", "properties": {"left": {"type": "number"}, "top": {"type": "number"}, "width": {"type": "number"}, "height": {"type": "number"}}},
        "draw_grid": {"type": "boolean"},
        "grid_mode": {"type": "string", "enum": ["physical", "normalized"], "default": "physical"},
        "grid_step": {"type": "integer", "minimum": 0}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      var img: McpContent
      var meta: JsonNode
      {.gcsafe.}:
        withLock st.desktopLock:
          (img, meta) = captureRegionLocked(st, args)
      st.audit.record("client", "screenshot", "ok", int((epochTime() - t0) * 1000.0), args)
      okResult(@[textContent($meta), img]),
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
    "sample_pixels",
    "Sample exact RGB and #RRGGBB colors at one or more physical desktop coordinates.",
    %*{
      "type": "object",
      "required": ["points"],
      "properties": {
        "points": {"type": "array", "items": {"type": "array", "items": {"type": "integer"}, "minItems": 2}}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ptsNode = args["points"]
      if ptsNode.kind != JArray or ptsNode.len == 0:
        return errorResult("'points' must be a non-empty array of [x, y] pairs.")
      var reqPts = newSeqOfCap[tuple[x, y: int32]](ptsNode.len)
      var minX = high(int32)
      var minY = high(int32)
      var maxX = low(int32)
      var maxY = low(int32)
      for item in ptsNode:
        if item.kind != JArray or item.len < 2:
          return errorResult("Each point must be [x, y].")
        let x = int32(item[0].getInt())
        let y = int32(item[1].getInt())
        reqPts.add((x, y))
        if x < minX: minX = x
        if y < minY: minY = y
        if x > maxX: maxX = x
        if y > maxY: maxY = y
      let region = wctypes.Rect(left: minX, top: minY, right: maxX + 1'i32, bottom: maxY + 1'i32)
      var outArr = newJArray()
      {.gcsafe.}:
        withLock st.desktopLock:
          st.ensureCaptureLocked()
          let frame = st.capSession.grabFrame(region = region)
          for p in reqPts:
            let lx = clamp(int(p.x - frame.origin.left), 0, frame.width - 1)
            let ly = clamp(int(p.y - frame.origin.top), 0, frame.height - 1)
            let off = (ly * frame.width + lx) * 4
            let b = frame.bgra[off]
            let g = frame.bgra[off + 1]
            let r = frame.bgra[off + 2]
            let hex = "#" & toHex(r, 2) & toHex(g, 2) & toHex(b, 2)
            outArr.add(%*{"x": p.x, "y": p.y, "r": r, "g": g, "b": b, "hex": hex})
      okText($(%*{"pixels": outArr})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "extract_contours",
    "Extract simplified vector contours (SVG `d` paths) from a screen region or monitor using Sobel/NMS edge detection ('edges') or dark-ink boundary thresholding ('threshold'). Feed svg_paths straight into draw_path.",
    %*{
      "type": "object",
      "properties": {
        "region": {"type": "object", "properties": {"left": {"type": "number"}, "top": {"type": "number"}, "width": {"type": "number"}, "height": {"type": "number"}}},
        "monitor": {"type": "integer", "minimum": 0},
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
      let t0 = epochTime()
      let mode = if args.getStrOr("mode", "edges").toLowerAscii() == "threshold": cmThreshold else: cmEdges
      let thr = args.getIntOr("threshold", 0)
      let invert = args.getBoolOr("invert", false)
      let minLen = max(3, args.getIntOr("min_len", 12))
      let eps = max(0.25, args.getFloatOr("epsilon", 1.5))
      let maxContours = max(1, args.getIntOr("max_contours", 120))
      let maxW = max(0, args.getIntOr("max_width", 0))
      let absCoords = args.getBoolOr("absolute_coords", true)
      let doBlur = args.getBoolOr("blur", true)
      let bridgeGap = max(0.0, args.getFloatOr("bridge_gap_px", 4.5))
      let skipBorders = args.getBoolOr("skip_borders", true)
      var res: ContourResult
      var region: wctypes.Rect
      {.gcsafe.}:
        withLock st.desktopLock:
          region = resolveCaptureRegionLocked(st, args)
          st.ensureCaptureLocked()
          let raw = st.capSession.grabFrame(region = region)
          let frame =
            if maxW > 0 and raw.width > maxW:
              let capRes = st.capSession.captureAndEncode(region = region, maxWidth = maxW, format = ifPng)
              capRes.frame
            else:
              raw
          res = extractContours(frame, mode = mode, threshold = thr, invert = invert,
                                minLen = minLen, epsilon = eps, maxContours = maxContours,
                                absoluteCoords = absCoords, blur = doBlur,
                                bridgeGapPx = bridgeGap, skipBorders = skipBorders)
      var pathsArr = newJArray()
      for p in res.svgPaths:
        pathsArr.add(%p)
      st.audit.record("client", "extract_contours", "ok", int((epochTime() - t0) * 1000.0), %*{"contours": res.svgPaths.len})
      okText($(%*{
        "mode": $mode,
        "threshold_used": res.thresholdUsed,
        "raw_edge_pixels": res.rawEdgePixels,
        "contour_count": res.svgPaths.len,
        "total_points": res.totalPoints,
        "absolute_coords": absCoords,
        "region": {"left": region.left, "top": region.top, "width": region.width, "height": region.height},
        "svg_paths": pathsArr
      })),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "click",
    "Move to physical desktop coordinates (x, y) and click with optional modifiers (shift/ctrl/alt/space) and hold_ms.",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "integer"},
        "y": {"type": "integer"},
        "button": {"type": "string", "enum": ["left", "right", "middle"]},
        "double_click": {"type": "boolean"},
        "modifiers": {"type": "array", "items": {"type": "string"}},
        "hold_ms": {"type": "integer", "minimum": 0},
        "return_screenshot": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = int32(args["x"].getInt())
      let y = int32(args["y"].getInt())
      let btn = args.getStrOr("button", "left")
      let dbl = args.getBoolOr("double_click", false)
      let mods = args.getStrArrOr("modifiers")
      let holdMs = max(0, args.getIntOr("hold_ms", 0))
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          clickAt(x, y, btn, dbl, modifiers = mods, holdMs = holdMs)
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x, y: y)), defaultReturnShot = true)
      st.audit.record("client", "click", "ok", int((epochTime() - t0) * 1000.0), args),
    annotations = some(McpToolAnnotations(destructiveHint: some(false))),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "move",
    "Move cursor to physical desktop coordinates (x, y).",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "integer"},
        "y": {"type": "integer"},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = int32(args["x"].getInt())
      let y = int32(args["y"].getInt())
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          moveCursor(x, y)
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x, y: y)), defaultReturnShot = false)
      st.audit.record("client", "move", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "drag",
    "Drag mouse from (x1, y1) to (x2, y2) with hold settle, SM_CXDRAG breakaway step, optional modifiers, and smooth interpolation. Do not pre-click the same pixel <500ms before dragging or Windows treats it as a double-click.",
    %*{
      "type": "object",
      "required": ["x1", "y1", "x2", "y2"],
      "properties": {
        "x1": {"type": "integer"},
        "y1": {"type": "integer"},
        "x2": {"type": "integer"},
        "y2": {"type": "integer"},
        "button": {"type": "string", "enum": ["left", "right", "middle"]},
        "modifiers": {"type": "array", "items": {"type": "string"}},
        "duration_ms": {"type": "integer", "minimum": 0},
        "steps": {"type": "integer", "minimum": 0},
        "hold_ms": {"type": "integer", "minimum": 0},
        "return_screenshot": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x1 = int32(args["x1"].getInt())
      let y1 = int32(args["y1"].getInt())
      let x2 = int32(args["x2"].getInt())
      let y2 = int32(args["y2"].getInt())
      let btn = args.getStrOr("button", "left")
      let mods = args.getStrArrOr("modifiers")
      let dur = args.getIntOr("duration_ms", 300)
      let steps = args.getIntOr("steps", 0)
      let holdMs = args.getIntOr("hold_ms", 60)
      var dr: DragResult
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          dr = dragBetweenDetailed(x1, y1, x2, y2, btn, steps = steps, durationMs = dur, holdMs = holdMs, modifiers = mods)
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x2, y: y2)), defaultReturnShot = true)
          if result.content.len > 0 and result.content[0].kind == mcText:
            var meta = parseJson(result.content[0].text)
            meta["drag"] = %*{
              "start_actual": [dr.startActual.x, dr.startActual.y],
              "end_actual": [dr.endActual.x, dr.endActual.y],
              "steps_sent": dr.stepsSent,
              "elapsed_ms": dr.elapsedMs,
              "max_sync_wait_ms": dr.maxSyncWaitMs
            }
            result.content[0] = textContent($meta)
      st.audit.record("client", "drag", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "draw_path",
    "Draw hair-accurate continuous curves and multi-stroke paths in one call. Accepts SVG path `d` strings or typed primitives (polyline, cubic_bezier, quad_bezier, catmull_rom, circle, ellipse, arc, rect). Supports viewbox->target_rect mapping, MOUSEEVENTF_MOVE_NOCOALESCE, curvature-aware pacing, modifiers, mid-stroke failsafe/takeover abort, and optional PT_PEN pressure/tilt injection.",
    %*{
      "type": "object",
      "required": ["strokes"],
      "properties": {
        "strokes": {"type": "array"},
        "viewbox": {"type": "object"},
        "target_rect": {"type": "object"},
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
        "region": {"type": "object"},
        "return_screenshot": {"type": "boolean", "default": true}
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
              "strokes_drawn": sr.strokesDrawn,
              "points_sent": sr.pointsSent,
              "elapsed_ms": sr.elapsedMs,
              "max_sync_wait_ms": sr.maxSyncWaitMs,
              "end_actual": [sr.endActual.x, sr.endActual.y],
              "aborted_reason": sr.abortedReason,
              "backend_used": sr.backendUsed
            }
            result.content[0] = textContent($meta)
      st.audit.record("client", "draw_path", if sr.abortedReason.len == 0: "ok" else: "aborted",
                      int((epochTime() - t0) * 1000.0), %*{"strokes": sr.strokesDrawn, "points": sr.pointsSent, "backend": sr.backendUsed}),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "scroll",
    "Scroll vertically/horizontally at (x, y) with optional modifiers (e.g. ctrl for zoom, shift for horizontal pan).",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "integer"},
        "y": {"type": "integer"},
        "delta_y": {"type": "integer"},
        "delta_x": {"type": "integer"},
        "modifiers": {"type": "array", "items": {"type": "string"}},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = int32(args["x"].getInt())
      let y = int32(args["y"].getInt())
      let dy = int32(args.getIntOr("delta_y", 0))
      let dx = int32(args.getIntOr("delta_x", 0))
      let mods = args.getStrArrOr("modifiers")
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          scrollAt(x, y, dy, dx, modifiers = mods)
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false)
      st.audit.record("client", "scroll", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "type_text",
    "Type Unicode text into the currently focused control (verifies locked window foreground first).",
    %*{
      "type": "object",
      "required": ["text"],
      "properties": {
        "text": {"type": "string"},
        "delay_ms": {"type": "integer"},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let text = args["text"].getStr()
      let delayMs = args.getIntOr("delay_ms", 0)
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          typeUnicodeText(text, delayMs)
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false)
      st.audit.record("client", "type_text", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "click_and_type",
    "Click (x, y), verify locked window foreground focus, type text, and optionally press Enter.",
    %*{
      "type": "object",
      "required": ["x", "y", "text"],
      "properties": {
        "x": {"type": "integer"},
        "y": {"type": "integer"},
        "text": {"type": "string"},
        "press_enter": {"type": "boolean", "default": false},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = int32(args["x"].getInt())
      let y = int32(args["y"].getInt())
      let text = args["text"].getStr()
      let doEnter = args.getBoolOr("press_enter", false)
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          clickAt(x, y, "left", false)
          sleep(40)
          ensureLockedForegroundLocked(st)
          typeUnicodeText(text, 0)
          if doEnter:
            pressChord("enter")
          result = maybeSettleAndCaptureLocked(st, args, some(wctypes.Point(x: x, y: y)), defaultReturnShot = false)
      st.audit.record("client", "click_and_type", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "press_key",
    "Send a key or chord (e.g. 'enter', 'ctrl+s', 'alt+tab', 'ctrl+shift+p').",
    %*{
      "type": "object",
      "required": ["key"],
      "properties": {
        "key": {"type": "string"},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let key = args["key"].getStr()
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          pressChord(key)
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false)
      st.audit.record("client", "press_key", "ok", int((epochTime() - t0) * 1000.0), args),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "wait",
    "Sleep briefly (capped at 10000 ms) and optionally capture a screenshot.",
    %*{
      "type": "object",
      "properties": {
        "ms": {"type": "integer", "minimum": 0, "maximum": 10000},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ms = clamp(args.getIntOr("ms", 300), 0, 10000)
      sleep(ms)
      {.gcsafe.}:
        withLock st.desktopLock:
          result = maybeSettleAndCaptureLocked(st, args, none(wctypes.Point), defaultReturnShot = false),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "run_actions",
    "Execute a batch of actions (click, move, drag, draw_path, scroll, mouse_down, mouse_up, key_down, key_up, type, key, wait, clipboard_set, uia_invoke) in one round-trip with automatic release of any held buttons/keys on exit or error.",
    %*{
      "type": "object",
      "required": ["actions"],
      "properties": {
        "actions": {"type": "array", "items": {"type": "object"}},
        "region": {"type": "object"},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let actions = args["actions"]
      if actions.kind != JArray:
        return errorResult("'actions' must be an array.")
      var executed = 0
      {.gcsafe.}:
        withLock st.desktopLock:
          var held = HeldInputState()
          defer: held.releaseAll()
          for step in actions:
            if ctx.isCancelled():
              return errorResult("Batch cancelled after " & $executed & " actions.")
            st.failsafe.checkAndGuard()
            let op = step.getStrOr("op").toLowerAscii()
            case op
            of "click":
              ensureLockedForegroundLocked(st)
              clickAt(int32(step["x"].getInt()), int32(step["y"].getInt()),
                      step.getStrOr("button", "left"), step.getBoolOr("double_click", false),
                      modifiers = step.getStrArrOr("modifiers"), holdMs = max(0, step.getIntOr("hold_ms", 0)))
            of "move":
              moveCursor(int32(step["x"].getInt()), int32(step["y"].getInt()))
            of "drag":
              ensureLockedForegroundLocked(st)
              discard dragBetweenDetailed(int32(step["x1"].getInt()), int32(step["y1"].getInt()),
                                          int32(step["x2"].getInt()), int32(step["y2"].getInt()),
                                          step.getStrOr("button", "left"),
                                          steps = step.getIntOr("steps", 0),
                                          durationMs = step.getIntOr("duration_ms", 300),
                                          holdMs = step.getIntOr("hold_ms", 60),
                                          modifiers = step.getStrArrOr("modifiers"))
            of "draw_path":
              ensureLockedForegroundLocked(st)
              let sr = execDrawPathNodeLocked(st, ctx, step)
              if sr.abortedReason.len > 0:
                return errorResult("draw_path aborted after " & $executed & " actions: " & sr.abortedReason)
            of "scroll":
              ensureLockedForegroundLocked(st)
              scrollAt(int32(step["x"].getInt()), int32(step["y"].getInt()),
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
              typeUnicodeText(step["text"].getStr(), step.getIntOr("delay_ms", 0))
            of "key":
              ensureLockedForegroundLocked(st)
              pressChord(step["key"].getStr())
            of "wait":
              sleep(clamp(step.getIntOr("ms", 100), 0, 10000))
            of "clipboard_set":
              clipboardSetText(step["text"].getStr())
            of "uia_invoke":
              let refId = step["ref"].getInt()
              withLock st.uiaLock:
                let el = st.snapshotStore.resolveRef(refId)
                discard el.invoke()
            else:
              return errorResult("Unknown batch op: " & op)
            inc executed
          if args.getBoolOr("return_screenshot", false):
            let (img, meta) = captureRegionLocked(st, args)
            meta["executed"] = %executed
            result = okResult(@[textContent($meta), img])
          else:
            result = okText($(%*{"ok": true, "executed": executed}))
      st.audit.record("client", "run_actions", "ok", int((epochTime() - t0) * 1000.0), %*{"count": executed}),
    requiredScopes = ["input"]
  )
