# computer-use-nim

Single-binary Windows desktop automation MCP server in **Nim** (`--mm:orc --threads:on`) composing:

- **`nim-mcp`** — Spec-current MCP (`2025-06-18` / `2025-03-26`) over `stdio` or authenticated Streamable HTTP (`mummyx`)
- **`nim-wincap`** — DXGI Desktop Duplication + dirty rects + GDI fallback + WIC JPEG/PNG + optional pure-Nim WebP
- **`nim-winuia`** — Cached UIA snapshots with integer refs, verified patterns, event waiters, modal detection
- **`nim-winoffice`** — STA-isolated Excel, Word, PowerPoint COM with bulk 2D `SAFEARRAY`s, PDF export, and owned-PID cleanup

## Quick Start

```powershell
# Local stdio (default)
.\computer_use_mcp.exe

# Remote Streamable HTTP (Tailscale) with generated CSPRNG Bearer token
.\computer_use_mcp.exe --transport http --host 100.x.y.z --port 8765 --generate-token --allowed-host "*.ts.net:*"
```

## System Actions Security

Direct power tools (`lock_workstation`, `sleep_pc`, `hibernate_pc`, `reboot_pc`, `shutdown_pc`) are **omitted** from `tools/list` unless `--allow-system-actions` is passed (and HTTP tokens hold the `system` scope). When the flag is off, `get_status` advertises them as `approval_required`, and agents can call `request_system_action` -> human reads the 6-digit single-use code (printed to `stderr` and shown in a capture-excluded Win32 popup via `WDA_EXCLUDEFROMCAPTURE`) -> `confirm_system_action`.

## Emergency Failsafe

- Move the mouse to the top-left corner (`x <= 2, y <= 2`), **or**
- Press **`Ctrl+Alt+Shift+Esc`** (also cancels any pending power action).

## Deployment

See [deploy/README_DEPLOY.md](deploy/README_DEPLOY.md) for interactive-session Task Scheduler setup (never Session 0 Windows Service).

## License

MIT
