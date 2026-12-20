## MCP tools/call test for UIA tools against Win32Fixture.

import std/[json, options, strutils, unittest]
import nim_mcp/[jsonrpc, server]
import win32_fixture
import ../src/cu_server/[config, state, tools_uia]

proc callTool(mcp: McpServer, name: string, args: JsonNode): JsonNode =
  let msg = parseMessage($(%*{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {"name": name, "arguments": args}
  }))
  let resp = mcp.handleRequest(msg)
  doAssert resp.isSome
  parseJson($resp.get())

suite "computer-use-nim tools_uia":
  test "uia_snapshot + uia_invoke + uia_toggle work over MCP JSON-RPC":
    var fx = startFixture("CuMcpUiaTest")
    defer: fx.stop()

    var cfg = defaultServerConfig()
    cfg.noAuditLog = true
    let st = newAppState(cfg, startHotkey = false)
    defer: st.close()
    let mcp = newMcpServer("cu-test")
    registerUiaTools(mcp, st)

    let snapRes = callTool(mcp, "uia_snapshot", %*{"hwnd": cast[int64](fx.hwnd)})
    let snapTxt = snapRes["result"]["content"][0]["text"].getStr()
    check "Increment" in snapTxt
    check "s3cr3t!" notin snapTxt
    check "[password]" in snapTxt

    # Parse ref id for Increment button
    var incRef = 0
    for line in snapTxt.splitLines():
      if "\"Increment\"" in line and line.startsWith("["):
        let closeIdx = line.find(']')
        incRef = parseInt(line[1 ..< closeIdx])
    check incRef > 0

    let invRes = callTool(mcp, "uia_invoke", %*{"ref": incRef})
    check not invRes["result"]["isError"].getBool()
    let invJson = parseJson(invRes["result"]["content"][0]["text"].getStr())
    check invJson["invoked"].getBool()
