## MCP tool wrappers over nim-winuia (cached lazy snapshots, incremental diffs,
## pixel-exact uia_click_ref, verified patterns, modals, and universal failsafe/privacy guards).

import std/[json, locks, math, options, strutils, times]
import winim/lean
import winim/inc/uiautomation
import nim_winuia/[types as uiatypes, com as uiacom, patterns as uiapat,
                   snapshot as uiasnap, events as uiaev, modal as uiamodal]
import nim_mcp/[types as mcptypes, server]
import ./[audit, failsafe, input, state, windows]

proc getIntOr(args: JsonNode, key: string, defaultVal: int): int {.gcsafe.} =
  if args != nil and args.hasKey(key):
    case args[key].kind
    of JInt: return args[key].getInt()
    of JFloat: return int(round(args[key].getFloat()))
    else: discard
  defaultVal

proc getBoolOr(args: JsonNode, key: string, defaultVal: bool): bool {.gcsafe.} =
  if args != nil and args.hasKey(key) and args[key].kind == JBool: args[key].getBool()
  else: defaultVal

proc getStrOr(args: JsonNode, key: string, defaultVal: string = ""): string {.gcsafe.} =
  if args != nil and args.hasKey(key) and args[key].kind == JString: args[key].getStr()
  else: defaultVal

proc ensureNotPrivateUia(st: AppState) {.gcsafe.} =
  let blocked = checkPrivacyBlock(st.cfg.privateApps)
  if blocked.len > 0:
    raise newException(CatchableError, "Blocked by privacy rule while '" & blocked & "' is foreground.")

proc targetHwndForUia(st: AppState, args: JsonNode): HWND {.gcsafe.} =
  if args.hasKey("hwnd") and args["hwnd"].kind == JInt and args["hwnd"].getBiggestInt() != 0:
    return cast[HWND](args["hwnd"].getBiggestInt())
  {.gcsafe.}:
    withLock st.desktopLock:
      if st.lockedTarget.isSome:
        return cast[HWND](st.lockedTarget.get().hwnd)
  GetForegroundWindow()

proc resolveEl(st: AppState, args: JsonNode): uiacom.ComPtr[IUIAutomationElement] {.gcsafe.} =
  let refId = args["ref"].getInt()
  let sid = if args.hasKey("snapshot_id") and args["snapshot_id"].kind == JInt: uint64(args["snapshot_id"].getBiggestInt()) else: 0'u64
  {.gcsafe.}:
    withLock st.uiaLock:
      result = st.snapshotStore.resolveRef(refId, sid)

proc registerUiaTools*(mcp: McpServer, st: AppState) =
  mcp.registerTool(
    "uia_snapshot",
    "Capture a compact Playwright-style UIA snapshot ([1] button \"Save\" [state]) with cached integer refs. Set diff=true to return only +added/-removed/~changed deltas against the previous snapshot for that window.",
    %*{
      "type": "object",
      "properties": {
        "hwnd": {"type": "integer"},
        "max_depth": {"type": "integer", "minimum": 1, "maximum": 30},
        "max_nodes": {"type": "integer", "minimum": 1, "maximum": 2000},
        "include_static_text": {"type": "boolean"},
        "include_empty_interactive": {"type": "boolean"},
        "prune_offscreen": {"type": "boolean"},
        "diff": {"type": "boolean", "default": false},
        "verbose": {"type": "boolean", "default": false}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateUia(st)
      let t0 = epochTime()
      let hw = targetHwndForUia(st, args)
      if hw == 0:
        return errorResult("No target window handle available.")
      var opts = defaultSnapshotOptions()
      opts.maxDepth = args.getIntOr("max_depth", opts.maxDepth)
      opts.maxNodes = args.getIntOr("max_nodes", opts.maxNodes)
      opts.includeStaticText = args.getBoolOr("include_static_text", false)
      opts.includeEmptyInteractive = args.getBoolOr("include_empty_interactive", false)
      opts.pruneOffscreen = args.getBoolOr("prune_offscreen", true)
      opts.verbose = args.getBoolOr("verbose", false)
      let wantDiff = args.getBoolOr("diff", false)
      var text = ""
      {.gcsafe.}:
        withLock st.uiaLock:
          let prevOpt = if wantDiff: st.snapshotStore.previousForHwnd(cast[int64](hw)) else: none(uiasnap.Snapshot)
          let c = st.ensureUiaLocked()
          var snap = c.snapshotWindow(hw, opts)
          discard st.snapshotStore.save(snap)
          if wantDiff and prevOpt.isSome:
            text = formatSnapshotDiff(prevOpt.get(), snap, opts)
          else:
            text = formatSnapshot(snap, opts)
      st.audit.record(ctx.clientLabel, "uia_snapshot", "ok", int((epochTime() - t0) * 1000.0), args)
      okText(text),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "uia_click_ref",
    "Click the exact physical screen center (or offset) of a cached UIA ref. Works on Electron/web/custom controls where InvokePattern fails — zero VLM coordinate drift.",
    %*{
      "type": "object",
      "required": ["ref"],
      "properties": {
        "ref": {"type": "integer"},
        "snapshot_id": {"type": "integer"},
        "offset_x": {"type": "integer", "default": 0},
        "offset_y": {"type": "integer", "default": 0},
        "button": {"type": "string", "enum": ["left", "right", "middle"], "default": "left"},
        "double_click": {"type": "boolean", "default": false},
        "modifiers": {"type": "array", "items": {"type": "string"}}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let refId = args["ref"].getInt()
      let sid = if args.hasKey("snapshot_id") and args["snapshot_id"].kind == JInt: uint64(args["snapshot_id"].getBiggestInt()) else: 0'u64
      let ox = int32(args.getIntOr("offset_x", 0))
      let oy = int32(args.getIntOr("offset_y", 0))
      let btn = args.getStrOr("button", "left")
      let dbl = args.getBoolOr("double_click", false)
      var mods: seq[string] = @[]
      if args.hasKey("modifiers") and args["modifiers"].kind == JArray:
        for m in args["modifiers"]:
          if m.kind == JString and m.getStr().len > 0:
            mods.add(m.getStr())

      var nodeInfo: uiasnap.SnapshotNode
      var el: uiacom.ComPtr[IUIAutomationElement]
      {.gcsafe.}:
        withLock st.uiaLock:
          el = st.snapshotStore.resolveRef(refId, sid)
          nodeInfo = st.snapshotStore.resolveRefNode(refId, sid)
      let ptOpt = el.resolveClickPoint(nodeInfo.rect)
      if ptOpt.isNone:
        return errorResult("Could not determine physical click point for ref " & $refId)
      let cx = ptOpt.get().x + ox
      let cy = ptOpt.get().y + oy
      {.gcsafe.}:
        withLock st.desktopLock:
          st.failsafe.checkAndGuard()
          clickAt(cx, cy, btn, dbl, modifiers = mods)
      st.audit.record(ctx.clientLabel, "uia_click_ref", "ok", 0, %*{"ref": refId, "x": cx, "y": cy})
      okText($(%*{"clicked": true, "ref": refId, "x": cx, "y": cy})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_invoke",
    "Invoke a UIA element by ref id (buttons, menu items, links).",
    %*{
      "type": "object",
      "required": ["ref"],
      "properties": {"ref": {"type": "integer"}, "snapshot_id": {"type": "integer"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let el = resolveEl(st, args)
      let res = el.invoke()
      st.audit.record(ctx.clientLabel, "uia_invoke", "ok", 0, args)
      okText($(%*{"invoked": res.invoked, "element_gone": res.elementGone})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_toggle",
    "Toggle a checkbox/toggle control by ref id (optionally targeting 'on' or 'off').",
    %*{
      "type": "object",
      "required": ["ref"],
      "properties": {"ref": {"type": "integer"}, "snapshot_id": {"type": "integer"}, "target": {"type": "string", "enum": ["on", "off"]}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let el = resolveEl(st, args)
      let target = args.getStrOr("target").toLowerAscii()
      let res =
        case target
        of "on": el.setToggle(tsOn)
        of "off": el.setToggle(tsOff)
        else: el.toggle()
      st.audit.record(ctx.clientLabel, "uia_toggle", "ok", 0, args)
      okText($(%*{"previous": $res.previous, "current": $res.current, "changed": res.changed, "element_gone": res.elementGone})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_set_value",
    "Set text value on a UIA ValuePattern control by ref id (password fields are redacted).",
    %*{
      "type": "object",
      "required": ["ref", "value"],
      "properties": {"ref": {"type": "integer"}, "snapshot_id": {"type": "integer"}, "value": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let el = resolveEl(st, args)
      let res = el.setValue(args["value"].getStr())
      st.audit.record(ctx.clientLabel, "uia_set_value", "ok", 0, args)
      okText($(%*{"previous": res.previous, "current": res.current, "matches": res.matches, "redacted": res.redacted})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_select",
    "Select a list/radio/tab item by ref id.",
    %*{
      "type": "object",
      "required": ["ref"],
      "properties": {"ref": {"type": "integer"}, "snapshot_id": {"type": "integer"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let el = resolveEl(st, args)
      let res = el.selectItem()
      st.audit.record(ctx.clientLabel, "uia_select", "ok", 0, args)
      okText($(%*{"was_selected": res.wasSelected, "is_selected": res.isSelected, "element_gone": res.elementGone})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_expand",
    "Expand or collapse a combobox/tree item/menu by ref id.",
    %*{
      "type": "object",
      "required": ["ref"],
      "properties": {"ref": {"type": "integer"}, "snapshot_id": {"type": "integer"}, "state": {"type": "string", "enum": ["expand", "collapse"]}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let el = resolveEl(st, args)
      let mode = args.getStrOr("state", "expand").toLowerAscii()
      let res = if mode == "collapse": el.collapse() else: el.expand()
      st.audit.record(ctx.clientLabel, "uia_expand", "ok", 0, args)
      okText($(%*{"previous": $res.previous, "current": $res.current, "changed": res.changed})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_scroll",
    "Scroll a UIA ScrollPattern container by percent or ScrollItem into view.",
    %*{
      "type": "object",
      "required": ["ref"],
      "properties": {
        "ref": {"type": "integer"}, "snapshot_id": {"type": "integer"},
        "vertical_percent": {"type": "number"}, "horizontal_percent": {"type": "number"},
        "into_view": {"type": "boolean"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let el = resolveEl(st, args)
      if args.getBoolOr("into_view", false):
        el.scrollIntoView()
        st.audit.record(ctx.clientLabel, "uia_scroll", "ok", 0, args)
        return okText($(%*{"ok": true, "into_view": true}))
      let vp = if args.hasKey("vertical_percent") and args["vertical_percent"].kind in {JFloat, JInt}: some(args["vertical_percent"].getFloat()) else: none(float64)
      let hp = if args.hasKey("horizontal_percent") and args["horizontal_percent"].kind in {JFloat, JInt}: some(args["horizontal_percent"].getFloat()) else: none(float64)
      let info = el.setScrollPercent(hp, vp)
      st.audit.record(ctx.clientLabel, "uia_scroll", "ok", 0, args)
      okText($(%*{"horizontal_percent": info.horizontalPercent, "vertical_percent": info.verticalPercent})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_read_text",
    "Read text from a UIA TextPattern element (no OCR needed; password elements refused).",
    %*{
      "type": "object",
      "required": ["ref"],
      "properties": {"ref": {"type": "integer"}, "snapshot_id": {"type": "integer"}, "max_chars": {"type": "integer"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivateUia(st)
      let el = resolveEl(st, args)
      let res = el.readText(args.getIntOr("max_chars", 8192))
      okText($(%*{"text": res.text, "truncated": res.truncated})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "uia_wait_window",
    "Wait for a UIA WindowOpened event matching optional title substring or class name.",
    %*{
      "type": "object",
      "properties": {
        "title_contains": {"type": "string"}, "class_name": {"type": "string"},
        "pid": {"type": "integer"}, "timeout_ms": {"type": "integer"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let title = args.getStrOr("title_contains")
      let cls = args.getStrOr("class_name")
      let pid = int32(args.getIntOr("pid", 0))
      let timeoutMs = args.getIntOr("timeout_ms", 5000)
      var evOpt: Option[UiaEvent]
      {.gcsafe.}:
        withLock st.uiaLock:
          let c = st.ensureUiaLocked()
          evOpt = c.waitForWindowOpened(title, cls, pid, timeoutMs)
      if evOpt.isNone:
        return okText($(%*{"found": false}))
      let e = evOpt.get()
      okText($(%*{"found": true, "hwnd": e.hwnd, "pid": e.pid, "title": e.name, "class_name": e.className})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "uia_detect_modals",
    "Detect blocking modal dialogs or popups for a window handle.",
    %*{"type": "object", "properties": {"hwnd": {"type": "integer"}, "pid": {"type": "integer"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let hw = targetHwndForUia(st, args)
      let pid = int32(args.getIntOr("pid", 0))
      var arr = newJArray()
      {.gcsafe.}:
        withLock st.uiaLock:
          let c = st.ensureUiaLocked()
          for m in c.detectModals(hw, pid):
            var btns = newJArray()
            for b in m.buttons:
              btns.add(%b.name)
            arr.add(%*{
              "hwnd": m.hwnd, "pid": m.pid, "title": m.title, "class_name": m.className,
              "source": $m.source, "message_text": m.messageText, "buttons": btns
            })
      okText($(%*{"modals": arr})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "uia_dismiss_modal",
    "Click a matching button on a detected modal dialog for a window handle.",
    %*{
      "type": "object",
      "required": ["button"],
      "properties": {"hwnd": {"type": "integer"}, "pid": {"type": "integer"}, "button": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let hw = targetHwndForUia(st, args)
      let pid = int32(args.getIntOr("pid", 0))
      let btn = args["button"].getStr()
      {.gcsafe.}:
        withLock st.uiaLock:
          let c = st.ensureUiaLocked()
          let modals = c.detectModals(hw, pid)
          if modals.len == 0:
            return errorResult("No modal dialog detected.")
          let res = modals[0].dismissModalButton(btn)
          st.audit.record(ctx.clientLabel, "uia_dismiss_modal", "ok", 0, args)
          return okText($(%*{"invoked": res.invoked, "element_gone": res.elementGone, "dialog_title": modals[0].title})),
    requiredScopes = ["input"]
  )
