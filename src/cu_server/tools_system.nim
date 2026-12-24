## MCP tools for system/power actions.
## When allowSystemActions == false (default), direct power tools are omitted from tools/list,
## and only request_system_action + confirm_system_action + cancel_pending_power_action are exposed.

import std/[json, options, times]
import nim_mcp/[types as mcptypes, server]
import ./[audit, failsafe, state, system_actions]

proc annDestructive(title: string): Option[McpToolAnnotations] =
  some(McpToolAnnotations(title: some(title), readOnlyHint: some(false), destructiveHint: some(true)))

proc runWithProgressAndSchedule(ctx: McpRequestContext, st: AppState, pm: PowerManager,
                                action: string, graceMs: int): McpToolResult {.gcsafe.} =
  let t0 = epochTime()
  ctx.sendProgress(0.2, some(1.0), "Authorized system action: " & action)
  ctx.sendProgress(0.6, some(1.0), "Scheduling " & action & " in " & $graceMs & " ms (cancellable)")
  pm.schedulePowerAction(action, graceMs)
  ctx.sendProgress(1.0, some(1.0), "Scheduled; flushing response before execution")
  st.audit.record(ctx.clientLabel, action, "ok", int((epochTime() - t0) * 1000.0), %*{"grace_ms": graceMs})
  okText($(%*{
    "ok": true,
    "action": action,
    "grace_ms": graceMs,
    "cancellable": true
  }))

proc registerDirectPowerTool(mcp: McpServer, st: AppState, pm: PowerManager, actName: string) =
  mcp.registerTool(
    actName,
    "Execute Windows system action '" & actName & "' after streaming progress and a short cancellable grace delay.",
    %*{
      "type": "object",
      "properties": {
        "grace_ms": {"type": "integer", "minimum": 250, "description": "Grace delay before execution (ms)."}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let g = if args.hasKey("grace_ms") and args["grace_ms"].kind == JInt: args["grace_ms"].getInt() else: st.cfg.powerGraceMs
      runWithProgressAndSchedule(ctx, st, pm, actName, g),
    annotations = annDestructive(actName),
    requiredScopes = ["system"]
  )

proc registerSystemTools*(mcp: McpServer, st: AppState, pm: PowerManager) =
  # Always expose cancel_pending_power_action (strictly safe).
  mcp.registerTool(
    "cancel_pending_power_action",
    "Cancel any pending delayed system power action and clear outstanding approval challenges.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let (cancelled, act) = pm.cancelPending()
      st.audit.record(ctx.clientLabel, "cancel_pending_power_action", "ok", 0, args)
      okText($(%*{"cancelled": cancelled, "action": act})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(false), destructiveHint: some(false))),
    requiredScopes = ["input"]
  )

  if st.cfg.allowSystemActions:
    for action in AllPowerActions:
      registerDirectPowerTool(mcp, st, pm, action)
  else:
    # Approval-gated discovery tools when --allow-system-actions is NOT enabled at startup.
    mcp.registerTool(
      "request_system_action",
      "Request explicit human approval to run a system action (lock_workstation, sleep_pc, hibernate_pc, reboot_pc, shutdown_pc). Prints a single-use 6-digit code to the host stderr/screen (never returned to the agent).",
      %*{
        "type": "object",
        "required": ["action", "reason"],
        "properties": {
          "action": {"type": "string", "enum": ["lock_workstation", "sleep_pc", "hibernate_pc", "reboot_pc", "shutdown_pc"]},
          "reason": {"type": "string"},
          "grace_ms": {"type": "integer", "minimum": 250}
        }
      },
      proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
        st.failsafe.checkAndGuard()
        let act = args["action"].getStr()
        let reason = args["reason"].getStr()
        let g = if args.hasKey("grace_ms") and args["grace_ms"].kind == JInt: args["grace_ms"].getInt() else: st.cfg.powerGraceMs
        let ch = pm.createChallenge(act, reason, g)
        st.audit.record(ctx.clientLabel, "request_system_action", "ok", 0, args)
        okText($(%*{
          "approval_required": true,
          "challenge_id": ch.id,
          "action": ch.action,
          "expires_in_sec": ch.expiresInSec,
          "instructions": "Ask the user to read the 6-digit code from the host terminal (stderr) or popup and call confirm_system_action."
        })),
      annotations = some(McpToolAnnotations(readOnlyHint: some(false), destructiveHint: some(false))),
      requiredScopes = ["input"]
    )

    mcp.registerTool(
      "confirm_system_action",
      "Submit the human-supplied single-use 6-digit code for a pending request_system_action challenge.",
      %*{
        "type": "object",
        "required": ["challenge_id", "code"],
        "properties": {
          "challenge_id": {"type": "string"},
          "code": {"type": "string"}
        }
      },
      proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
        st.failsafe.checkAndGuard()
        let cid = args["challenge_id"].getStr()
        let code = args["code"].getStr()
        let res = pm.verifyAndConsumeChallenge(cid, code)
        if not res.ok:
          st.audit.record(ctx.clientLabel, "confirm_system_action", "error", 0, args, res.err)
          return errorResult(res.err)
        runWithProgressAndSchedule(ctx, st, pm, res.action, res.graceMs),
      annotations = annDestructive("confirm_system_action"),
      requiredScopes = ["input"]
    )
