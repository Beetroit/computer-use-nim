## Thread-safe append-only JSONL audit logger with automatic secret/payload redaction.

import std/[json, locks, os, strutils, times]

const SensitiveKeys = [
  "token", "secret", "password", "pass", "code", "authorization",
  "api_key", "apikey", "bearer", "credential",
  "text", "value", "content", "data", "clipboard"
]

type
  AuditLoggerObj* = object
    lock: Lock
    path*: string
    enabled*: bool
    closed: bool

  AuditLogger* = ref AuditLoggerObj

proc newAuditLogger*(path: string, enabled: bool = true): AuditLogger =
  result = AuditLogger(path: path, enabled: enabled and path.len > 0, closed: false)
  initLock(result.lock)
  if result.enabled:
    try:
      let dir = parentDir(path)
      if dir.len > 0:
        createDir(dir)
    except OSError:
      result.enabled = false

proc close*(logger: AuditLogger) =
  if logger == nil or logger.closed:
    return
  logger.enabled = false
  logger.closed = true
  deinitLock(logger.lock)

proc sanitizeArgs*(args: JsonNode): JsonNode {.gcsafe.} =
  if args == nil or args.kind != JObject:
    return newJObject()
  result = newJObject()
  for k, v in args.pairs:
    let kl = k.toLowerAscii()
    var sensitive = false
    for sk in SensitiveKeys:
      if sk in kl:
        sensitive = true
        break
    if sensitive:
      case v.kind
      of JString: result[k] = %("[REDACTED len=" & $v.getStr().len & "]")
      else: result[k] = %"[REDACTED]"
    elif v.kind == JString and v.getStr().len > 120:
      result[k] = %(v.getStr()[0 ..< 120] & "...[truncated]")
    elif v.kind == JArray:
      result[k] = %("[array len=" & $v.len & "]")
    elif v.kind == JObject:
      result[k] = sanitizeArgs(v)
    else:
      result[k] = v

proc record*(logger: AuditLogger, clientLabel, toolName, outcome: string,
             durationMs: int, args: JsonNode = nil, detail: string = "") {.gcsafe.} =
  if logger == nil or not logger.enabled:
    return
  let ts = now().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")
  var entry = %*{
    "ts": ts,
    "client": (if clientLabel.len > 0: clientLabel else: "local"),
    "tool": toolName,
    "outcome": outcome,
    "duration_ms": durationMs,
    "args": sanitizeArgs(args)
  }
  if detail.len > 0:
    entry["detail"] = %(if detail.len > 240: detail[0 ..< 240] & "..." else: detail)
  let line = $entry & "\n"
  {.gcsafe.}:
    withLock logger.lock:
      try:
        var f: File
        if open(f, logger.path, fmAppend):
          try:
            f.write(line)
            f.flushFile()
          finally:
            close(f)
      except IOError:
        discard
