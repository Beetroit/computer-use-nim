## Live loopback HTTP/SSE + stdio integration tests for the full computer_use_mcp server.

import std/[httpclient, json, net, os, sets, strutils, unittest]
import nim_mcp/[security, server, stdio, http]
import ../src/cu_server/[config, state, system_actions,
                         tools_screen, tools_window, tools_uia, tools_office, tools_system]

proc makeTestServer(allowSys: bool = false): tuple[st: AppState, pm: PowerManager, mcp: McpServer] =
  var cfg = defaultServerConfig()
  cfg.noAuditLog = true
  cfg.allowSystemActions = allowSys
  let st = newAppState(cfg, startHotkey = false)
  let pm = newPowerManager(defaultGraceMs = 300, showPopup = false, executor = proc(a: string): string {.gcsafe.} = a)
  let mcp = newMcpServer("computer-use-mcp-test", "0.2.0")
  registerScreenTools(mcp, st)
  registerWindowTools(mcp, st, pm)
  registerUiaTools(mcp, st)
  registerOfficeTools(mcp, st)
  registerSystemTools(mcp, st, pm)
  (st, pm, mcp)

suite "computer-use-nim server integration":
  test "stdio initialize + tools/list + get_status advertises system_actions mode":
    let (st, pm, mcp) = makeTestServer(allowSys = false)
    defer:
      discard pm.cancelPending()
      st.close()
    var lines: seq[string] = @[]
    let tr = newCustomStdioTransport(proc(line: string) {.gcsafe.} =
      {.gcsafe.}:
        lines.add(line)
    )

    tr.processLine(mcp, $(%*{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}))
    tr.processLine(mcp, $(%*{"jsonrpc": "2.0", "id": 2, "method": "tools/list"}))
    tr.processLine(mcp, $(%*{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "get_status", "arguments": {}}}))
    check lines.len == 3

    let listResp = parseJson(lines[1])
    var names = initHashSet[string]()
    for t in listResp["result"]["tools"]:
      names.incl(t["name"].getStr())
    check "screenshot" in names
    check "uia_snapshot" in names
    check "excel_open" in names
    check "word_open" in names
    check "ppt_open" in names
    check "request_system_action" in names
    check "sleep_pc" notin names

    let statusTxt = parseJson(lines[2])["result"]["content"][0]["text"].getStr()
    let status = parseJson(statusTxt)
    check status["system_actions"]["enabled"].getBool() == false
    check status["system_actions"]["mode"].getStr() == "approval_required"

  test "HTTP transport enforces Bearer auth, scopes, and Host header":
    let (st, pm, mcp) = makeTestServer(allowSys = true)
    defer:
      discard pm.cancelPending()
      st.close()
    var sec = newDefaultSecurityConfig(requireAuth = true)
    sec.tokens.add(ScopedToken(label: "ro", token: "tok_ro", scopes: toHashSet(["read"])))
    let httpCfg = newHttpConfig(host = "127.0.0.1", port = 18799, path = "/mcp", security = sec)
    let tr = newHttpTransport(mcp, httpCfg)
    var th: Thread[HttpTransport]
    proc serveProc(t: HttpTransport) {.thread.} = t.start()
    createThread(th, serveProc, tr)
    sleep(150)
    defer:
      tr.close()
      joinThread(th)

    let client = newHttpClient(timeout = 2000)
    defer: client.close()

    # Missing token -> 401
    let r401 = client.post("http://127.0.0.1:18799/mcp", $(%*{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}))
    check r401.code == Http401

    # Read-only token can call get_status
    client.headers = newHttpHeaders({"Authorization": "Bearer tok_ro", "Content-Type": "application/json"})
    let rOk = client.post("http://127.0.0.1:18799/mcp", $(%*{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "get_status", "arguments": {}}}))
    check rOk.code == Http200
    check "system_actions" in rOk.body

    # Read-only token is forbidden from sleep_pc (JSON-RPC -32003)
    let rForb = client.post("http://127.0.0.1:18799/mcp", $(%*{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "sleep_pc", "arguments": {}}}))
    check rForb.code == Http200
    check parseJson(rForb.body)["error"]["code"].getInt() == -32003

    # Bad Host header -> 421 DNS rebinding guard
    var sock = newSocket()
    defer: sock.close()
    sock.connect("127.0.0.1", Port(18799))
    sock.send("POST /mcp HTTP/1.1\r\nHost: evil.example\r\nAuthorization: Bearer tok_ro\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
    let raw = sock.recvLine()
    check "421" in raw
