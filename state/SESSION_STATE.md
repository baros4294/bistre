# Session State (Bistre)

Updated: 2026-12-14
Branch: `main`

## Current Milestone
Releasing Bistre `v2.5.0` from master handoff Waves W0–W7:
- W0 (`24a042b`): External brand scrub across 21 files + `THIRD_PARTY_NOTICES.md`.
- W1 (`6ee64f8`): Unified tokens (`BistreBreakpoints`, `BistreRadius`), shared UI primitives, dead-code pruning, `TermuxBridge`/`CrashRecorder`/`bistre-crypto` hardening.
- W2 (`e91c75b`): Child-env scrubbing, 42-entry `BLOCKED_OPEN_EXTENSIONS` parity, `grant_scope`/symlink/vault hardening, `catch_unwind`, raw-radius/breakpoint AST lint.
- W3 (`5db6e5d`): OKLCH/APCA/CVD palette solver + High Contrast, 120 Hz streaming Markdown fast paths, EN/VI/AR `FuzzySearchIndex`.
- W4 (`228816d`): 4-profile haptics, A11y/RTL fixes, 6-form Arabic CLDR plurals, Android/Windows/Linux OS parity.
- W5 (`e387b53`): Salience compaction, frozen-prefix KV-cache fixes, Schema v15 `agent_run_chunks` + `StreamingWalCheckpointer`, 24/8/2 MiB `UnifiedMobileCacheManager` & `AdaptiveThreadWindowLoader`.
- W6 (`c623ce3`): `tokio::sync::watch` cancellation (zero busy polling), `reqwest` gzip/brotli + HTTP/2 keepalive, Android AOT profiles (`profileinstaller:1.4.0`), Dart/Kotlin leak fixes, `TickerMode` background pause.
- W7 (`683b227`): Selective CI planner (`ci_planner.py`), layered rust-cache policies, Linux AppStream metadata, SSRF proptest.

## Next Actions
1. Run full local verification (`just check-all`, `just dead-code --strict`, `just ui-gallery`).
2. Commit `v2.5.0` release prep, push `main`, and verify GitHub CI -> `release-tag.yml` -> GitHub Release `v2.5.0`.
