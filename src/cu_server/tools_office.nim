## MCP tool wrappers over nim-winoffice (Excel, Word, PowerPoint, modal dismissal).

import std/[json, locks, options, strutils, tables]
import nim_winoffice/[types as offTypes, worker, excel, word, powerpoint]
import nim_mcp/[types as mcptypes, server]
import ./[audit, failsafe, state]

proc makeOfficeCfg(st: AppState, visible: bool = false): OfficeConfig {.gcsafe.} =
  result = defaultOfficeConfig()
  result.visible = visible
  result.allowUncPaths = st.cfg.allowUncPaths
  result.allowedRoots = st.cfg.allowedPaths

proc parseOpenMode(s: string): OpenMode =
  case s.toLowerAscii()
  of "new", "new_instance": omNewInstance
  of "attach", "attach_only": omAttachOnly
  else: omAuto

proc jsonToCell(n: JsonNode): CellValue =
  case n.kind
  of JNull: cellEmpty()
  of JBool: cellBool(n.getBool())
  of JInt: cellInt(int64(n.getBiggestInt()))
  of JFloat: cellNum(n.getFloat())
  of JString: cellStr(n.getStr())
  else: cellStr($n)

proc cellToJson(c: CellValue): JsonNode =
  case c.kind
  of cvEmpty: newJNull()
  of cvBool: %c.boolVal
  of cvInt: %c.intVal
  of cvFloat: %c.floatVal
  of cvString: %c.strVal
  of cvError: %("#ERR(" & $c.errCode & ")")

proc getExcel(st: AppState, sid: string): ExcelClient {.gcsafe.} =
  {.gcsafe.}:
    withLock st.officeLock:
      if sid notin st.excelSessions:
        raise newException(ValueError, "Unknown Excel session: " & sid)
      result = st.excelSessions[sid]

proc getWord(st: AppState, sid: string): WordClient {.gcsafe.} =
  {.gcsafe.}:
    withLock st.officeLock:
      if sid notin st.wordSessions:
        raise newException(ValueError, "Unknown Word session: " & sid)
      result = st.wordSessions[sid]

proc getPpt(st: AppState, sid: string): PowerPointClient {.gcsafe.} =
  {.gcsafe.}:
    withLock st.officeLock:
      if sid notin st.pptSessions:
        raise newException(ValueError, "Unknown PowerPoint session: " & sid)
      result = st.pptSessions[sid]

proc registerOfficeTools*(mcp: McpServer, st: AppState) =
  # --- Shared ---
  mcp.registerTool(
    "office_list_sessions",
    "List active Excel, Word, and PowerPoint COM sessions.",
    %*{"type": "object", "properties": {}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      var arr = newJArray()
      {.gcsafe.}:
        withLock st.officeLock:
          for k, v in st.excelSessions:
            arr.add(%*{"session": k, "app": "excel", "pid": v.session.procInfo.pid, "owned": v.session.procInfo.owned})
          for k, v in st.wordSessions:
            arr.add(%*{"session": k, "app": "word", "pid": v.session.procInfo.pid, "owned": v.session.procInfo.owned})
          for k, v in st.pptSessions:
            arr.add(%*{"session": k, "app": "powerpoint", "pid": v.session.procInfo.pid, "owned": v.session.procInfo.owned})
      okText($(%*{"sessions": arr})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "office_dismiss_modal",
    "Dismiss a blocking modal dialog on an active Office session by button text.",
    %*{
      "type": "object",
      "required": ["session", "button"],
      "properties": {"session": {"type": "string"}, "button": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let sid = args["session"].getStr()
      let btn = args["button"].getStr()
      var hw: int64 = 0
      var pid: int32 = 0
      {.gcsafe.}:
        withLock st.officeLock:
          if sid in st.excelSessions:
            hw = st.excelSessions[sid].session.procInfo.hwnd
            pid = st.excelSessions[sid].session.procInfo.pid
          elif sid in st.wordSessions:
            hw = st.wordSessions[sid].session.procInfo.hwnd
            pid = st.wordSessions[sid].session.procInfo.pid
          elif sid in st.pptSessions:
            hw = st.pptSessions[sid].session.procInfo.hwnd
            pid = st.pptSessions[sid].session.procInfo.pid
          else:
            return errorResult("Unknown Office session: " & sid)
      let ok = dismissActiveModal(hw, pid, btn)
      okText($(%*{"dismissed": ok, "session": sid})),
    requiredScopes = ["office"]
  )

  # --- Excel ---
  mcp.registerTool(
    "excel_open",
    "Start or attach to Microsoft Excel (STA-isolated, DisplayAlerts=false, macros disabled by default).",
    %*{
      "type": "object",
      "properties": {
        "mode": {"type": "string", "enum": ["auto", "new_instance", "attach_only"]},
        "visible": {"type": "boolean"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      var cfg = makeOfficeCfg(st)
      if args.hasKey("visible") and args["visible"].kind == JBool:
        cfg.visible = args["visible"].getBool()
      let modeStr = if args.hasKey("mode") and args["mode"].kind == JString: args["mode"].getStr() else: "auto"
      let xl = openExcel(cfg, parseOpenMode(modeStr))
      var key = ""
      {.gcsafe.}:
        withLock st.officeLock:
          key = st.nextSessionKeyLocked("excel")
          st.excelSessions[key] = xl
      st.audit.record(ctx.clientLabel, "excel_open", "ok", 0, args)
      okText($(%*{"session": key, "pid": xl.session.procInfo.pid, "owned": xl.session.procInfo.owned})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_create_workbook",
    "Create a new Excel workbook and return its handle index and sheet list.",
    %*{"type": "object", "required": ["session"], "properties": {"session": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      let wb = xl.createWorkbook()
      var sheets = newJArray()
      for s in xl.listSheets(wb): sheets.add(%s.name)
      okText($(%*{"workbook": wb, "sheets": sheets})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_open_workbook",
    "Open an existing Excel workbook by path.",
    %*{
      "type": "object",
      "required": ["session", "path"],
      "properties": {"session": {"type": "string"}, "path": {"type": "string"}, "read_only": {"type": "boolean"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      let ro = args.hasKey("read_only") and args["read_only"].kind == JBool and args["read_only"].getBool()
      let wb = xl.openWorkbook(args["path"].getStr(), ro)
      var sheets = newJArray()
      for s in xl.listSheets(wb): sheets.add(%s.name)
      okText($(%*{"workbook": wb, "sheets": sheets})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_write_range",
    "Bulk-write a 2D array of values into Excel via one 2D SAFEARRAY call.",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "start_cell", "values"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "start_cell": {"type": "string"},
        "values": {"type": "array", "items": {"type": "array"}}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      var grid: CellGrid = @[]
      for rowNode in args["values"]:
        var row: seq[CellValue] = @[]
        for cellNode in rowNode:
          row.add(jsonToCell(cellNode))
        grid.add(row)
      xl.writeRange(args["workbook"].getInt(), args["sheet"].getStr(), args["start_cell"].getStr(), grid)
      okText($(%*{"ok": true, "rows": grid.len})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_read_range",
    "Bulk-read an Excel range (e.g. 'A1:C5') as a typed 2D JSON array.",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "range"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "range": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      let grid = xl.readRange(args["workbook"].getInt(), args["sheet"].getStr(), args["range"].getStr())
      var rows = newJArray()
      for r in grid:
        var rArr = newJArray()
        for c in r: rArr.add(cellToJson(c))
        rows.add(rArr)
      okText($(%*{"values": rows})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "excel_set_formula",
    "Set an Excel formula in a cell (e.g. '=SUM(B2:B10)').",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "cell", "formula"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "cell": {"type": "string"}, "formula": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      xl.setFormula(args["workbook"].getInt(), args["sheet"].getStr(), args["cell"].getStr(), args["formula"].getStr())
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_calculate",
    "Recalculate Excel formulas.",
    %*{
      "type": "object",
      "required": ["session"],
      "properties": {"session": {"type": "string"}, "full_rebuild": {"type": "boolean"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      let full = args.hasKey("full_rebuild") and args["full_rebuild"].kind == JBool and args["full_rebuild"].getBool()
      xl.calculate(-1, full)
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_create_table",
    "Format a range as an Excel Table (ListObject).",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "range"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "range": {"type": "string"}, "name": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      let name = if args.hasKey("name") and args["name"].kind == JString: args["name"].getStr() else: ""
      xl.createTable(args["workbook"].getInt(), args["sheet"].getStr(), args["range"].getStr(), name)
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_create_chart",
    "Create an Excel chart from a data range and return the chart name.",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "range"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "range": {"type": "string"},
        "title": {"type": "string"},
        "anchor_cell": {"type": "string"},
        "chart_type": {"type": "string", "enum": ["column", "bar", "line", "pie", "scatter"]}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let xl = getExcel(st, args["session"].getStr())
      let ct = case (if args.hasKey("chart_type") and args["chart_type"].kind == JString: args["chart_type"].getStr().toLowerAscii() else: "column")
        of "bar": xlBarClustered
        of "line": xlLine
        of "pie": xlPie
        of "scatter": xlXYScatterLines
        else: xlColumnClustered
      let title = if args.hasKey("title") and args["title"].kind == JString: args["title"].getStr() else: ""
      let anchorCell = if args.hasKey("anchor_cell") and args["anchor_cell"].kind == JString: args["anchor_cell"].getStr() else: ""
      let cname = xl.createChart(args["workbook"].getInt(), args["sheet"].getStr(), args["range"].getStr(), ct, title, anchorCell = anchorCell)
      st.audit.record(ctx.clientLabel, "excel_create_chart", "ok", 0, args)
      okText($(%*{"chart_name": cname})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_move_chart",
    "Move and/or resize an embedded Excel chart deterministically via COM (e.g. anchor_cell='A12').",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "chart_name"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "chart_name": {"type": "string"},
        "anchor_cell": {"type": "string"},
        "left": {"type": "number"}, "top": {"type": "number"},
        "width": {"type": "number"}, "height": {"type": "number"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      let xl = getExcel(st, args["session"].getStr())
      let anchorCell = if args.hasKey("anchor_cell") and args["anchor_cell"].kind == JString: args["anchor_cell"].getStr() else: ""
      let l = if args.hasKey("left") and args["left"].kind in {JFloat, JInt}: args["left"].getFloat() else: -1.0
      let t = if args.hasKey("top") and args["top"].kind in {JFloat, JInt}: args["top"].getFloat() else: -1.0
      let w = if args.hasKey("width") and args["width"].kind in {JFloat, JInt}: args["width"].getFloat() else: -1.0
      let h = if args.hasKey("height") and args["height"].kind in {JFloat, JInt}: args["height"].getFloat() else: -1.0
      xl.moveChart(args["workbook"].getInt(), args["sheet"].getStr(), args["chart_name"].getStr(),
                   anchorCell = anchorCell, left = l, top = t, width = w, height = h)
      st.audit.record(ctx.clientLabel, "excel_move_chart", "ok", 0, args)
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_copy_range",
    "Copy an Excel range to the Windows clipboard.",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "range"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "range": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      xl.copyRange(args["workbook"].getInt(), args["sheet"].getStr(), args["range"].getStr())
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_copy_chart",
    "Copy an Excel chart object to the Windows clipboard.",
    %*{
      "type": "object",
      "required": ["session", "workbook", "sheet", "chart_name"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "sheet": {"type": "string"}, "chart_name": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      xl.copyChart(args["workbook"].getInt(), args["sheet"].getStr(), args["chart_name"].getStr())
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_save",
    "Save an Excel workbook (or SaveAs when path is provided).",
    %*{
      "type": "object",
      "required": ["session", "workbook"],
      "properties": {"session": {"type": "string"}, "workbook": {"type": "integer"}, "path": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      let path = if args.hasKey("path") and args["path"].kind == JString: args["path"].getStr() else: ""
      xl.saveWorkbook(args["workbook"].getInt(), path)
      okText($(%*{"ok": true, "path": path})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_export_pdf",
    "Export an Excel workbook or single sheet to PDF.",
    %*{
      "type": "object",
      "required": ["session", "workbook", "path"],
      "properties": {
        "session": {"type": "string"}, "workbook": {"type": "integer"},
        "path": {"type": "string"}, "sheet": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let xl = getExcel(st, args["session"].getStr())
      let sh = if args.hasKey("sheet") and args["sheet"].kind == JString: args["sheet"].getStr() else: ""
      xl.exportPdf(args["workbook"].getInt(), args["path"].getStr(), sh)
      okText($(%*{"ok": true, "path": args["path"].getStr()})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "excel_close",
    "Close an Excel session (terminating only if self-spawned).",
    %*{"type": "object", "required": ["session"], "properties": {"session": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let sid = args["session"].getStr()
      var xl: ExcelClient
      {.gcsafe.}:
        withLock st.officeLock:
          if sid notin st.excelSessions:
            return errorResult("Unknown Excel session: " & sid)
          xl = st.excelSessions[sid]
          st.excelSessions.del(sid)
      xl.close()
      okText($(%*{"closed": true, "session": sid})),
    requiredScopes = ["office"]
  )

  # --- Word ---
  mcp.registerTool(
    "word_open",
    "Start or attach to Microsoft Word (STA-isolated, macros disabled by default).",
    %*{
      "type": "object",
      "properties": {
        "mode": {"type": "string", "enum": ["auto", "new_instance", "attach_only"]},
        "visible": {"type": "boolean"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      var cfg = makeOfficeCfg(st)
      if args.hasKey("visible") and args["visible"].kind == JBool:
        cfg.visible = args["visible"].getBool()
      let modeStr = if args.hasKey("mode") and args["mode"].kind == JString: args["mode"].getStr() else: "auto"
      let wd = openWord(cfg, parseOpenMode(modeStr))
      var key = ""
      {.gcsafe.}:
        withLock st.officeLock:
          key = st.nextSessionKeyLocked("word")
          st.wordSessions[key] = wd
      st.audit.record(ctx.clientLabel, "word_open", "ok", 0, args)
      okText($(%*{"session": key, "pid": wd.session.procInfo.pid, "owned": wd.session.procInfo.owned})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_create_document",
    "Create a new blank Word document.",
    %*{"type": "object", "required": ["session"], "properties": {"session": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      let doc = wd.createDocument()
      okText($(%*{"document": doc})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_append_heading",
    "Append a styled heading (level 1-6) to a Word document.",
    %*{
      "type": "object",
      "required": ["session", "document", "level", "text"],
      "properties": {
        "session": {"type": "string"}, "document": {"type": "integer"},
        "level": {"type": "integer", "minimum": 1, "maximum": 6}, "text": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      wd.appendHeading(args["document"].getInt(), args["level"].getInt(), args["text"].getStr())
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_append_paragraph",
    "Append a paragraph to a Word document.",
    %*{
      "type": "object",
      "required": ["session", "document", "text"],
      "properties": {"session": {"type": "string"}, "document": {"type": "integer"}, "text": {"type": "string"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      wd.appendParagraph(args["document"].getInt(), args["text"].getStr())
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_append_table",
    "Append a table (2D string array) to a Word document.",
    %*{
      "type": "object",
      "required": ["session", "document", "rows"],
      "properties": {
        "session": {"type": "string"}, "document": {"type": "integer"},
        "rows": {"type": "array", "items": {"type": "array"}}, "header_row": {"type": "boolean"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      var rows: seq[seq[string]] = @[]
      for rn in args["rows"]:
        var row: seq[string] = @[]
        for cn in rn: row.add(if cn.kind == JString: cn.getStr() else: $cn)
        rows.add(row)
      let hdr = not (args.hasKey("header_row") and args["header_row"].kind == JBool and not args["header_row"].getBool())
      wd.appendTable(args["document"].getInt(), rows, hdr)
      okText($(%*{"ok": true, "rows": rows.len})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_paste_special",
    "Paste clipboard content (e.g. Excel range/chart) into a Word document.",
    %*{
      "type": "object",
      "required": ["session", "document"],
      "properties": {
        "session": {"type": "string"}, "document": {"type": "integer"},
        "format": {"type": "string", "enum": ["excel_embed", "excel_link", "rtf", "text", "chart", "bitmap"]},
        "link": {"type": "boolean"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      let fmt = case (if args.hasKey("format") and args["format"].kind == JString: args["format"].getStr().toLowerAscii() else: "excel_embed")
        of "excel_link": pfExcelLink
        of "rtf": pfRtf
        of "text": pfPlainText
        of "chart": pfChartPicture
        of "bitmap": pfBitmap
        else: pfExcelEmbed
      let lnk = args.hasKey("link") and args["link"].kind == JBool and args["link"].getBool()
      wd.pasteSpecial(args["document"].getInt(), fmt, lnk)
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_replace_all",
    "Replace all occurrences of text in a Word document.",
    %*{
      "type": "object",
      "required": ["session", "document", "find", "replace"],
      "properties": {
        "session": {"type": "string"}, "document": {"type": "integer"},
        "find": {"type": "string"}, "replace": {"type": "string"}, "match_case": {"type": "boolean"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      let mc = args.hasKey("match_case") and args["match_case"].kind == JBool and args["match_case"].getBool()
      let ok = wd.replaceAll(args["document"].getInt(), args["find"].getStr(), args["replace"].getStr(), mc)
      okText($(%*{"replaced": ok})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_read_text",
    "Read plain text content of a Word document.",
    %*{
      "type": "object",
      "required": ["session", "document"],
      "properties": {"session": {"type": "string"}, "document": {"type": "integer"}}
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      okText($(%*{"text": wd.readText(args["document"].getInt())})),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.registerTool(
    "word_update_toc",
    "Update all Tables of Contents in a Word document.",
    %*{"type": "object", "required": ["session", "document"], "properties": {"session": {"type": "string"}, "document": {"type": "integer"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      wd.updateTablesOfContents(args["document"].getInt())
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_save",
    "Save a Word document (or SaveAs2 when path is given).",
    %*{"type": "object", "required": ["session", "document"], "properties": {"session": {"type": "string"}, "document": {"type": "integer"}, "path": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      let path = if args.hasKey("path") and args["path"].kind == JString: args["path"].getStr() else: ""
      wd.saveDocument(args["document"].getInt(), path)
      okText($(%*{"ok": true, "path": path})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_export_pdf",
    "Export a Word document to PDF.",
    %*{"type": "object", "required": ["session", "document", "path"], "properties": {"session": {"type": "string"}, "document": {"type": "integer"}, "path": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let wd = getWord(st, args["session"].getStr())
      wd.exportPdf(args["document"].getInt(), args["path"].getStr())
      okText($(%*{"ok": true, "path": args["path"].getStr()})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "word_close",
    "Close a Word session (terminating only if self-spawned).",
    %*{"type": "object", "required": ["session"], "properties": {"session": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let sid = args["session"].getStr()
      var wd: WordClient
      {.gcsafe.}:
        withLock st.officeLock:
          if sid notin st.wordSessions:
            return errorResult("Unknown Word session: " & sid)
          wd = st.wordSessions[sid]
          st.wordSessions.del(sid)
      wd.close()
      okText($(%*{"closed": true, "session": sid})),
    requiredScopes = ["office"]
  )

  # --- PowerPoint ---
  mcp.registerTool(
    "ppt_open",
    "Start or attach to Microsoft PowerPoint (headless via WithWindow=msoFalse).",
    %*{
      "type": "object",
      "properties": {
        "mode": {"type": "string", "enum": ["auto", "new_instance", "attach_only"]},
        "visible": {"type": "boolean"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      var cfg = makeOfficeCfg(st)
      if args.hasKey("visible") and args["visible"].kind == JBool:
        cfg.visible = args["visible"].getBool()
      let modeStr = if args.hasKey("mode") and args["mode"].kind == JString: args["mode"].getStr() else: "auto"
      let ppt = openPowerPoint(cfg, parseOpenMode(modeStr))
      var key = ""
      {.gcsafe.}:
        withLock st.officeLock:
          key = st.nextSessionKeyLocked("ppt")
          st.pptSessions[key] = ppt
      st.audit.record(ctx.clientLabel, "ppt_open", "ok", 0, args)
      okText($(%*{"session": key, "pid": ppt.session.procInfo.pid, "owned": ppt.session.procInfo.owned})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "ppt_create_presentation",
    "Create a new PowerPoint presentation.",
    %*{"type": "object", "required": ["session"], "properties": {"session": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ppt = getPpt(st, args["session"].getStr())
      let pres = ppt.createPresentation()
      okText($(%*{"presentation": pres})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "ppt_add_slide",
    "Add a slide to a PowerPoint presentation and return its 1-based slide index.",
    %*{
      "type": "object",
      "required": ["session", "presentation"],
      "properties": {
        "session": {"type": "string"}, "presentation": {"type": "integer"},
        "layout": {"type": "string", "enum": ["title", "title_content", "section", "two_content", "blank"]},
        "title": {"type": "string"},
        "body_lines": {"type": "array", "items": {"type": "string"}}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ppt = getPpt(st, args["session"].getStr())
      let lay = case (if args.hasKey("layout") and args["layout"].kind == JString: args["layout"].getStr().toLowerAscii() else: "title_content")
        of "title": ppTitle
        of "section": ppSectionHeader
        of "two_content": ppTwoContent
        of "blank": ppBlank
        else: ppTitleAndContent
      let title = if args.hasKey("title") and args["title"].kind == JString: args["title"].getStr() else: ""
      var lines: seq[string] = @[]
      if args.hasKey("body_lines") and args["body_lines"].kind == JArray:
        for ln in args["body_lines"]:
          if ln.kind == JString: lines.add(ln.getStr())
      let idx = ppt.addSlide(args["presentation"].getInt(), lay, title, lines)
      okText($(%*{"slide": idx})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "ppt_paste_clipboard",
    "Paste clipboard content (e.g. Excel chart) onto a slide.",
    %*{
      "type": "object",
      "required": ["session", "presentation", "slide"],
      "properties": {
        "session": {"type": "string"}, "presentation": {"type": "integer"},
        "slide": {"type": "integer"}, "left": {"type": "number"}, "top": {"type": "number"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ppt = getPpt(st, args["session"].getStr())
      let l = if args.hasKey("left") and args["left"].kind in {JFloat, JInt}: args["left"].getFloat() else: -1.0
      let t = if args.hasKey("top") and args["top"].kind in {JFloat, JInt}: args["top"].getFloat() else: -1.0
      ppt.pasteClipboard(args["presentation"].getInt(), args["slide"].getInt(), l, t)
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "ppt_set_notes",
    "Set speaker notes on a slide.",
    %*{
      "type": "object",
      "required": ["session", "presentation", "slide", "notes"],
      "properties": {
        "session": {"type": "string"}, "presentation": {"type": "integer"},
        "slide": {"type": "integer"}, "notes": {"type": "string"}
      }
    },
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ppt = getPpt(st, args["session"].getStr())
      ppt.setSpeakerNotes(args["presentation"].getInt(), args["slide"].getInt(), args["notes"].getStr())
      okText($(%*{"ok": true})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "ppt_save",
    "Save a PowerPoint presentation as .pptx.",
    %*{"type": "object", "required": ["session", "presentation"], "properties": {"session": {"type": "string"}, "presentation": {"type": "integer"}, "path": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ppt = getPpt(st, args["session"].getStr())
      let path = if args.hasKey("path") and args["path"].kind == JString: args["path"].getStr() else: ""
      ppt.savePresentation(args["presentation"].getInt(), path)
      okText($(%*{"ok": true, "path": path})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "ppt_export_pdf",
    "Export a PowerPoint presentation to PDF.",
    %*{"type": "object", "required": ["session", "presentation", "path"], "properties": {"session": {"type": "string"}, "presentation": {"type": "integer"}, "path": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let ppt = getPpt(st, args["session"].getStr())
      ppt.exportPdf(args["presentation"].getInt(), args["path"].getStr())
      okText($(%*{"ok": true, "path": args["path"].getStr()})),
    requiredScopes = ["office"]
  )

  mcp.registerTool(
    "ppt_close",
    "Close a PowerPoint session (terminating only if self-spawned).",
    %*{"type": "object", "required": ["session"], "properties": {"session": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let sid = args["session"].getStr()
      var ppt: PowerPointClient
      {.gcsafe.}:
        withLock st.officeLock:
          if sid notin st.pptSessions:
            return errorResult("Unknown PowerPoint session: " & sid)
          ppt = st.pptSessions[sid]
          st.pptSessions.del(sid)
      ppt.close()
      okText($(%*{"closed": true, "session": sid})),
    requiredScopes = ["office"]
  )
