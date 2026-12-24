# computer-use-nim

A fast, hair-accurate, single-binary Windows desktop automation MCP server built in **Nim 2.4 (`--mm:orc --threads:on`)**.

Zero Python virtualenvs. Zero Node runtime. Zero external DLL bundles. Compiles to a stripped **1.85 MB** native `.exe` (**1.51 MB** lean without Office COM) and drives Windows through a 3-tier automation stack:

1. **Tier 1 — Office COM (`nim-winoffice`)**: STA-isolated Excel, Word, and PowerPoint automation with bulk 2D `SAFEARRAY`s, formulas, charts, `PasteSpecial`, PDF export, path sandboxing, and guaranteed owned-PID cleanup.
2. **Tier 2 — Windows UI Automation (`nim-winuia`)**: Lazy cached tree walking, compact numbered element refs, incremental `diff` snapshots, pixel-exact `uia_click_ref`, verified control patterns, event waiters, and modal dialog detection.
3. **Tier 3 — DXGI GPU Capture + Hair-Accurate Input (`nim-wincap` + Win32)**: Lazy D3D11 GPU scaling, hardware dirty rects, `mode: "auto" | "delta" | "full"` frame elision, 1:1 `loupe_at` zoom, `WM_NULL` UI-stall sync, `SM_CXDRAG` breakaway drag ramps, SVG/Bézier vector drawing, Canny contour extraction, and native Windows `PT_PEN` pressure/tilt injection.

---

## Measured Benchmarks (4K `3840×2160`, `-d:release`)

| Operation | Baseline | Optimized |
|---|---:|---:|
| CPU downscale (`3840×2160 → 1280×720`) | 82 ms | **43 ms** |
| WIC JPEG encode (`q=78`) | 26 ms | **9 ms** |
| Full `captureAndEncode` (1280 JPEG) | ~190 ms | **58 ms** |
| Pure-Nim WebP lossy (opt-in `-d:withWebp`) | 1,800 ms | 1,800 ms (65 KB) |
| Pure-Nim WebP lossless (opt-in `-d:withWebp`) | 2,357 ms | 2,357 ms (604 KB) |

### Release Binary Variants

| Variant | Build Flag | Size | Includes |
|---|---|---:|---|
| **Default** | `-d:release` | **1,944,064 B (1.85 MB)** | WIC JPEG/PNG, full Office + UIA + Vector/`PT_PEN` + HTTP gzip |
| **Lean Remote** | `-d:release -d:noOffice` | **1,582,080 B (1.51 MB)** | Everything except Office COM (353 KB smaller) |
| **WebP Opt-In** | `-d:release -d:withWebp` | **2,324,992 B (2.22 MB)** | Adds pure-Nim VP8/VP8L WebP encoder (+372 KB) |

---

## Build from Source

Requires **Nim 2.4+** and MinGW-w64 GCC on Windows:

```powershell
# Default build (WIC JPEG/PNG, Office + UIA + Vector)
nim c -d:release -o:bin\computer_use_mcp.exe src\computer_use_mcp.nim

# Lean remote build (no Office COM)
nim c -d:release -d:noOffice -o:bin\computer_use_mcp_lean.exe src\computer_use_mcp.nim

# Opt-in pure-Nim WebP build
nim c -d:release -d:withWebp -o:bin\computer_use_mcp_webp.exe src\computer_use_mcp.nim
```

> Pass `--path:` flags for sibling repos (`nim-mcp`, `nim-wincap`, `nim-winuia`, `nim-winoffice`) and Nimble deps (`winim`, `mummyx`, `zippy`, etc.) if not installed globally via Nimble.

---

## Universal MCP Client Setup

### Local `stdio` (Claude Desktop, Cursor, VS Code, Claude Code)

**Claude Desktop** (`%APPDATA%\Claude\claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "computer-use": {
      "command": "C:\\path\\to\\computer_use_mcp.exe",
      "args": ["--default-privacy", "--shot-mode", "auto"]
    }
  }
}
```

**Claude Code**:

```powershell
claude mcp add computer-use -- C:\path\to\computer_use_mcp.exe --default-privacy --shot-mode auto
```

**Cursor** (`.cursor/mcp.json`) / **VS Code** (`.vscode/mcp.json`):

```json
{
  "mcpServers": {
    "computer-use": {
      "command": "C:\\path\\to\\computer_use_mcp.exe",
      "args": ["--profile", "all", "--shot-mode", "auto"]
    }
  }
}
```

### Remote Streamable HTTP (Cross-Device Windows Control)

Run on the **target Windows PC** (inside the interactive desktop session — **never** Session 0):

```powershell
# Tailscale (recommended) — prints CSPRNG Bearer token to stderr
.\computer_use_mcp.exe `
  --transport http `
  --host 100.x.y.z `
  --port 8765 `
  --generate-token `
  --allowed-host "*.ts.net:*" `
  --allowed-ip "100.*" `
  --default-privacy `
  --shot-mode auto
```

For **scoped multi-device tokens**, pass `--token-file tokens.json`:

```json
[
  { "label": "observer", "token": "tok_read_only", "scopes": ["read"] },
  { "label": "laptop",   "token": "tok_operator",  "scopes": ["read", "input", "office"] },
  { "label": "admin",    "token": "tok_full",      "scopes": ["read", "input", "office", "system"] }
]
```

Connect from a remote MCP client:

```json
{
  "mcpServers": {
    "remote-win": {
      "url": "http://100.x.y.z:8765/mcp",
      "headers": { "Authorization": "Bearer YOUR_TOKEN" }
    }
  }
}
```

For stdio-only clients connecting to a remote host, bridge via `mcp-remote`:

```json
{
  "mcpServers": {
    "remote-win": {
      "command": "npx",
      "args": [
        "-y", "mcp-remote",
        "https://your-pc.tailnet.ts.net/mcp",
        "--header", "Authorization: Bearer YOUR_TOKEN"
      ]
    }
  }
}
```

### Web & Cloud MCP Clients (HTTPS Required)

Expose the authenticated local HTTP listener over HTTPS using **Tailscale Funnel** or **Cloudflare Tunnel**:

```powershell
# Option A: Tailscale Serve (tailnet-only HTTPS) or Funnel (public HTTPS)
tailscale serve --bg 8765
# Option B: Cloudflare Tunnel
cloudflared tunnel --url http://127.0.0.1:8765
```

Pass `--allowed-host "*.ts.net:*"` or `--allowed-host "*.trycloudflare.com:*"` so DNS-rebinding checks accept the tunneled `Host` and `Origin` headers. Smart HTTP `gzip` compression is enabled by default (skips inline base64 images > 8 KB).

---

## Tool Profiles & Overview (**85 Tools**)

Use `--profile core|desktop|office|creative|all` to trim advertised tool schemas and save context tokens:

- **Screen & Perception:** `screenshot` (`mode: "full" | "auto" | "delta"`, `region`, `monitor`, physical grid), `loupe_at` (1:1 native zoom), `get_screen_state`, `wait_for_screen_change`, `find_color`, `sample_pixels`, `get_cursor_pos`, `extract_contours` (Gaussian + sub-pixel Canny + gap-bridging to SVG `d`).
- **Input & Vector Drawing:** `click`, `click_and_type`, `move`, `drag` (`WM_NULL` sync + `SM_CXDRAG` ramp + mid-drag cancel), `scroll`, `type_text`, `press_key`, `draw_path` (SVG `d` + Bézier/arcs + pooled `PT_PEN` pressure/tilt), `run_actions` (multi-step batch with transaction-scoped held keys/buttons).
- **Windows & Clipboard:** `list_windows`, `list_monitors`, `get_active_window`, `focus_window` (4-step escalation), `move_window`, `window_control`, `launch_app`, `wait_for_window`, `clipboard_get`, `clipboard_set`, `get_hotkeys`, `set_hotkeys`, `get_status`.
- **UI Automation (`nim-winuia`):** `uia_snapshot` (lazy cached refs + `diff`), `uia_click_ref` (pixel-exact click from UIA rect), `uia_invoke`, `uia_toggle`, `uia_set_value`, `uia_select`, `uia_expand`, `uia_scroll`, `uia_read_text`, `uia_wait_window`, `uia_detect_modals`, `uia_dismiss_modal`.
- **Office COM (`nim-winoffice`, omitted with `-d:noOffice`):**
  - Excel: `excel_open`, `excel_create_workbook`, `excel_open_workbook`, `excel_read_range`, `excel_write_range`, `excel_set_formula`, `excel_calculate`, `excel_create_table`, `excel_create_chart` (`anchor_cell`), `excel_move_chart`, `excel_copy_range`, `excel_copy_chart`, `excel_save`, `excel_export_pdf`, `excel_close`.
  - Word: `word_open`, `word_create_document`, `word_append_heading`, `word_append_paragraph`, `word_append_table`, `word_paste_special`, `word_read_text`, `word_replace_all`, `word_update_toc`, `word_save`, `word_export_pdf`, `word_close`.
  - PowerPoint: `ppt_open`, `ppt_create_presentation`, `ppt_add_slide`, `ppt_paste_clipboard`, `ppt_set_notes`, `ppt_save`, `ppt_export_pdf`, `ppt_close`.
- **System & Power Actions:** `request_system_action`, `confirm_system_action`, `cancel_pending_power_action`, plus direct `lock_workstation` / `sleep_pc` / `hibernate_pc` / `reboot_pc` / `shutdown_pc` (only registered with `--allow-system-actions` and `system` scope).

---

## Security, Privacy & Failsafes

- **Violent Mouse-Shake Takeover (Raw Input `WM_INPUT`):** Shake the physical mouse left-right ≥ 2 times to immediately steal back control and abort active input/drags/strokes. Ignores synthetic `SendInput` events (`hDevice == nil`) and works even when the cursor is slammed against a monitor edge.
- **Lock-Free Remappable Hotkeys (`WH_KEYBOARD_LL`):** SPSC ring buffer inside the hook (< 5 µs, zero locks/allocs/callbacks). Default bindings: `ralt` (`voice_ptt`, with AltGr `LCtrl` suppression), `ralt+m` (`model_cycle`), `ralt+esc` (`voice_interrupt`), `ctrl+alt+shift+esc` (`failsafe_trip`). Remap via `--hotkey`, `--hotkey-config`, or `set_hotkeys`.
- **Virtual-Desktop-Safe Corner Failsafe:** Moving to the outermost top-left corner of the virtual desktop (`virtualLeft`, `virtualTop`) trips the failsafe without false-triggering at `(0, 0)` on negative-left dual-monitor layouts.
- **Universal Failsafe Enforcement:** Every mutating screen, window, UIA, Office, and system tool checks `failsafe.checkAndGuard()`.
- **Approval-Gated System Actions:** Direct power tools are omitted from `tools/list` by default. `request_system_action` / `confirm_system_action` require the `input` scope and verify a single-use 6-digit CSPRNG code shown in a capture-excluded Win32 popup (`WDA_EXCLUDEFROMCAPTURE` set before `ShowWindow`).
- **Foreground Privacy Rules:** Pass `--default-privacy` (password-manager blocklist) or repeatable `--private-app <substr>` to block screenshots, UIA reads, and `clipboard_get` whenever a sensitive app is in the foreground.
- **Path Sandboxing & UNC Guard:** UNC paths (`\\server\share`) are blocked by default in `launch_app` and Office tools (`--allow-unc-paths` to opt in); `--allow-path <dir>` restricts Office access to specific directory subtrees.
- **Audit Logging & Rate Limiting:** Append-only JSONL audit log records real authenticated token labels (`ctx.clientLabel`) while redacting sensitive fields (`token`, `secret`, `password`, `code`, `text`, `value`, `content`, `data`, `clipboard`). HTTP auth failures trigger `429` + `Retry-After`.

---

## CLI Reference

| Flag | Default | Description |
|---|---|---|
| `--transport stdio\|http` | `stdio` | Transport mode |
| `--host <addr>` / `--port <n>` / `--path <p>` | `127.0.0.1` / `8765` / `/mcp` | HTTP bind config |
| `--token` / `--token-env` / `--token-file` / `--generate-token` | — | HTTP Bearer auth |
| `--allowed-host <pat>` / `--allowed-ip <pat>` | loopback | Wildcard DNS-rebinding & IP allowlist |
| `--allow-insecure-no-auth` | off | Allow non-loopback HTTP without auth (not recommended) |
| `--allow-system-actions` | off | Register direct power tools |
| `--no-approval-popup` / `--power-grace-ms <ms>` | popup on / `1500` | Approval UX & grace delay |
| `--audit-log <path>` / `--no-audit-log` | enabled | JSONL audit log |
| `--format jpeg\|png\|webp_lossy\|webp_lossless` | `jpeg` | Default image format (`webp_*` requires `-d:withWebp`) |
| `--quality <1-100>` / `--max-width <px>` | `78` / `1280` | Capture compression defaults |
| `--shot-mode full\|auto\|delta` | `full` | Frame-elision / delta crop mode |
| `--profile core\|desktop\|office\|creative\|all` | `all` | Filter advertised MCP tools |
| `--no-gzip` / `--max-body-mb <MB>` | gzip on / `16` | HTTP payload settings |
| `--no-hooks` / `--no-corner-failsafe` | hooks & corner on | Disable hooks for external HUD ownership |
| `--failsafe-hotkey` / `--hotkey` / `--hotkey-config` | `ctrl+alt+shift+esc` / `ralt` | Remappable global hotkeys |
| `--no-mouse-shake` / `--shake-cycles` / `--shake-min-px` / `--shake-window-ms` | on / `2` / `90` / `850` | Raw Input shake detector tuning |
| `--default-privacy` / `--private-app <substr>` | off | Foreground privacy blocklist |
| `--allow-unc-paths` / `--allow-path <dir>` | UNC off | File & Office path guards |

---

## Companion Stealth Voice HUD (Planned)

A separate sibling repository (**`computer-use-hud`**) is planned to keep this MCP server ultra-lean while adding a capture-excluded Direct2D floating pill (`WDA_EXCLUDEFROMCAPTURE` + ghost action reticles), full-duplex WASAPI voice I/O, and a pluggable `RealtimeProvider` interface (Gemini Live with `--discover-models`, OpenAI Realtime, or custom local WebSocket/pipe bridge). See [ROADMAP.md](ROADMAP.md) for the full design.

## Deployment

See [deploy/README_DEPLOY.md](deploy/README_DEPLOY.md) for interactive-session Task Scheduler setup (never Session 0 Windows Service).

## License

MIT
