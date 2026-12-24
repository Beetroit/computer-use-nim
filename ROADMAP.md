# Roadmap

Public roadmap for `computer-use-nim` — a fast, hair-accurate, single-binary Windows Computer Use MCP server ecosystem in **Nim 2.4 (`--mm:orc --threads:on`)**.

> **Formatting convention:** Sections and checklist items are intentionally **unnumbered** so new sections and tasks can be inserted anywhere with minimal git diffs.

---

## Vision & Design Principles

- **Single native binary:** Zero Python virtualenvs, zero runtime DLL bundles, instant startup, drop-in deployment onto any Windows PC (including remote hosts behind PiKVM or RustDesk).
- **Structured before visual:** Always prefer deterministic, low-token APIs before falling back to screenshots and pixel coordinates:
  - Native APIs / shell / filesystem / Office COM (Excel, Word, PowerPoint)
  - Windows UI Automation (compact numbered element refs, diffs, pixel-exact `uia_click_ref`, direct control patterns)
  - Browser DOM / CDP (future milestone)
  - GPU visual capture + hardware dirty rects + batched input + vector/`PT_PEN` injection (fallback for canvas apps and uninstrumented UIs)
- **Open-source reusable Nim libraries:** One standalone GitHub repository / Nimble package per layer.
- **Local and remote parity:** The exact same binary runs over `stdio` for local agents and over authenticated, gzip-compressed Streamable HTTP across a Tailscale/LAN connection for remote Windows control.
- **Fail-safe and secure by default:** Loopback-only binding unless explicitly configured, scoped auth, auth rate limiting, privacy blocklists, UNC path blocking by default, interactive-session execution, secret-redacting audit logging, lock-free emergency hotkey, and violent mouse-shake human takeover.
- **Separate Stealth Voice HUD:** Real-time voice & translucent capture-excluded HUD lives in its own sibling repository (`..\computer-use-hud`) so the MCP server stays lean, pure, and fast.

---

## Repository Architecture

One standalone GitHub repository / Nimble package per layer:

- **`nim-mcp`** — Spec-current MCP server library (`2025-03-26` / `2025-06-18` Streamable HTTP + stdio) built on `mummyx` + `zippy` smart gzip.
- **`nim-wincap`** — Windows GPU screen capture (DXGI Desktop Duplication + lazy D3D11 Video Processor GPU scaling + hardware dirty rects + GDI fallback) and image encoding (native WIC JPEG/PNG default + opt-in pure-Nim WebP via `-d:withWebp`).
- **`nim-winuia`** — Ergonomic, leak-free Windows UI Automation library (RAII `ComPtr`, lazy cached tree walking, compact ref snapshots + diffs, control patterns, UIA event waiting, modal detection).
- **`nim-winoffice`** — STA-isolated Microsoft Office COM automation library (Excel, Word, PowerPoint) with bulk `SAFEARRAY` transfers, path sandboxing, popup watchdog, PDF export, and guaranteed cleanup.
- **`computer-use-nim` (this repo)** — Single-binary Windows desktop MCP server composing all four libraries plus Win32 input/batching, vector/`PT_PEN` drawing, contour extraction, Raw Input shake takeover, lock-free hotkeys, system/power actions, auth, privacy rules, and audit logging.
- **`computer-use-hud` (planned sibling repo)** — Optional standalone Stealth Voice HUD driving `computer_use_mcp` over persistent HTTP keep-alive or stdio.

---

## Completed Milestones

### MCP Transport & Security Library (`nim-mcp`)

- [x] Spec-current MCP JSON-RPC 2.0 core supporting Streamable HTTP (`2025-03-26` / `2025-06-18`) and `stdio` transports with zero runtime DLLs (no `std/re` / PCRE).
- [x] Clean `stdio` framing: structured logs strictly to `stderr`, mutex-protected `stdout` writes with explicit `flushFile(stdout)` and `maxLineBytes` guard.
- [x] Client notification routing (`notifications/initialized`, `notifications/cancelled` with bounded `MaxCancelledIds = 4096`).
- [x] Full MCP tool metadata: `ToolAnnotations`, `isError`, `TextContent`, `ImageContent`, `category`/`tags`/`ToolFilterFn`.
- [x] Scope-filtered `tools/list` with sorted scope-key caching and invalidation (`unregisterTool`, `setToolFilter`, `invalidateToolsCache`).
- [x] Thread-safe Streamable HTTP on `mummyx`: configurable endpoint path (default `/mcp`), `Mcp-Session-Id` tracking behind explicit locks, `maxSessions` (`503`), `strictSessions` (`404`), cross-token `DELETE` guard (`403`), and per-request SSE streaming for progress updates.
- [x] Smart HTTP `gzip` compression via `zippy` (skips inline base64 images > 8 KB), `maxBodyBytes` (`413`), `nosniff`, `Referrer-Policy: no-referrer`, exact allowed `Origin` reflection + `Vary: Origin` + `Access-Control-Expose-Headers: Mcp-Session-Id`.
- [x] Security middleware: loopback default, CSPRNG Bearer tokens with constant-time compare, `clientLabel` propagation, capability scopes, hardened `Host`/`Origin` DNS-rebinding guards (rejects `"null"` & `@` userinfo), and `AuthRateLimiter` (`429` + `Retry-After`).
- [x] Protocol compliance tests (5/5 suites passing).

### GPU Capture & Encoding Library (`nim-wincap`)

- [x] DXGI Desktop Duplication capture with lazy D3D11 Video Processor GPU crop/downscale (`acquireScaled`) and automatic GDI `BitBlt` fallback.
- [x] Hardware dirty rectangles (`GetFrameDirtyRects`) and fast strided `frameHash64` (FNV-1a) + `computeDeltaCrop` planning.
- [x] Zero double-grab settle pipeline via `encodeExistingFrame` and DXGI-driven `waitForSettle`.
- [x] Optimized CPU downscaling (exact 2×/3× integer box + precomputed X span arrays, 64-bit alpha fill, `newSeqUninitialized`).
- [x] Cached thread-local `IWICImagingFactory` with zero-copy `32bppBGR` JPEG encode (default `format = ifJpeg`).
- [x] Pure-Nim WebP disabled by default and opt-in via `-d:withWebp` (~372 KB binary savings on default builds).
- [x] Physical-pixel coordinate grid and hollow `msBracket` click markers.
- [x] Measured 4K (`3840x2160`) release benchmarks: downscale `82 ms -> 43 ms`, WIC JPEG `q=78` `26 ms -> 9 ms`, full `captureAndEncode (1280 JPEG)` **`58 ms`**.

### Windows UI Automation Library (`nim-winuia`)

- [x] RAII `ComPtr[T]`, `BSTR` / `VARIANT` helpers, and typed `HRESULT` error mapping.
- [x] Lazy child expansion in `takeSnapshot` with `compactProps`, leaf-control skip, and leaf-only cache request at `maxDepth`.
- [x] Strengthened password redaction (clears `name` on `ctEdit` and `helpText`).
- [x] Incremental `SnapshotDiff` / `diffSnapshots` / `formatSnapshotDiff` and `resolveRefNode` / `previousForHwnd` / `close()`.
- [x] Core control patterns with verified state readback (`Invoke`, `Toggle`, `Value`, `SelectionItem`, `Scroll`, `ExpandCollapse`, `Text`) and pixel-exact `resolveClickPoint(el, fallbackRect)`.
- [x] Event listeners (`WindowOpened`) and modal dialog detection.

### Office COM Automation Library (`nim-winoffice`)

- [x] Dedicated STA worker thread with typed request/response channels, `DisplayAlerts = false`, timeouts, `COM_FullRelease()`, and tracked PID cleanup.
- [x] Security hardening: `oeInvalidHandle`, `oePathDenied`, `allowUncPaths = false`, canonical `allowedRoots` directory-boundary `validateOfficePath`.
- [x] Zero-COM `IsWindowEnabled` pre-check and cached thread-local `UiaClient` in `worker.nim`.
- [x] Excel COM (2D `SAFEARRAY` read/write, formulas, tables, charts with `anchorCell` + `moveChart`, copy range/chart, PDF export), Word COM (headings, paragraphs, tables, `PasteSpecial`, TOC update, PDF export), and PowerPoint COM (slides, `.pptx`/PDF export).

### Main Desktop Server (`computer-use-nim`)

- [x] Release build optimization (`--exceptions:goto --panics:on -ffunction-sections -fdata-sections -Wl,--gc-sections -s`) with 3 verified variants: default (`1.85 MB`), lean `-d:noOffice` (`1.51 MB`), and `-d:withWebp` (`2.22 MB`).
- [x] Lock-free `WH_KEYBOARD_LL` hotkey engine (SPSC ring buffer, `<5 µs` hook latency, zero locks/allocs/callbacks inside hook), `ralt` default with AltGr `LCtrl` suppression, live remapping via CLI, JSON, and `get_hotkeys`/`set_hotkeys`.
- [x] Win32 Raw Input (`WM_INPUT` + `RIDEV_INPUTSINK` on `HWND_MESSAGE`) violent mouse-shake human takeover (filters `hDevice != nil`, ignores synthetic `SendInput`, triggers even when cursor is pinned at monitor edge).
- [x] Virtual-desktop-safe top-left corner failsafe (`virtualLeft`/`virtualTop`, safe on negative-left dual monitors) and universal `failsafe.checkAndGuard()` across all mutating screen, window, UIA, Office, and system tools.
- [x] Hair-accurate input: `syncWindowMessageLoop` (`WM_NULL`) on `clickAt` and `dragBetweenDetailed`, `SM_CXDRAG` breakaway ramp, `try/finally` button release, chunked cancellable `typeUnicodeText` (`\t -> VK_TAB`), COM-free `clipboardSetText`.
- [x] Vector drawing & vision: SVG `d` parser, adaptive De Casteljau flattening, corner-preserving resampling, pooled persistent `HSYNTHETICPOINTERDEVICE` (`PT_PEN` pressure/tilt), Canny contour extraction with Gaussian blur + sub-pixel NMS + gap-bridging, single-pass `downscaleFrame`, `mode: "full"|"auto"|"delta"` capture, `loupe_at`, `get_screen_state`, `wait_for_screen_change`, `find_color`, sparse `sample_pixels`, expanded `run_actions`, and pixel-exact `uia_click_ref`.
- [x] Security & privacy: scoped approval tools (`request_system_action`/`confirm_system_action` require `["input"]`), detached `CreateThread` approval popup with `WDA_EXCLUDEFROMCAPTURE` set before `ShowWindow`, `--private-app`/`--default-privacy` foreground blocklist, UNC path rejection by default, real `ctx.clientLabel` audit logging, and `--profile core|desktop|office|creative|all` tool filtering.
- [x] Portable test suite paths (`getTempDir() / "cu_nim_test"`) and 9/9 test suites passing.

---

## Planned: Stealth Voice HUD (`..\computer-use-hud` — Separate Repo)

A dedicated, zero-bloat companion repository so `computer_use_mcp.exe` stays purely MCP-focused:

- [ ] **Pluggable `RealtimeProvider` interface** supporting multiple live input sources:
  - Gemini Live API (`v1beta BidiGenerateContent`, with `--discover-models` for live model discovery & hot-swapping)
  - OpenAI Realtime API
  - Generic local WebSocket / named-pipe bridge (bring your own STT/LLM/TTS or local agent)
- [ ] **Native Win32 Direct2D Stealth Overlay:**
  - `WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE` (100% click-through, never steals focus)
  - `WDA_EXCLUDEFROMCAPTURE` ON by default — invisible to screen shares, recordings, AND the agent's own screenshots
  - Ghost action reticle / bezier trail preview / UIA highlight box during actions
  - In-HUD inline approval cards for power/destructive actions
- [ ] **Single-owner input & audio:**
  - Launches `computer_use_mcp.exe --no-hooks` and owns the single Raw Input shake detector + lock-free hotkey pump (`ralt` PTT, `ralt+v` toggle screen-share visibility, `ralt+h` toggle click-through vs interactive, `ralt+m` cycle model, `ralt+esc` interrupt)
  - Native Windows WASAPI capture/playback with AEC for full-duplex barge-in
  - Persistent WinHTTP keep-alive MCP bridge (zero per-call TLS handshakes)
- [ ] **Cross-device voice orchestration:** Control multiple Windows PCs over Tailscale from a single HUD.

---

## Future / Deferred Milestones

- [ ] **Browser automation (CDP attach):** Attach directly to an already-open Chrome/Edge session via Chrome DevTools Protocol to reuse logged-in accounts with low-cost DOM snapshots.
- [ ] **Optional static `libwebp` backend (`-d:useLibwebp`):** Fast native C WebP encoding if ultra-small payloads are needed at low latency.
- [ ] **`Windows.Graphics.Capture` (WGC) backend:** Per-window GPU capture even for occluded or minimized windows.
- [ ] **Native Windows OCR (`Windows.Media.Ocr` WinRT):** Zero-dependency local OCR fallback for canvas apps, PDFs, and legacy Win32 windows with empty UIA trees.
- [ ] **`nim-chronos` + BearSSL native TLS backend:** Re-evaluate optional native HTTPS transport once `nim-chronos` supports Nim 2.4+ cleanly.
- [ ] **Headless Office file writers:** Optional `.xlsx` / `.docx` / `.pptx` read/write for Windows hosts without Microsoft Office installed.
