## Screen capture, mouse/keyboard input, wait, and run_actions batch tools.
## Fixes Python v1 flaws: DXGI dirty rects, non-occluding msBracket click markers,
## click_and_type foreground verification, and default JPEG q=78 fast capture.

import std/[base64, json, locks, options, os, strutils, times]
import winim/lean
import nim_wincap/[types as wctypes, dpi, capture]
import nim_winuia/[patterns as uiapat, snapshot as uiasnap]
import nim_mcp/[types as mcptypes, server]
import ./[audit, failsafe, input, state, windows]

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

proc captureRegionLocked(st: AppState, args: JsonNode,
                         clickPos: Option[wctypes.Point] = none(wctypes.Point),
                         drawGridDefault: bool = false): tuple[img: McpContent, meta: JsonNode] {.gcsafe.} =
  st.ensureCaptureLocked()
  let region =
    if st.lockedTarget.isSome:
      let r = getWindowRectPhysical(cast[HWND](st.lockedTarget.get().hwnd))
      if not r.isEmpty: r else: primaryMonitor().rect
    else:
      primaryMonitor().rect

  let fmtStr = args.getStrOr("format", st.cfg.defaultFormat)
  let fmt = parseImageFormat(fmtStr)
  let quality = clamp(args.getIntOr("quality", st.cfg.defaultQuality), 1, 100)
  let maxWidth = max(160, args.getIntOr("max_width", st.cfg.defaultMaxWidth))
  let drawGrid = args.getBoolOr("draw_grid", drawGridDefault)

  var ann = defaultAnnotateOptions()
  ann.drawGrid = drawGrid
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
    "region": {"left": region.left, "top": region.top, "right": region.right, "bottom": region.bottom}
  }
  (imageContent(b64, cap.encoded.mimeType), meta)

proc maybeSettleAndCaptureLocked(st: AppState, args: JsonNode,
                                 clickPos: Option[wctypes.Point],
                                 defaultReturnShot: bool): McpToolResult {.gcsafe.} =
  let returnShot = args.getBoolOr("return_screenshot", defaultReturnShot)
  if not returnShot:
    return okText($(%*{"ok": true}))
  let region =
    if st.lockedTarget.isSome:
      let r = getWindowRectPhysical(cast[HWND](st.lockedTarget.get().hwnd))
      if not r.isEmpty: r else: primaryMonitor().rect
    else:
      primaryMonitor().rect
  st.ensureCaptureLocked()
  let settle = st.capSession.waitForSettle(region = region, baseline = st.lastFrame, minWaitMs = 80, pollMs = 60, maxWaitMs = 700)
  let (img, meta) = captureRegionLocked(st, args, clickPos = clickPos)
  meta["screen_changed"] = %settle.diff.changed
  meta["settled"] = %settle.settled
  meta["max_tile_diff"] = %settle.diff.maxTileDiff
  okResult(@[textContent($meta), img])

proc ensureLockedForegroundLocked(st: AppState) {.gcsafe.} =
  if st.lockedTarget.isSome:
    let hw = cast[HWND](st.lockedTarget.get().hwnd)
    if not ensureForeground(hw, allowSamePidModal = true):
      raise newException(CatchableError, "Failed to focus locked target window: " & st.lockedTarget.get().title)

proc registerScreenTools*(mcp: McpServer, st: AppState) =
  mcp.registerTool(
    "screenshot",
    "Capture the active monitor or locked target window as JPEG (default), PNG, or WebP.",
    %*{
      "type": "object",
      "properties": {
        "format": {"type": "string", "enum": ["jpeg", "png", "webp_lossy", "webp_lossless"]},
        "quality": {"type": "integer", "minimum": 1, "maximum": 100},
        "max_width": {"type": "integer", "minimum": 160},
        "draw_grid": {"type": "boolean"}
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
    "click",
    "Move to physical desktop coordinates (x, y) and click. Uses non-occluding hollow bracket markers when return_screenshot is true.",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "integer"},
        "y": {"type": "integer"},
        "button": {"type": "string", "enum": ["left", "right", "middle"]},
        "double_click": {"type": "boolean"},
        "return_screenshot": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = int32(args["x"].getInt())
      let y = int32(args["y"].getInt())
      let btn = args.getStrOr("button", "left")
      let dbl = args.getBoolOr("double_click", false)
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          clickAt(x, y, btn, dbl)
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
    "Drag mouse from (x1, y1) to (x2, y2) with hold settle, SM_CXDRAG breakaway step, and smooth interpolation. Do not pre-click the same pixel <500ms before dragging or Windows treats it as a double-click.",
    %*{
      "type": "object",
      "required": ["x1", "y1", "x2", "y2"],
      "properties": {
        "x1": {"type": "integer"},
        "y1": {"type": "integer"},
        "x2": {"type": "integer"},
        "y2": {"type": "integer"},
        "button": {"type": "string", "enum": ["left", "right", "middle"]},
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
      let dur = args.getIntOr("duration_ms", 300)
      let steps = args.getIntOr("steps", 0)
      let holdMs = args.getIntOr("hold_ms", 60)
      var dr: DragResult
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          dr = dragBetweenDetailed(x1, y1, x2, y2, btn, steps = steps, durationMs = dur, holdMs = holdMs)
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
    "scroll",
    "Scroll vertically/horizontally at (x, y).",
    %*{
      "type": "object",
      "required": ["x", "y"],
      "properties": {
        "x": {"type": "integer"},
        "y": {"type": "integer"},
        "delta_y": {"type": "integer"},
        "delta_x": {"type": "integer"},
        "return_screenshot": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let t0 = epochTime()
      let x = int32(args["x"].getInt())
      let y = int32(args["y"].getInt())
      let dy = int32(args.getIntOr("delta_y", 0))
      let dx = int32(args.getIntOr("delta_x", 0))
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          ensureLockedForegroundLocked(st)
          scrollAt(x, y, dy, dx)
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
    "Execute a batch of actions (click, move, type, key, wait, clipboard_set, uia_invoke) in one round-trip with optional single screenshot at the end.",
    %*{
      "type": "object",
      "required": ["actions"],
      "properties": {
        "actions": {"type": "array", "items": {"type": "object"}},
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
          for step in actions:
            if ctx.isCancelled():
              return errorResult("Batch cancelled after " & $executed & " actions.")
            st.failsafe.checkAndGuard()
            let op = step.getStrOr("op").toLowerAscii()
            case op
            of "click":
              ensureLockedForegroundLocked(st)
              clickAt(int32(step["x"].getInt()), int32(step["y"].getInt()), step.getStrOr("button", "left"), step.getBoolOr("double_click", false))
            of "move":
              moveCursor(int32(step["x"].getInt()), int32(step["y"].getInt()))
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
  discard getFloatOr(nil, "", 0.0)
