## CLI configuration parser, scoped token-file loader, privacy/path policies,
## remappable hotkeys, violent mouse-shake takeover config, and defaults.

import std/[json, os, sets, strutils]
import nim_mcp/security
import ./[hotkeys, shake_detector]

const DefaultPrivacyApps* = ["1password", "bitwarden", "keepass", "windows security", "lastpass", "dashlane"]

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
    defaultShotMode*: string   ## full | auto | delta
    toolProfile*: string       ## core | desktop | office | creative | all
    noHooks*: bool
    cornerFailsafe*: bool
    enableGzip*: bool
    maxBodyBytes*: int
    privateApps*: seq[string]
    allowUncPaths*: bool
    allowedPaths*: seq[string]
    hotkeys*: seq[HotkeyBinding]
    shakeConfig*: ShakeConfig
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
    defaultShotMode: "full",
    toolProfile: "all",
    noHooks: false,
    cornerFailsafe: true,
    enableGzip: true,
    maxBodyBytes: 16 * 1024 * 1024,
    privateApps: @[],
    allowUncPaths: false,
    allowedPaths: @[],
    hotkeys: defaultHotkeyBindings(),
    shakeConfig: defaultShakeConfig(),
    showHelp: false,
    generatedToken: ""
  )

proc loadTokenFile*(path: string): seq[ScopedToken] =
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
    template needVal(): string =
      inc i
      if i >= args.len: raise newException(ValueError, "Missing value for " & a)
      args[i]

    case a
    of "-h", "--help":
      result.showHelp = true
      return
    of "--transport":
      let v = needVal().toLowerAscii()
      case v
      of "stdio": result.transport = tmStdio
      of "http": result.transport = tmHttp
      else: raise newException(ValueError, "Invalid --transport value (expected stdio or http): " & v)
    of "--host":
      result.host = needVal().strip()
    of "--port":
      result.port = parseInt(needVal())
      if result.port < 1 or result.port > 65535:
        raise newException(ValueError, "Invalid port: " & $result.port)
    of "--path":
      result.path = needVal().strip()
    of "--token":
      let tok = needVal().strip()
      if tok.len == 0: raise newException(ValueError, "--token cannot be empty")
      result.tokens.add(ScopedToken(label: "cli", token: tok, scopes: toHashSet(["*"])))
      result.requireAuth = true
    of "--token-env":
      let varName = needVal()
      let tok = getEnv(varName).strip()
      if tok.len == 0:
        raise newException(ValueError, "Environment variable '" & varName & "' is empty or unset.")
      result.tokens.add(ScopedToken(label: "env:" & varName, token: tok, scopes: toHashSet(["*"])))
      result.requireAuth = true
    of "--token-file":
      for t in loadTokenFile(needVal()):
        result.tokens.add(t)
      result.requireAuth = true
    of "--generate-token":
      let tok = generateToken(32)
      result.generatedToken = tok
      result.tokens.add(ScopedToken(label: "generated", token: tok, scopes: toHashSet(["*"])))
      result.requireAuth = true
    of "--allowed-host":
      result.allowedHosts.add(needVal().strip())
    of "--allowed-ip":
      result.allowedIps.add(needVal().strip())
    of "--allow-insecure-no-auth":
      result.allowInsecureNoAuth = true
    of "--allow-system-actions":
      result.allowSystemActions = true
    of "--no-approval-popup":
      result.noApprovalPopup = true
    of "--power-grace-ms":
      result.powerGraceMs = max(250, parseInt(needVal()))
    of "--audit-log":
      result.auditLogPath = needVal()
      result.noAuditLog = false
    of "--no-audit-log":
      result.noAuditLog = true
    of "--format":
      let f = needVal().toLowerAscii()
      if f notin ["jpeg", "png", "webp_lossy", "webp_lossless"]:
        raise newException(ValueError, "Invalid --format: " & f)
      result.defaultFormat = f
    of "--quality":
      result.defaultQuality = clamp(parseInt(needVal()), 1, 100)
    of "--max-width":
      result.defaultMaxWidth = max(160, parseInt(needVal()))
    of "--shot-mode":
      let m = needVal().toLowerAscii()
      if m notin ["full", "auto", "delta"]:
        raise newException(ValueError, "Invalid --shot-mode (expected full, auto, or delta): " & m)
      result.defaultShotMode = m
    of "--profile":
      let p = needVal().toLowerAscii()
      if p notin ["core", "desktop", "office", "creative", "all"]:
        raise newException(ValueError, "Invalid --profile (expected core, desktop, office, creative, or all): " & p)
      result.toolProfile = p
    of "--no-hooks":
      result.noHooks = true
    of "--no-corner-failsafe":
      result.cornerFailsafe = false
    of "--no-gzip":
      result.enableGzip = false
    of "--max-body-mb":
      result.maxBodyBytes = max(1, parseInt(needVal())) * 1024 * 1024
    of "--private-app":
      let pa = needVal().strip().toLowerAscii()
      if pa.len > 0 and pa notin result.privateApps:
        result.privateApps.add(pa)
    of "--default-privacy":
      for pa in DefaultPrivacyApps:
        if pa notin result.privateApps:
          result.privateApps.add(pa)
    of "--allow-unc-paths":
      result.allowUncPaths = true
    of "--allow-path":
      let ap = needVal().strip()
      if ap.len > 0:
        result.allowedPaths.add(ap)
    of "--failsafe-hotkey":
      result.hotkeys.upsertBinding(parseHotkeyBinding("failsafe_trip", needVal(), mode = hkmTrigger))
    of "--hotkey":
      result.hotkeys.upsertBinding(parseHotkeyAssignment(needVal()))
    of "--hotkey-config":
      result.hotkeys = loadHotkeyConfigFile(needVal(), result.hotkeys)
    of "--no-mouse-shake":
      result.shakeConfig.enabled = false
    of "--shake-cycles":
      result.shakeConfig.minCycles = parseInt(needVal())
      result.shakeConfig = sanitizeShakeConfig(result.shakeConfig)
    of "--shake-min-px":
      result.shakeConfig.minSwingPx = parseInt(needVal())
      result.shakeConfig = sanitizeShakeConfig(result.shakeConfig)
    of "--shake-window-ms":
      result.shakeConfig.maxWindowMs = parseInt(needVal())
      result.shakeConfig = sanitizeShakeConfig(result.shakeConfig)
    else:
      raise newException(ValueError, "Unknown CLI flag: " & a)
    inc i

  if result.transport == tmHttp and not isLoopbackHost(result.host):
    result.allowedHosts.add(result.host)
    result.allowedHosts.add(result.host & ":*")
    if not result.requireAuth and not result.allowInsecureNoAuth:
      result.requireAuth = true

proc usageText*(): string =
  """computer_use_mcp — Single-binary Windows desktop MCP server (Nim 2.4+)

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
  --format jpeg|png|webp_lossy|webp_lossless  Default capture format (default: jpeg; WebP requires -d:withWebp)
  --quality <1-100>            Default lossy quality (default: 78)
  --max-width <px>             Default max capture width (default: 1280)
  --shot-mode full|auto|delta  Default post-action/screenshot mode (default: full)
  --profile core|desktop|office|creative|all  Filter advertised tool schemas (default: all)
  --no-gzip                    Disable HTTP gzip compression for JSON responses
  --max-body-mb <MB>           Max HTTP request body size (default: 16)
  --no-hooks                   Disable global keyboard/Raw Input hooks (for external HUD ownership)
  --no-corner-failsafe         Disable virtual top-left corner cursor failsafe
  --failsafe-hotkey <spec>     Emergency failsafe hotkey (default: ctrl+alt+shift+esc)
  --hotkey <action>=<spec>     Map hotkey (e.g. voice_ptt=ralt, failsafe_trip=ralt+esc) (repeatable)
  --hotkey-config <path>       Load JSON hotkey mapping file
  --no-mouse-shake             Disable Raw Input violent left-right mouse-shake takeover
  --shake-cycles <n>           Left-right shake cycles to steal control (default: 2)
  --shake-min-px <px>          Minimum horizontal swing distance in counts/px (default: 90)
  --shake-window-ms <ms>       Max time window for violent shake in ms (default: 850)
  --private-app <substr>       Block capture/UIA/clipboard while matching app is foreground (repeatable)
  --default-privacy            Enable built-in password-manager privacy blocklist
  --allow-unc-paths            Allow UNC (\\server\share) paths in launch_app and Office tools
  --allow-path <dir>           Restrict Office/file access to directory subtree (repeatable)
  -h, --help                   Show this help text
"""
