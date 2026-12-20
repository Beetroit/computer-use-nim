## MCP tools/call test verifying Excel -> Word -> PDF -> PowerPoint over nim-mcp with zero orphan PIDs.

import std/[json, options, os, strutils, unittest]
import nim_mcp/[jsonrpc, server]
import nim_winoffice/process
import ../src/cu_server/[config, state, tools_office]

const OutDir = "C:/Users/beetr/Documents/Tech/Personal/ComputerUse/scratch/cu_nim_test"

proc callTool(mcp: McpServer, name: string, args: JsonNode): JsonNode =
  let msg = parseMessage($(%*{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "tools/call",
    "params": {"name": name, "arguments": args}
  }))
  let resp = mcp.handleRequest(msg)
  doAssert resp.isSome
  let parsed = parseJson($resp.get())
  doAssert not parsed["result"]["isError"].getBool(), "Tool " & name & " failed: " & $parsed
  parseJson(parsed["result"]["content"][0]["text"].getStr())

suite "computer-use-nim tools_office":
  test "MCP Excel -> Word PDF -> PowerPoint pptx pipeline with zero orphan PIDs":
    createDir(OutDir)
    let wdPdf = OutDir / "mcp_report.pdf"
    let pptxPath = OutDir / "mcp_deck.pptx"
    for p in [wdPdf, pptxPath]:
      if fileExists(p): removeFile(p)

    var cfg = defaultServerConfig()
    cfg.noAuditLog = true
    let st = newAppState(cfg, startHotkey = false)
    let mcp = newMcpServer("cu-test")
    registerOfficeTools(mcp, st)

    let xlOpen = callTool(mcp, "excel_open", %*{"mode": "new_instance"})
    let xlSid = xlOpen["session"].getStr()
    let xlPid = int32(xlOpen["pid"].getInt())

    let wdOpen = callTool(mcp, "word_open", %*{"mode": "new_instance"})
    let wdSid = wdOpen["session"].getStr()
    let wdPid = int32(wdOpen["pid"].getInt())

    let pptOpen = callTool(mcp, "ppt_open", %*{"mode": "new_instance"})
    let pptSid = pptOpen["session"].getStr()
    let pptPid = int32(pptOpen["pid"].getInt())

    try:
      let wbInfo = callTool(mcp, "excel_create_workbook", %*{"session": xlSid})
      let wb = wbInfo["workbook"].getInt()
      let sh = wbInfo["sheets"][0].getStr()
      discard callTool(mcp, "excel_write_range", %*{
        "session": xlSid, "workbook": wb, "sheet": sh, "start_cell": "A1",
        "values": [["Item", "Sales"], ["A", 10], ["B", 25]]
      })
      discard callTool(mcp, "excel_set_formula", %*{"session": xlSid, "workbook": wb, "sheet": sh, "cell": "B4", "formula": "=SUM(B2:B3)"})
      discard callTool(mcp, "excel_calculate", %*{"session": xlSid, "full_rebuild": true})
      let chart = callTool(mcp, "excel_create_chart", %*{"session": xlSid, "workbook": wb, "sheet": sh, "range": "A1:B3", "title": "Sales"})["chart_name"].getStr()

      let doc = callTool(mcp, "word_create_document", %*{"session": wdSid})["document"].getInt()
      discard callTool(mcp, "word_append_heading", %*{"session": wdSid, "document": doc, "level": 1, "text": "MCP Report"})
      discard callTool(mcp, "excel_copy_range", %*{"session": xlSid, "workbook": wb, "sheet": sh, "range": "A1:B4"})
      discard callTool(mcp, "word_paste_special", %*{"session": wdSid, "document": doc, "format": "excel_embed"})
      discard callTool(mcp, "word_export_pdf", %*{"session": wdSid, "document": doc, "path": wdPdf})

      let pres = callTool(mcp, "ppt_create_presentation", %*{"session": pptSid})["presentation"].getInt()
      let s1 = callTool(mcp, "ppt_add_slide", %*{"session": pptSid, "presentation": pres, "layout": "blank"})["slide"].getInt()
      discard callTool(mcp, "excel_copy_chart", %*{"session": xlSid, "workbook": wb, "sheet": sh, "chart_name": chart})
      discard callTool(mcp, "ppt_paste_clipboard", %*{"session": pptSid, "presentation": pres, "slide": s1, "left": 60, "top": 60})
      discard callTool(mcp, "ppt_save", %*{"session": pptSid, "presentation": pres, "path": pptxPath})

      check fileExists(wdPdf) and readFile(wdPdf).startsWith("%PDF-")
      check fileExists(pptxPath) and readFile(pptxPath).startsWith("PK")
    finally:
      st.close()

    check not isProcessAlive(xlPid)
    check not isProcessAlive(wdPid)
    check not isProcessAlive(pptPid)
