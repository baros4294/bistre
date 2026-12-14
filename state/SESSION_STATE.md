# Session State (Bistre)

Updated: 2026-12-14
Branch: `main`

## Current Milestone
Session 2A complete: zero-bypass anti-AI-slop local guard built ahead of Sessions 2B–2E.
- Unified AOT `bistre_guard` binary (`just guard`, ~5.9s warm) folding in `bistre_i18n` and `scripts/agent-check.sh` (deleted; `AGENT_ALLOW_GATE_EDIT` permanently banned).
- `.guard/policy.lock.json` locks SHA-256 hashes of all 69 guard/lint/hook/config files + numeric/shrinking ratchets (`max_files_per_dir=25`, `max_file_lines=450`, `AGENTS.md<=70`, root `.md` allowlist, 9 pre-2B AST baseline entries); interactive human TTY `just policy-rehash` only.
- `tools/bistre-lint-ast` (`syn`) replaces `rustProdPart()` truncation and `isRustTestModule()` heuristics and enforces all 6 Rust AST safety/perf checks.
- Hardened `clippy.toml`, `Cargo.toml`, `deny.toml`, and all 13 `bistre_lints` rules (import-prefix resolution, silent catch/catchError, zero-action `FocusableActionDetector`, `BorderRadiusDirectional`/`.all`, `FolioController` extensions, feature `*Sync` I/O, undisposed resources, async `ValueNotifier` lifecycle, `CustomPainter.paint` `.isFinite`).
- Fixed `legacyPartOfAllowlist` (pruned 6 stale/non-part-of entries + fail on drift) and `dead_code_audit.dart` (removed nonexistent `bistre_app.dart`, added non-widget classes, fixed self-matching basename bug).
- `.githooks/pre-commit` inspects staged index blobs only; `.githooks/pre-push` enforces `just check-all`, mandatory real FFI test on `crates/**` changes, and HMAC-SHA256 tree-SHA receipt.

## Next Actions
1. Proceed to Sessions 2B–2E under the active zero-bypass guard, burning down the pre-2B shrinking allowlists.
