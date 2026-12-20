## CLI configuration parser, scoped token-file loader, and defaults for computer-use-nim.

import std/[json, os, sets, strutils]
import nim_mcp/security

type
  TransportMode* = enum
    tmStdio = "stdio"
    tmHttp = "http"

  ServerConfig* = object
    transport*: TransportMode
    host*: string
    port*: int
    path*: string
    allowedHosts*: seq[string]
    allowedIps*: seq[string]
    tokens*: seq[ScopedToken]
    requireAuth*: bool
    allowInsecureNoAuth*: bool
    allowSystemActions*: bool
    noApprovalPopup*: bool
    powerGraceMs*: int
    auditLogPath*: string
    noAuditLog*: bool
    defaultFormat*: string
    defaultQuality*: int
    defaultMaxWidth*: int
    showHelp*: bool
    generatedToken*: string

proc defaultAuditLogPath*(): string =
  let base = getEnv("LOCALAPPDATA")
  if base.len > 0:
    base / "computer-use-mcp" / "audit.jsonl"
  else:
    getCurrentDir() / "audit.jsonl"

proc defaultServerConfig*(): ServerConfig =
  ServerConfig(
    transport: tmStdio,
    host: "127.0.0.1",
    port: 8765,
    path: "/mcp",
    allowedHosts: DefaultAllowedHosts,
    allowedIps: @[],
    tokens: @[],
    requireAuth: false,
    allowInsecureNoAuth: false,
    allowSystemActions: false,
    noApprovalPopup: false,
    powerGraceMs: 1500,
    auditLogPath: defaultAuditLogPath(),
    noAuditLog: false,
    defaultFormat: "jpeg",
    defaultQuality: 78,
    defaultMaxWidth: 1280,
    showHelp: false,
    generatedToken: ""
  )

proc loadTokenFile*(path: string): seq[ScopedToken] =
  ## Load scoped tokens from a JSON array: [{"label":"...","token":"...","scopes":["read","input"]}]
  if not fileExists(path):
    raise newException(ValueError, "Token file not found: " & path)
  let raw = parseFile(path)
  if raw.kind != JArray:
    raise newException(ValueError, "Token file must contain a JSON array of token entries.")
  for item in raw:
    if item.kind != JObject:
      raise newException(ValueError, "Each token entry must be a JSON object.")
    let tok = if item.hasKey("token") and item["token"].kind == JString: item["token"].getStr().strip() else: ""
    if tok.len == 0:
      raise newException(ValueError, "Token entry is missing a non-empty 'token' string.")
    let lbl = if item.hasKey("label") and item["label"].kind == JString: item["label"].getStr() else: "client"
    var scopes = initHashSet[string]()
    if item.hasKey("scopes") and item["scopes"].kind == JArray:
      for s in item["scopes"]:
        if s.kind == JString and s.getStr().len > 0:
          scopes.incl(s.getStr())
    else:
      scopes.incl("*")
    result.add(ScopedToken(label: lbl, token: tok, scopes: scopes))

proc parseCliArgs*(args: openArray[string]): ServerConfig =
  result = defaultServerConfig()
  var i = 0
  while i < args.len:
    let a = args[i]
    case a
    of "-h", "--help":
      result.showHelp = true
      return
    of "--transport":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --transport")
      let v = args[i].toLowerAscii()
      case v
      of "stdio": result.transport = tmStdio
      of "http": result.transport = tmHttp
      else: raise newException(ValueError, "Invalid --transport value (expected stdio or http): " & v)
    of "--host":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --host")
      result.host = args[i].strip()
    of "--port":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --port")
      result.port = parseInt(args[i])
      if result.port < 1 or result.port > 65535:
        raise newException(ValueError, "Invalid port: " & $result.port)
    of "--path":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --path")
      result.path = args[i].strip()
    of "--token":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --token")
      let tok = args[i].strip()
      if tok.len == 0: raise newException(ValueError, "--token cannot be empty")
      result.tokens.add(ScopedToken(label: "cli", token: tok, scopes: toHashSet(["*"])))
      result.requireAuth = true
    of "--token-env":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --token-env")
      let tok = getEnv(args[i]).strip()
      if tok.len == 0:
        raise newException(ValueError, "Environment variable '" & args[i] & "' is empty or unset.")
      result.tokens.add(ScopedToken(label: "env:" & args[i], token: tok, scopes: toHashSet(["*"])))
      result.requireAuth = true
    of "--token-file":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --token-file")
      let loaded = loadTokenFile(args[i])
      for t in loaded:
        result.tokens.add(t)
      result.requireAuth = true
    of "--generate-token":
      let tok = generateToken(32)
      result.generatedToken = tok
      result.tokens.add(ScopedToken(label: "generated", token: tok, scopes: toHashSet(["*"])))
      result.requireAuth = true
    of "--allowed-host":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --allowed-host")
      result.allowedHosts.add(args[i].strip())
    of "--allowed-ip":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --allowed-ip")
      result.allowedIps.add(args[i].strip())
    of "--allow-insecure-no-auth":
      result.allowInsecureNoAuth = true
    of "--allow-system-actions":
      result.allowSystemActions = true
    of "--no-approval-popup":
      result.noApprovalPopup = true
    of "--power-grace-ms":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --power-grace-ms")
      result.powerGraceMs = max(250, parseInt(args[i]))
    of "--audit-log":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --audit-log")
      result.auditLogPath = args[i]
      result.noAuditLog = false
    of "--no-audit-log":
      result.noAuditLog = true
    of "--format":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --format")
      let f = args[i].toLowerAscii()
      if f notin ["jpeg", "png", "webp_lossy", "webp_lossless"]:
        raise newException(ValueError, "Invalid --format: " & f)
      result.defaultFormat = f
    of "--quality":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --quality")
      result.defaultQuality = clamp(parseInt(args[i]), 1, 100)
    of "--max-width":
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for --max-width")
      result.defaultMaxWidth = max(160, parseInt(args[i]))
    else:
      raise newException(ValueError, "Unknown CLI flag: " & a)
    inc i

  # Automatically allow binding host header when HTTP binds a non-loopback IP/hostname.
  if result.transport == tmHttp and not isLoopbackHost(result.host):
    result.allowedHosts.add(result.host)
    result.allowedHosts.add(result.host & ":*")
    if not result.requireAuth and not result.allowInsecureNoAuth:
      result.requireAuth = true

proc usageText*(): string =
  """computer_use_mcp — Single-binary Windows desktop MCP server (Nim v2)

Options:
  --transport stdio|http       Transport mode (default: stdio)
  --host <addr>                HTTP bind address (default: 127.0.0.1)
  --port <num>                 HTTP port (default: 8765)
  --path <path>                MCP HTTP endpoint path (default: /mcp)
  --token <secret>             Full-access Bearer token (HTTP)
  --token-env <VAR>            Load Bearer token from environment variable
  --token-file <path>          Load scoped tokens JSON array
  --generate-token             Generate a CSPRNG Bearer token (printed to stderr)
  --allowed-host <pattern>     Add allowed Host/Origin wildcard pattern (repeatable)
  --allowed-ip <pattern>       Add allowed client IP wildcard pattern (repeatable)
  --allow-insecure-no-auth     Allow non-loopback HTTP without auth (NOT recommended)
  --allow-system-actions       Expose direct power tools (lock/sleep/hibernate/reboot/shutdown)
  --no-approval-popup          Do not show desktop popup for 6-digit approval codes (stderr only)
  --power-grace-ms <ms>        Delay before executing approved power action (default: 1500)
  --audit-log <path>           Append-only JSONL audit log path
  --no-audit-log               Disable audit logging
  --format jpeg|png|webp_lossy|webp_lossless  Default capture format (default: jpeg)
  --quality <1-100>            Default lossy quality (default: 78)
  --max-width <px>             Default max capture width (default: 1280)
  -h, --help                   Show this help text
"""
