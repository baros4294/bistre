<div align="center">

<a href="#showcase">
  <img src="apps/bistre_app/assets/icons/bistre-icon.svg" width="96" height="96" alt="Bistre pure-vector fountain nib and open folio icon" />
</a>

<h1>Bistre</h1>

<p>
  <strong>Local-first, zero-telemetry AI chat and coding agent workbench for Windows, Linux, and Android.</strong><br />
  One pure-Rust engine paired with a tactile pure-Widgets Flutter UI (zero Material, Cupertino, or webview).
</p>

<p>
  <a href="https://github.com/baros4294/bistre/releases/latest">
    <img src="https://img.shields.io/github/v/release/baros4294/bistre?label=release&color=8A5A2B&labelColor=2A211A&style=flat-square" alt="Latest release" />
  </a>
  <a href="https://github.com/baros4294/bistre/actions/workflows/ci.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/baros4294/bistre/ci.yml?branch=main&label=CI&color=4E6E52&labelColor=2A211A&style=flat-square" alt="CI status" />
  </a>
  <a href="#download">
    <img src="https://img.shields.io/badge/platforms-Windows%20%7C%20Linux%20%7C%20Android-6E533B?labelColor=2A211A&style=flat-square" alt="Platforms: Windows, Linux, Android" />
  </a>
  <a href="SECURITY.md">
    <img src="https://img.shields.io/badge/telemetry-zero-4E6E52?labelColor=2A211A&style=flat-square" alt="Zero telemetry" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-8A5A2B?labelColor=2A211A&style=flat-square" alt="MIT License" />
  </a>
</p>

<p>
  <a href="#download">Download</a> ·
  <a href="#showcase">Showcase</a> ·
  <a href="#capabilities">Capabilities</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="CHANGELOG.md">v3.4.0 Changelog</a> ·
  <a href="docs/ARCHITECTURE.md">Docs</a>
</p>

</div>

---

<a id="showcase"></a>

## Showcase

<div align="center">

<a href="https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-60fps.mp4">
  <img src="https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-desktop.png" alt="Bistre desktop 1080p60 walkthrough: Bistre Atelier Light workspace, branch compare, LaTeX math, GFM tables, Mermaid diagrams, searchable model picker, split-diff tool approvals, live voice captions, Studio Workbench, Command Palette, Settings, and candlelit Dark theme" width="100%" />
</a>

<p>
  <strong>Desktop (1920x1080, 60 fps)</strong> ·
  <a href="https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-60fps.mp4">Watch 1080p60 MP4 demo</a> ·
  <a href="https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-60fps.mp4">Direct MP4</a>
</p>

</div>

<br />

<table>
  <tr>
    <td width="340" align="center" valign="middle">
      <a href="https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-mobile-60fps.mp4">
        <img src="https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-mobile.png" width="300" alt="Bistre mobile 1080p60 portrait walkthrough: wrapped code line numbers, composer tools sheet, Pocket Hub, LaTeX math, tables, Mermaid diagrams, branch compare, split-diff tool approvals, live voice captions, Settings, and candlelit Dark theme" />
      </a>
    </td>
    <td valign="middle">
      <h3>First-Class Android &amp; Portrait Craft</h3>
      <p>
        Built natively for one-handed portrait ergonomics instead of shrinking a desktop window.
      </p>
      <ul>
        <li><strong>Unified Drafting Deck:</strong> Compact icon-only Context Ring, dictation, live voice, and sculpted 3D bronze Send orb within thumb reach.</li>
        <li><strong>Wrapped Code &amp; Diff Line Numbers:</strong> Compact logical line-number gutters stay aligned on wrapped lines across code blocks and tool approval diffs.</li>
        <li><strong>Pocket Hub &amp; Tools Sheet:</strong> Dedicated portrait hub for chats, assistants, and Act/Plan mode toggles with <code>&gt;= 44 dp</code> touch targets.</li>
        <li><strong>In-Process Rust Engine:</strong> Ships one single-process <code>arm64-v8a</code> library with 16 KB ELF alignment, Android Keystore vault, native notification audio, signed offline OTA checks, and foreground run persistence.</li>
      </ul>
      <p>
        <strong>Mobile (1080x2340, 60 fps)</strong> ·
        <a href="https://github.com/baros4294/bistre/blob/assets/demos/bistre-demo-mobile-60fps.mp4">Watch mobile 1080p60 MP4 demo</a> ·
        <a href="https://raw.githubusercontent.com/baros4294/bistre/assets/demos/bistre-demo-mobile-60fps.mp4">Direct MP4</a>
      </p>
    </td>
  </tr>
</table>

---

<a id="download"></a>

## Download

| Platform | Packages | Checksums &amp; Runtime Notes |
|---|---|---|
| **Windows (`x64`)** | [Installer (`-setup.exe`)](https://github.com/baros4294/bistre/releases/download/v3.4.0/bistre-v3.4.0-windows-x64-setup.exe) · [Portable `.zip`](https://github.com/baros4294/bistre/releases/download/v3.4.0/bistre-v3.4.0-windows-x64.zip) | [SHA-256](https://github.com/baros4294/bistre/releases/download/v3.4.0/sha256sums-windows-x64.txt) · Per-user install with native Win11 DWM frame (unsigned; SmartScreen may prompt) and active-scoped daemon. |
| **Linux (`x64`)** | [AppImage](https://github.com/baros4294/bistre/releases/download/v3.4.0/bistre-v3.4.0-linux-x64.AppImage) · [`.deb`](https://github.com/baros4294/bistre/releases/download/v3.4.0/bistre-v3.4.0-linux-x64.deb) · [`.rpm`](https://github.com/baros4294/bistre/releases/download/v3.4.0/bistre-v3.4.0-linux-x64.rpm) · [`.tar.gz`](https://github.com/baros4294/bistre/releases/download/v3.4.0/bistre-v3.4.0-linux-x64.tar.gz) | [SHA-256](https://github.com/baros4294/bistre/releases/download/v3.4.0/sha256sums-linux-x64.txt) · Native Wayland/X11 bundle built against glibc 2.31+ with active-scoped daemon. |
| **Android (`arm64-v8a`)** | [APK (`.apk`)](https://github.com/baros4294/bistre/releases/download/v3.4.0/bistre-v3.4.0-android-arm64.apk) | [SHA-256](https://github.com/baros4294/bistre/releases/download/v3.4.0/sha256sums-android-arm64.txt) · 16 KB ELF alignment, Android Keystore vault, signed offline OTA verification, native notification audio, and foreground service. |

> [!NOTE]
> Verify signed desktop and Android direct updates offline with `minisign` in **Settings > Data** (Android direct APKs also verify against the pinned release signing certificate via the OS installer).
>
> **Platform ABI policy (v3.4.0):** Windows (`x64`), Linux (`x64`), and Android (`arm64-v8a` only, preserving 16 KB page alignment and APK size budgets). **macOS and iOS are unsupported in v3.4.0.**

---

<a id="capabilities"></a>

## Capabilities

| | |
|---|---|
| **Bistre Atelier Tactile UI**<br />Built directly on `package:flutter/widgets.dart` with zero Material, Cupertino, or webview layers. Features 3-plane tactile materiality (analytic rounded-rectangle bookplates, SDF carved instrument wells, carved-at-rest drafting deck that lifts on hover and focus, milled brass switches, crimson-wax Stop and bronze Send orbs), critically damped zero-bounce motion, streamlined `System`, `Light`, and `Dark` themes, and a 100% pure-vector icon system. | **Local-First Privacy &amp; Wallet Shield**<br />All threads, DAG branches, and FTS5 indexes stay in a local single-writer SQLite WAL database. Requests default to stateless mode (`store: false`), API keys stay encrypted in OS keystores, and integer `MoneyMicros` caps halt runs before daily or per-chat budgets can be exceeded. |
| **Native Multi-Provider Rust Engine**<br />Connect OpenRouter, OpenAI, Anthropic, Google Gemini, local servers, or custom OpenAI-compatible endpoints over native OS HTTP/2 (`WinHTTP` and `libcurl`), speculative mid-stream and subagent parallel read-only tool prefetch, 100% binary DTO IPC, multi-key rotation, and bounded retries. | **Studio Workbench, Diffs &amp; MCP**<br />Track live agent runs, background tasks, and workspace files in Studio. Inspect compact line-numbered split diffs and approve tool calls inline, compare sibling branches side by side, rewind turns in one tap, attach `@` context mentions, run `/` commands, and gate MCP tools (`Ask`, `Allow`, `Off`). |
| **Voice, Offline STT &amp; Rich Rendering**<br />Talk hands-free with raw zero-base64 PCM16 live voice capture, dictate privately via built-in offline desktop speech-to-text, play shared native audio sessions, and read offline LaTeX math plaques, GFM tables, and interactive Mermaid diagrams inline. | **WCAG 2.2 AA Accessibility &amp; i18n**<br />Verified across 200% text scaling, high-contrast mode, keyboard-only focus rings, modal focus traps, and full directional RTL layout across English (`en`), Vietnamese (`vi`), and Arabic (`ar`) hot-loadable ICU catalogs. |

---

<a id="architecture"></a>

## Architecture

One pure-Rust core owns state, projection, protocols, storage, budgeting, tools, and cryptography. The Flutter shell stays a thin UI layer (`Semantics`, IME, GPU canvas).

```mermaid
flowchart LR
  UI["Flutter Pure-Widgets UI\n(Semantics, IME, GPU Canvas)"]
  FFI["bistre-ffi\n(dart:ffi C ABI, 16 ms coalesce)"]
  IPC["bistre-ipc-client\n(Named Pipe / Unix Socket)"]
  Daemon["bistre-daemon\n(Active-Scoped Desktop Daemon)"]
  Core["bistre-core\n(Agent Loop, Prefetch, Providers, MCP, Wallet Shield)"]
  Storage["bistre-storage\n(SQLite WAL, Covering DAG, FTS5)"]
  Platform["bistre-platform\n(WinHTTP / libcurl HTTP/2, Audio, STT)"]
  Security["bistre-crypto + bistre-ota\n(OS Vault, Offline Minisign OTA)"]

  UI --> FFI
  FFI -- Desktop --> IPC --> Daemon --> Core
  FFI -- Android in-process --> Core
  Core --> Storage
  Core --> Platform
  Core --> Security
```

<details>
<summary><strong>Workspace Crate Map (12 crates + bistre-tool)</strong></summary>

| Path | Responsibility |
|---|---|
| `apps/bistre_app` | Thin pure-Widgets Flutter UI layer (`Semantics`, IME, GPU canvas; zero HTTP, SQL, or domain logic) |
| `crates/bistre-ffi` | Direct `dart:ffi` C ABI bridge and 16 ms delta coalescing (IPC-only on desktop, in-process on Android) |
| `crates/bistre-ipc-client` | Desktop Named Pipe / Unix domain socket mux client and daemon relaunch |
| `crates/bistre-daemon` | Active-scoped desktop daemon (binary IPC, housekeeping, OS sleep guard) |
| `crates/bistre-core` | Agent loop, speculative read-only tool prefetch, providers, SSE, MCP, live voice, Wallet Shield |
| `crates/bistre-platform` | OS-native HTTP/2 transport (`WinHTTP`, `libcurl`, Android JNI), desktop audio, local offline STT |
| `crates/bistre-catalog` | Provider model discovery, pricing hydration, and capability metadata |
| `crates/bistre-storage` | Single-writer SQLite WAL actor, `WITHOUT ROWID` `dag_edges`, canonical Schema v1, FTS5 search |
| `crates/bistre-ota` | Offline `minisign-verify` format-1 signed OTA manifest verification and release CLI |
| `crates/bistre-crypto` | Offline Ed25519 signature verification and OS secret vault traits |
| `crates/bistre-runtime` | Shared Tokio task spawning, bounded concurrency, and lifecycle helpers |
| `crates/bistre-protocol` | Shared domain types, binary IPC codecs, `MoneyMicros`, and typed `DiagnosticKey` codes |
| `crates/bistre-protocol-macros` | Zero-dependency proc-macro crate for settings schema attributes |

</details>

<p>
  <strong>Reference Docs:</strong>
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="docs/PROVIDERS_AGENT.md">Providers &amp; Agent</a> ·
  <a href="docs/UI_DESIGN.md">UI Design System</a> ·
  <a href="docs/CI_RELEASE.md">CI &amp; Release</a>
</p>

---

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

## Localization and Governance

- **Localization:** Hot-loadable ICU catalogs live in [`l10n/catalog/`](l10n/catalog/) (`en`, `vi`, RTL `ar`). Add a locale by copying `en.bistre-l10n.json` and running `just i18n-gen && just i18n-check`.
- **Governance:** [Security](SECURITY.md) · [Contributing](CONTRIBUTING.md) · [Engineering Invariants](AGENTS.md) · [MIT License](LICENSE) · [Third-Party Notices](THIRD_PARTY_NOTICES.md)
