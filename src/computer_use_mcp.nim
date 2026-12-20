## Single-binary entrypoint for computer_use_mcp (Nim v2).

import std/os
import nim_mcp/[security, server, stdio, http]
import ./cu_server/[config, state, system_actions,
                    tools_screen, tools_window, tools_uia, tools_office, tools_system]

var gPowerMgr: PowerManager = nil

proc onFailsafeTrip() {.gcsafe, raises: [].} =
  {.gcsafe.}:
    if gPowerMgr != nil:
      gPowerMgr.cancelPendingSafe()

proc buildMcpServer*(st: AppState, pm: PowerManager): McpServer =
  result = newMcpServer(
    name = "computer-use-mcp",
    version = "0.2.0",
    instructions = "Windows desktop automation MCP server. Prefer UIA refs (uia_snapshot) and Office COM (excel_*/word_*/ppt_*) before falling back to screenshot pixel coordinates. Check get_status for system_actions mode."
  )
  registerScreenTools(result, st)
  registerWindowTools(result, st, pm)
  registerUiaTools(result, st)
  registerOfficeTools(result, st)
  registerSystemTools(result, st, pm)

proc main() =
  let cfg =
    try:
      parseCliArgs(commandLineParams())
    except ValueError as e:
      stderr.writeLine("[computer-use-mcp] Error: " & e.msg)
      stderr.writeLine(usageText())
      quit(2)

  if cfg.showHelp:
    stderr.write(usageText())
    stderr.flushFile()
    quit(0)

  if cfg.generatedToken.len > 0:
    stderr.writeLine("[computer-use-mcp] Generated Bearer token: " & cfg.generatedToken)
    stderr.flushFile()

  let pm = newPowerManager(defaultGraceMs = cfg.powerGraceMs, showPopup = not cfg.noApprovalPopup)
  gPowerMgr = pm
  let st = newAppState(cfg, startHotkey = true, onTrip = onFailsafeTrip)
  defer:
    discard pm.cancelPending()
    st.close()

  let mcp = buildMcpServer(st, pm)

  case cfg.transport
  of tmStdio:
    stderr.writeLine("[computer-use-mcp] Ready on stdio (allow_system_actions=" & $cfg.allowSystemActions & ", format=" & cfg.defaultFormat & ")")
    stderr.flushFile()
    let tr = newStdioTransport()
    tr.serve(mcp)
  of tmHttp:
    let sec = newDefaultSecurityConfig(
      requireAuth = cfg.requireAuth,
      allowedHosts = cfg.allowedHosts,
      tokens = cfg.tokens,
      allowedIps = cfg.allowedIps
    )
    let httpCfg = newHttpConfig(
      host = cfg.host,
      port = cfg.port,
      path = cfg.path,
      security = sec,
      allowInsecureNoAuth = cfg.allowInsecureNoAuth
    )
    let tr = newHttpTransport(mcp, httpCfg)
    tr.start()

when isMainModule:
  main()
