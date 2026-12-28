<p align="center">
  <img src="apps/bistre_app/assets/icons/bistre-icon.svg" width="80" height="80" alt="Bistre icon" />
</p>

<h1 align="center">Bistre</h1>

<p align="center">
  Local-first, zero-telemetry AI client for Windows, Linux, and Android.<br/>
  One pure-Rust engine paired with a pure-Widgets Flutter shell.
</p>

<p align="center">
  <a href="#download">Download</a> ·
  <a href="https://github.com/baros4294/bistre/releases">Releases</a> ·
  <a href="CHANGELOG.md">v2.8.0 Changelog</a> ·
  <a href="https://github.com/baros4294/bistre/actions/workflows/ci.yml">CI</a> ·
  <a href="LICENSE">MIT License</a>
</p>

[![Bistre desktop 1080p60 walkthrough with pointer interactions: Warm Sepia welcome, searchable model picker, live thinking and streamed reply, LaTeX math, GFM tables, Mermaid diagrams, inline find and global search, live voice transcripts, Studio Workbench, Command Palette and Settings, and Warm Dark theme](https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-desktop.png)](https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-60fps.mp4)

Desktop (1920x1080, 60 fps): [Watch 1080p60 MP4 demo](https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-60fps.mp4) ([direct MP4](https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-60fps.mp4))

[![Bistre mobile 1080p60 portrait walkthrough with touch tracking: Warm Sepia welcome, searchable model picker, live thinking and streamed reply, LaTeX math, GFM tables, Mermaid diagrams, inline find and global search, live voice transcripts, Studio Workbench, Command Palette and Settings, and Warm Dark theme](https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-mobile.png)](https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-mobile-60fps.mp4)

Mobile (1080x2340, 60 fps): [Watch mobile 1080p60 MP4 demo](https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-mobile-60fps.mp4) ([direct MP4](https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-mobile-60fps.mp4))

## Download

Signed updates are verified offline in **Settings > Data**.

| Platform | Direct download | Additional formats | Notes |
|---|---|---|---|
| Windows (`x64`) | [Installer (`-setup.exe`)](https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-windows-x64-setup.exe) | [Portable `.zip`](https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-windows-x64.zip), [SHA-256](https://github.com/baros4294/bistre/releases/download/v2.8.0/sha256sums-windows-x64.txt) | Per-user install, native Win11 DWM frame (unsigned; SmartScreen may prompt) |
| Android (`arm64-v8a`) | [APK (`.apk`)](https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-android-arm64.apk) | [SHA-256](https://github.com/baros4294/bistre/releases/download/v2.8.0/sha256sums-android-arm64.txt) | 16 KB ELF alignment, Keystore vault, foreground service for live runs |
| Linux (`x64`) | [AppImage (`.AppImage`)](https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-linux-x64.AppImage) | [`.deb`](https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-linux-x64.deb), [`.rpm`](https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-linux-x64.rpm), [`.tar.gz`](https://github.com/baros4294/bistre/releases/download/v2.8.0/bistre-v2.8.0-linux-x64.tar.gz), [SHA-256](https://github.com/baros4294/bistre/releases/download/v2.8.0/sha256sums-linux-x64.txt) | Native Wayland/X11 with active-scoped background daemon |

**Platform ABI policy (v2.8.0):** Windows (`x64`), Linux (`x64`), and Android (`arm64-v8a` only, preserving 16 KB page alignment and strict APK size budgets). **macOS and iOS are unsupported in v2.8.0.**

## What's Inside

- **Local-first privacy & Wallet Shield:** SQLite WAL storage with FTS5 search stays on your device, requests default to stateless mode (`store: false`), API keys live encrypted in OS keystores, and integer `MoneyMicros` spending limits halt runs before a daily or per-chat cap is exceeded.
- **Multi-provider Rust engine:** Connect OpenAI, Google Gemini, Anthropic, OpenRouter, local servers, or custom OpenAI-compatible endpoints over a 16 ms delta-coalesced `dart:ffi` bridge with multi-key rotation and self-healing retries.
- **Living Folio pure-Widgets UI:** Built directly on `package:flutter/widgets.dart` with zero Material/Cupertino kits or webviews. Ships with four light/dark presets (`Warm Sepia`, `Deep Sepia`, `Warm Dark`, `Pure Black`), offline LaTeX math, GFM tables, Mermaid diagrams, 200% text scaling, and full RTL (`en`, `vi`, `ar`).
- **Studio Workbench & Diff Review:** Track live agent runs, background tasks, and workspace files in Studio, compare forked replies side-by-side with inline diff highlighting, and rewind turns in one tap.
- **Tools, MCP, and structured context:** Pull files, git diffs, memory, threads, and MCP toolsets into any turn with `@` mentions, trigger workflows with `/` commands or the Command Palette, track multi-step plans in the Shared Todo Ledger, and gate MCP tools with per-tool approval rules (`Ask`, `Allow`, `Off`).

## Architecture

One pure-Rust core owns state, projection, protocols, storage, budgeting, tools, and cryptography. The Flutter shell stays thin glass (`Semantics`, IME, GPU canvas).

```text
apps/bistre_app               Thin Flutter glass (Semantics, IME, GPU canvas; zero HTTP, SQL, or domain logic)
crates/bistre-ffi             Direct dart:ffi C ABI bridge and 16 ms delta coalescing (IPC-only on desktop)
crates/bistre-ipc-client      Desktop Named Pipe / Unix domain socket mux client and daemon relaunch
crates/bistre-core            Providers, SSE, tokenizer, compaction, tools, MCP, Wallet Shield
crates/bistre-storage         Single-writer SQLite WAL actor, canonical Schema v1, FTS5 search
crates/bistre-crypto          Offline Ed25519 signature verification and OS secret vault traits
crates/bistre-protocol        Shared domain types, MoneyMicros, and typed DiagnosticKey codes
crates/bistre-protocol-macros Zero-dependency proc-macro crate for settings schema attributes
crates/bistre-daemon          Active-scoped desktop daemon (IPC, housekeeping, OS sleep guard)
```

[Architecture](docs/ARCHITECTURE.md) · [Providers & Agent](docs/PROVIDERS_AND_AGENT.md) · [UI Design System](docs/UI_DESIGN.md) · [CI & Release](docs/CI_AND_RELEASE.md)

## Development

Prerequisites: Rust `1.100.1` (`rust-toolchain.toml`), Flutter `3.50.1` (`.github/workflows/ci.yml`), Android NDK `30.0.16248370` (for Android), and `just`.

```bash
# Run desktop app in debug mode (uses isolated .bistre-dev/ storage)
cd apps/bistre_app && flutter run -d windows   # or -d linux

# Run all formatting, guard, lint, i18n, Rust, and Flutter checks
just check-all

# Regenerate the deterministic 1080p60 README walkthroughs and hero PNGs
just demo-mp4
```

See [`CONTRIBUTING.md`](CONTRIBUTING.md) for the full workflow, version bumps (`just version` / `just bump`), and translation instructions.

## Localization & Governance

- **Localization:** Hot-loadable ICU catalogs live in [`l10n/catalog/`](l10n/catalog/) (`en`, `vi`, RTL `ar`). Add a locale by copying `en.bistre-l10n.json` and running `just i18n-gen && just i18n-check`.
- **Governance:** [Security](SECURITY.md) · [Contributing](CONTRIBUTING.md) · [Engineering Invariants](AGENTS.md) · [MIT License](LICENSE) · [Third-Party Notices](THIRD_PARTY_NOTICES.md)
