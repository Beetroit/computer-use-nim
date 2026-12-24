## Clipboard, window lifecycle, lock-target (same-PID modal aware), hotkeys, status, and failsafe reset tools.

import std/[json, locks, options, tables]
import winim/lean
import nim_mcp/[types as mcptypes, server]
import nim_wincap/[types as wctypes, encode_webp]
import ./[audit, failsafe, hotkeys, input, shake_detector, state, system_actions, windows]

proc winToJson(w: WindowSummary): JsonNode =
  %*{
    "hwnd": w.hwnd,
    "pid": w.pid,
    "title": w.title,
    "class_name": w.className,
    "minimized": w.minimized,
    "maximized": w.maximized,
    "rect": {"left": w.rect.left, "top": w.rect.top, "right": w.rect.right, "bottom": w.rect.bottom}
  }

proc ensureNotPrivate(st: AppState) {.gcsafe.} =
  let blocked = checkPrivacyBlock(st.cfg.privateApps)
  if blocked.len > 0:
    raise newException(CatchableError, "Blocked by privacy rule while '" & blocked & "' is foreground.")

proc registerWindowTools*(mcp: McpServer, st: AppState, pm: PowerManager) =
  mcp.registerTool(
    "clipboard_get",
    "Read Unicode text currently on the Windows clipboard.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      ensureNotPrivate(st)
      let txt = clipboardGetText()
      st.audit.record(ctx.clientLabel, "clipboard_get", "ok", 0, args)
      okText($(%*{"text": txt})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "clipboard_set",
    "Write Unicode text to the Windows clipboard.",
    %*{
      "type": "object",
      "required": ["text"],
      "properties": {"text": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let txt = args["text"].getStr()
      clipboardSetText(txt)
      st.audit.record(ctx.clientLabel, "clipboard_set", "ok", 0, args)
      okText($(%*{"ok": true, "length": txt.len})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "list_windows",
    "List visible top-level windows with HWND, PID, title, class name, and physical DWM bounds.",
    %*{
      "type": "object",
      "properties": {"filter": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let filter = if args.hasKey("filter") and args["filter"].kind == JString: args["filter"].getStr() else: ""
      var arr = newJArray()
      for w in listVisibleWindows(filter):
        arr.add(winToJson(w))
      okText($(%*{"windows": arr})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "list_monitors",
    "List physical display monitors with 1-based index, primary flag, device name, and physical pixel bounds.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      var arr = newJArray()
      {.gcsafe.}:
        for m in getMonitorsPhysical():
          arr.add(%*{
            "index": m.index,
            "is_primary": m.isPrimary,
            "device_name": m.deviceName,
            "rect": {
              "left": m.rect.left, "top": m.rect.top,
              "right": m.rect.right, "bottom": m.rect.bottom,
              "width": m.rect.width, "height": m.rect.height
            }
          })
      okText($(%*{"monitors": arr})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "get_active_window",
    "Return metadata (hwnd, pid, title, class_name, bounds) for the current foreground window without enumerating all windows.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let active = getActiveWindowSummary()
      if active.isNone:
        return okText($(%*{"active": false, "window": newJNull()}))
      okText($(%*{"active": true, "window": winToJson(active.get())})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "focus_window",
    "Bring a window to the foreground by hwnd or title substring (uses AttachThreadInput, Alt-unlock, and Z-order fallbacks).",
    %*{
      "type": "object",
      "properties": {"hwnd": {"type": "integer"}, "title": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let hw = if args.hasKey("hwnd") and args["hwnd"].kind == JInt: args["hwnd"].getBiggestInt() else: 0'i64
      let title = if args.hasKey("title") and args["title"].kind == JString: args["title"].getStr() else: ""
      let found = findWindowByFilter(title, hw)
      if found.isNone:
        return errorResult("Window not found.")
      let fr = ensureForegroundDetailed(cast[HWND](found.get().hwnd))
      st.audit.record(ctx.clientLabel, "focus_window", if fr.focused: "ok" else: "error", 0, args)
      okText($(%*{"focused": fr.focused, "strategy": fr.strategy, "window": winToJson(found.get())})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "move_window",
    "Move a window to a target monitor (0 = primary, 1+ = list_monitors index) or explicit physical coordinates, optionally maximizing and focusing it.",
    %*{
      "type": "object",
      "properties": {
        "hwnd": {"type": "integer"}, "title": {"type": "string"},
        "monitor": {"type": "integer", "minimum": 0},
        "x": {"type": "integer"}, "y": {"type": "integer"},
        "width": {"type": "integer", "minimum": 100}, "height": {"type": "integer", "minimum": 100},
        "maximize": {"type": "boolean", "default": false},
        "focus": {"type": "boolean", "default": true}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let hw = if args.hasKey("hwnd") and args["hwnd"].kind == JInt: args["hwnd"].getBiggestInt() else: 0'i64
      let title = if args.hasKey("title") and args["title"].kind == JString: args["title"].getStr() else: ""
      let found = findWindowByFilter(title, hw)
      if found.isNone:
        return errorResult("Window not found.")
      let targetHwnd = cast[HWND](found.get().hwnd)
      let maximize = args.hasKey("maximize") and args["maximize"].kind == JBool and args["maximize"].getBool()
      let focus = not (args.hasKey("focus") and args["focus"].kind == JBool and not args["focus"].getBool())
      if args.hasKey("x") and args.hasKey("y") and args["x"].kind == JInt and args["y"].kind == JInt:
        let cur = found.get().rect
        let x = int32(args["x"].getInt())
        let y = int32(args["y"].getInt())
        let w = if args.hasKey("width") and args["width"].kind == JInt: int32(args["width"].getInt()) else: cur.width
        let h = if args.hasKey("height") and args["height"].kind == JInt: int32(args["height"].getInt()) else: cur.height
        let res = moveWindowToRect(targetHwnd, x, y, w, h, focus)
        if maximize:
          discard controlWindow(targetHwnd, "maximize")
        st.audit.record(ctx.clientLabel, "move_window", if res.moved: "ok" else: "error", 0, args)
        return okText($(%*{
          "moved": res.moved, "focused": res.focusResult.focused, "strategy": res.focusResult.strategy,
          "hwnd": found.get().hwnd,
          "rect": {"left": res.rect.left, "top": res.rect.top, "right": res.rect.right, "bottom": res.rect.bottom}
        }))
      let monIdx = if args.hasKey("monitor") and args["monitor"].kind == JInt: args["monitor"].getInt() else: 0
      {.gcsafe.}:
        let res = moveWindowToMonitor(targetHwnd, monIdx, maximize, focus)
        st.audit.record(ctx.clientLabel, "move_window", if res.moved: "ok" else: "error", 0, args)
        return okText($(%*{
          "moved": res.moved, "focused": res.focusResult.focused, "strategy": res.focusResult.strategy,
          "hwnd": found.get().hwnd,
          "monitor": {"index": res.monitor.index, "is_primary": res.monitor.isPrimary, "device_name": res.monitor.deviceName},
          "rect": {"left": res.rect.left, "top": res.rect.top, "right": res.rect.right, "bottom": res.rect.bottom}
        })),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "launch_app",
    "Launch an application, file, or URL via ShellExecuteW (blocks UNC paths unless --allow-unc-paths).",
    %*{
      "type": "object",
      "required": ["target"],
      "properties": {"target": {"type": "string"}, "args": {"type": "string"}, "cwd": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let target = args["target"].getStr()
      let cmdArgs = if args.hasKey("args") and args["args"].kind == JString: args["args"].getStr() else: ""
      let cwd = if args.hasKey("cwd") and args["cwd"].kind == JString: args["cwd"].getStr() else: ""
      let ok = launchApp(target, cmdArgs, cwd, allowUncPaths = st.cfg.allowUncPaths)
      st.audit.record(ctx.clientLabel, "launch_app", if ok: "ok" else: "error", 0, args)
      okText($(%*{"launched": ok, "target": target})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "wait_for_window",
    "Poll until a visible window matching title substring appears (or timeout/cancel).",
    %*{
      "type": "object",
      "required": ["title"],
      "properties": {"title": {"type": "string"}, "timeout_ms": {"type": "integer", "minimum": 100, "maximum": 60000}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let title = args["title"].getStr()
      let timeoutMs = if args.hasKey("timeout_ms") and args["timeout_ms"].kind == JInt: args["timeout_ms"].getInt() else: 5000
      let cancelFn: WindowCancelCheck = proc(): bool {.gcsafe.} =
        ctx.isCancelled() or st.failsafe.isTripped
      let found = waitForWindow(title, timeoutMs, cancelCheck = cancelFn)
      if found.isNone:
        return okText($(%*{"found": false, "cancelled": cancelFn()}))
      okText($(%*{"found": true, "window": winToJson(found.get())})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "window_control",
    "Control window state: maximize, minimize, restore, or close. Optional monitor moves before maximizing/restoring.",
    %*{
      "type": "object",
      "required": ["action"],
      "properties": {
        "hwnd": {"type": "integer"}, "title": {"type": "string"},
        "action": {"type": "string", "enum": ["maximize", "minimize", "restore", "close"]},
        "monitor": {"type": "integer", "minimum": 0}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let hw = if args.hasKey("hwnd") and args["hwnd"].kind == JInt: args["hwnd"].getBiggestInt() else: 0'i64
      let title = if args.hasKey("title") and args["title"].kind == JString: args["title"].getStr() else: ""
      let action = args["action"].getStr()
      let found = findWindowByFilter(title, hw)
      if found.isNone:
        return errorResult("Window not found.")
      let targetHwnd = cast[HWND](found.get().hwnd)
      if args.hasKey("monitor") and args["monitor"].kind == JInt and action in ["maximize", "restore"]:
        let monIdx = args["monitor"].getInt()
        {.gcsafe.}:
          let res = moveWindowToMonitor(targetHwnd, monIdx, maximize = (action == "maximize"), focus = false)
          st.audit.record(ctx.clientLabel, "window_control", if res.moved: "ok" else: "error", 0, args)
          return okText($(%*{"ok": res.moved, "action": action, "hwnd": found.get().hwnd, "monitor": res.monitor.index}))
      let ok = controlWindow(targetHwnd, action)
      st.audit.record(ctx.clientLabel, "window_control", if ok: "ok" else: "error", 0, args)
      okText($(%*{"ok": ok, "action": action, "hwnd": found.get().hwnd})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "set_target_window",
    "Lock or unlock capture/input to a specific window (same-PID/owned modal dialogs remain allowed). Pass clear=true to unlock.",
    %*{
      "type": "object",
      "properties": {"hwnd": {"type": "integer"}, "title": {"type": "string"}, "clear": {"type": "boolean"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let clearFlag = args.hasKey("clear") and args["clear"].kind == JBool and args["clear"].getBool()
      {.gcsafe.}:
        withLock st.desktopLock:
          if clearFlag:
            st.lockedTarget = none(LockedTarget)
            st.audit.record(ctx.clientLabel, "set_target_window", "ok", 0, args)
            return okText($(%*{"locked": false}))
          let hw = if args.hasKey("hwnd") and args["hwnd"].kind == JInt: args["hwnd"].getBiggestInt() else: 0'i64
          let title = if args.hasKey("title") and args["title"].kind == JString: args["title"].getStr() else: ""
          let found = findWindowByFilter(title, hw)
          if found.isNone:
            return errorResult("Target window not found.")
          let w = found.get()
          st.lockedTarget = some(LockedTarget(hwnd: w.hwnd, pid: w.pid, title: w.title))
          st.audit.record(ctx.clientLabel, "set_target_window", "ok", 0, args)
          result = okText($(%*{"locked": true, "window": winToJson(w)})),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "get_hotkeys",
    "Return active remappable global hotkeys (Right Alt default) and Raw Input violent mouse-shake takeover configuration.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      okText($(%*{
        "hotkeys": st.failsafe.getHotkeyBindings().toJson(),
        "mouse_shake": st.failsafe.getShakeConfig().toJson(),
        "keyboard_hook_active": st.failsafe.keyboardHookActive,
        "raw_input_shake_active": st.failsafe.rawInputShakeActive
      })),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "set_hotkeys",
    "Live-remap global hotkeys and/or tune Raw Input violent mouse-shake takeover sensitivity without restarting.",
    %*{
      "type": "object",
      "properties": {
        "hotkeys": {"description": "Object map {action: spec_or_obj} or array of {action, spec, mode, enabled}."},
        "mouse_shake": {
          "type": "object",
          "properties": {
            "enabled": {"type": "boolean"},
            "min_cycles": {"type": "integer", "minimum": 1, "maximum": 6},
            "min_swing_px": {"type": "integer", "minimum": 25, "maximum": 800},
            "max_window_ms": {"type": "integer", "minimum": 250, "maximum": 3000},
            "min_velocity_px_per_sec": {"type": "number", "minimum": 150, "maximum": 10000},
            "horizontal_ratio": {"type": "number", "minimum": 1.0, "maximum": 5.0},
            "cooldown_ms": {"type": "integer", "minimum": 200, "maximum": 10000}
          }
        }
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      if args.hasKey("hotkeys") and args["hotkeys"].kind in {JObject, JArray}:
        let updated = parseHotkeyConfigJson(args["hotkeys"], st.failsafe.getHotkeyBindings())
        st.failsafe.updateHotkeyBindings(updated)
      if args.hasKey("mouse_shake") and args["mouse_shake"].kind == JObject:
        let updatedShake = parseShakeConfigJson(args["mouse_shake"], st.failsafe.getShakeConfig())
        st.failsafe.updateShakeConfig(updatedShake)
      st.audit.record(ctx.clientLabel, "set_hotkeys", "ok", 0, args)
      okText($(%*{
        "ok": true,
        "hotkeys": st.failsafe.getHotkeyBindings().toJson(),
        "mouse_shake": st.failsafe.getShakeConfig().toJson()
      })),
    requiredScopes = ["input"]
  )

  mcp.registerTool(
    "get_status",
    "Return server status: failsafe state & reason, Raw Input mouse-shake config, hotkeys, active profile, locked window, Office sessions, pending power actions, and defaults.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      var lockedNode = newJNull()
      {.gcsafe.}:
        withLock st.desktopLock:
          if st.lockedTarget.isSome:
            let lt = st.lockedTarget.get()
            lockedNode = %*{"hwnd": lt.hwnd, "pid": lt.pid, "title": lt.title}
      var officeCount = 0
      when not defined(noOffice):
        {.gcsafe.}:
          withLock st.officeLock:
            officeCount = st.excelSessions.len + st.wordSessions.len + st.pptSessions.len
      let (pendingPower, pendingAct) = pm.hasPending()
      var sysActions = newJArray()
      for a in AllPowerActions:
        sysActions.add(%a)
      let lastShake = st.failsafe.getLastShakeEvent()
      okText($(%*{
        "failsafe_tripped": st.failsafe.isTripped,
        "failsafe_reason": $st.failsafe.getTripReason(),
        "event_seq": st.failsafe.getEventSeq(),
        "hotkey_registered": st.failsafe.hotkeyRegistered,
        "keyboard_hook_active": st.failsafe.keyboardHookActive,
        "raw_input_shake_active": st.failsafe.rawInputShakeActive,
        "mouse_shake": st.failsafe.getShakeConfig().toJson(),
        "last_shake": (if lastShake.triggered: lastShake.toJson() else: newJNull()),
        "hotkeys": st.failsafe.getHotkeyBindings().toJson(),
        "locked_window": lockedNode,
        "office_sessions": officeCount,
        "active_profile": st.cfg.toolProfile,
        "webp_compiled": webpSupported(),
        "system_actions": {
          "enabled": st.cfg.allowSystemActions,
          "mode": (if st.cfg.allowSystemActions: "direct" else: "approval_required"),
          "available_actions": sysActions,
          "pending": pendingPower,
          "pending_action": pendingAct
        },
        "defaults": {
          "format": st.cfg.defaultFormat,
          "quality": st.cfg.defaultQuality,
          "max_width": st.cfg.defaultMaxWidth,
          "shot_mode": st.cfg.defaultShotMode
        }
      })),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "reset_failsafe",
    "Clear a tripped emergency failsafe flag (including human mouse-shake takeover) so input can resume.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.reset()
      st.audit.record(ctx.clientLabel, "reset_failsafe", "ok", 0, args)
      okText($(%*{"failsafe_tripped": false, "failsafe_reason": "none"})),
    requiredScopes = ["input"]
  )
