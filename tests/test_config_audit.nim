## Unit tests for CLI config parsing, token files, and secret-redacting JSONL audit logging.

import std/[json, os, sets, strutils, unittest]
import ../src/cu_server/[config, audit]

const ScratchDir = "C:/Users/beetr/Documents/Tech/Personal/ComputerUse/scratch/cu_nim_test"

suite "computer-use-nim config & audit":
  test "parseCliArgs defaults and explicit flags":
    let d = defaultServerConfig()
    check d.transport == tmStdio
    check d.host == "127.0.0.1"
    check d.port == 8765
    check not d.allowSystemActions
    check d.defaultFormat == "jpeg"
    check d.defaultQuality == 78

    let cfg = parseCliArgs([
      "--transport", "http",
      "--host", "100.64.0.10",
      "--port", "9001",
      "--path", "/agent",
      "--generate-token",
      "--allowed-host", "*.ts.net:*",
      "--allowed-ip", "100.*",
      "--allow-system-actions",
      "--power-grace-ms", "2000",
      "--format", "png"
    ])
    check cfg.transport == tmHttp
    check cfg.host == "100.64.0.10"
    check cfg.port == 9001
    check cfg.path == "/agent"
    check cfg.requireAuth
    check cfg.generatedToken.len == 64
    check "*.ts.net:*" in cfg.allowedHosts
    check "100.64.0.10:*" in cfg.allowedHosts
    check "100.*" in cfg.allowedIps
    check cfg.allowSystemActions
    check cfg.powerGraceMs == 2000
    check cfg.defaultFormat == "png"

  test "loadTokenFile reads scoped tokens":
    createDir(ScratchDir)
    let tf = ScratchDir / "tokens.json"
    writeFile(tf, $(%*[
      {"label": "reader", "token": "tok_r", "scopes": ["read"]},
      {"label": "admin", "token": "tok_a", "scopes": ["read", "input", "office", "system"]}
    ]))
    let cfg = parseCliArgs(["--token-file", tf])
    check cfg.tokens.len == 2
    check cfg.tokens[0].label == "reader"
    check "read" in cfg.tokens[0].scopes
    check "system" notin cfg.tokens[0].scopes
    check "system" in cfg.tokens[1].scopes

  test "audit logger redacts sensitive fields and writes valid JSONL":
    createDir(ScratchDir)
    let logPath = ScratchDir / "audit_test.jsonl"
    if fileExists(logPath): removeFile(logPath)
    let logger = newAuditLogger(logPath, enabled = true)
    logger.record("admin", "type_text", "ok", 14, %*{
      "text": "my-secret-password",
      "x": 100,
      "approval_code": "482910"
    })
    let content = readFile(logPath).strip()
    check "my-secret-password" notin content
    check "482910" notin content
    let parsed = parseJson(content)
    check parsed["tool"].getStr() == "type_text"
    check parsed["client"].getStr() == "admin"
    check parsed["args"]["x"].getInt() == 100
    check parsed["args"]["text"].getStr().startsWith("[REDACTED")
