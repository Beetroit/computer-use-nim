## Dry-run tests for approval challenges, progress streaming, and grace-delay cancellation.
## NEVER touches real Windows power state.

import std/[json, options, os, sets, strutils, unittest]
import nim_mcp/[server, jsonrpc]
import ../src/cu_server/[config, state, system_actions, tools_system]

var gExecCount {.volatile.}: int32 = 0
var gLastAction: array[64, char]
var gLastActionLen: int32 = 0

proc resetExecLog() =
  gExecCount = 0
  gLastActionLen = 0
  zeroMem(addr gLastAction[0], sizeof(gLastAction))

proc lastExecAction(): string =
  let n = clamp(int(gLastActionLen), 0, gLastAction.len)
  if n <= 0: return ""
  result = newString(n)
  copyMem(addr result[0], addr gLastAction[0], n)

proc fakePowerExec(action: string): string {.gcsafe, nimcall.} =
  {.gcsafe.}:
    let n = min(action.len, gLastAction.len)
    if n > 0:
      copyMem(addr gLastAction[0], unsafeAddr action[0], n)
    gLastActionLen = int32(n)
    inc gExecCount
  action

suite "computer-use-nim system actions":
  test "approval challenge rejects wrong codes and max attempts":
    let pm = newPowerManager(defaultGraceMs = 300, showPopup = false, executor = fakePowerExec)
    let ch = pm.createChallenge("sleep_pc", "unit test")
    check ch.id.len == 12
    check ch.action == "sleep_pc"
    check not pm.verifyAndConsumeChallenge(ch.id, "000000").ok
    check not pm.verifyAndConsumeChallenge(ch.id, "111111").ok
    let r3 = pm.verifyAndConsumeChallenge(ch.id, "222222")
    check not r3.ok
    check "invalidated" in r3.err.toLowerAscii()

  test "schedulePowerAction cancels cleanly before grace expires":
    resetExecLog()
    let pm = newPowerManager(defaultGraceMs = 400, showPopup = false, executor = fakePowerExec)
    pm.schedulePowerAction("sleep_pc", graceMs = 400)
    sleep(80)
    let (cancelled, act) = pm.cancelPending()
    check cancelled
    check act == "sleep_pc"
    sleep(450)
    check gExecCount == 0

  test "direct power tool emits progress notifications and runs dry-run executor":
    resetExecLog()
    var cfg = defaultServerConfig()
    cfg.allowSystemActions = true
    cfg.noAuditLog = true
    cfg.powerGraceMs = 250
    let st = newAppState(cfg, startHotkey = false)
    defer: st.close()
    let pm = newPowerManager(defaultGraceMs = 250, showPopup = false, executor = fakePowerExec)
    let mcp = newMcpServer("cu-test")
    registerSystemTools(mcp, st, pm)

    var progressSteps: seq[float] = @[]
    let msg = parseMessage($(%*{
      "jsonrpc": "2.0",
      "id": 1,
      "method": "tools/call",
      "params": {
        "name": "sleep_pc",
        "arguments": {"grace_ms": 250},
        "_meta": {"progressToken": "p1"}
      }
    }))
    let resp = mcp.handleRequest(
      msg,
      grantedScopes = toHashSet(["system"]),
      onProgress = proc(p: float, total: Option[float], message: string) {.gcsafe.} =
        {.gcsafe.}:
          progressSteps.add(p)
    )
    check resp.isSome
    check progressSteps.len == 3
    check progressSteps[0] == 0.2
    check progressSteps[^1] == 1.0
    sleep(450)
    check gExecCount == 1
    check lastExecAction() == "sleep_pc"

  test "default mode omits direct power tools and exposes request/confirm tools":
    var cfg = defaultServerConfig()
    cfg.allowSystemActions = false
    cfg.noAuditLog = true
    let st = newAppState(cfg, startHotkey = false)
    defer: st.close()
    let pm = newPowerManager(showPopup = false, executor = fakePowerExec)
    let mcp = newMcpServer("cu-test")
    registerSystemTools(mcp, st, pm)
    check not mcp.hasTool("sleep_pc")
    check not mcp.hasTool("shutdown_pc")
    check mcp.hasTool("request_system_action")
    check mcp.hasTool("confirm_system_action")
    check mcp.hasTool("cancel_pending_power_action")
