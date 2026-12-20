# Deploying `computer_use_mcp.exe` (Local & Remote Tailscale)

## Why Interactive Session (Never Session 0 Windows Service)

Windows blocks desktop capture, `SendInput`, and UI Automation inside Session 0 services. Always run `computer_use_mcp.exe` inside your logged-in desktop session via Task Scheduler (`LogonType Interactive`).

## Recommended Tailscale Setup

1. Copy the single stripped `computer_use_mcp.exe` onto the target Windows PC.
2. Create a scoped token file (e.g. `C:\ProgramData\computer-use-mcp\tokens.json`):
   ```json
   [
     { "label": "agent", "token": "<run --generate-token>", "scopes": ["read", "input", "office"] }
   ]
   ```
3. Run [install_logon_task.ps1](install_logon_task.ps1):
   ```powershell
   .\install_logon_task.ps1 -ExePath C:\Tools\computer_use_mcp.exe -BindHost 100.x.y.z -Port 8765 -TokenFile C:\ProgramData\computer-use-mcp\tokens.json -Elevated
   ```
4. Optionally terminate TLS via `tailscale serve`:
   ```powershell
   tailscale serve --bg 8765
   ```
5. Keep PiKVM/RustDesk strictly for out-of-band recovery (BIOS, wake, Windows lock screen).

## Notes on `-AllowSystemActions`

Leave `-AllowSystemActions` off unless you want direct `sleep_pc` / `reboot_pc` / `shutdown_pc` tools exposed. When off, agents can still call `request_system_action`, and you read the single-use 6-digit approval code from `stderr` or the capture-excluded popup (`WDA_EXCLUDEFROMCAPTURE`).
