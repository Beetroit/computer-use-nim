# Package
version       = "0.1.0"
author        = "Daniel Obiorah"
description   = "Single-binary Windows desktop MCP server in Nim composing nim-mcp, nim-wincap, nim-winuia, nim-winoffice, Win32 input/clipboard/batching, hardware failsafe, audit logging, and approval-gated system power actions."
license       = "MIT"
srcDir        = "src"
bin           = @["computer_use_mcp"]

# Dependencies
requires "nim >= 2.2.0"
requires "winim >= 4.0.0"
requires "nim_mcp >= 0.1.0"
requires "nim_wincap >= 0.1.0"
requires "nim_winuia >= 0.1.0"
requires "nim_winoffice >= 0.1.0"
