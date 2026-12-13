# Session State (Bistre)

Updated: 2026-12-13
Branch: `feat/v2.4.0-persistent-mode-mobile-guard`

## Current Milestone
Preparing release `v2.4.0`:
- Phase 0A (Starter-kit merge): Done (`AGENTS.md`, `docs/STACK.md`, `DESIGN.md`, `docs/DESIGN_TOKENS.md`, `CLAUDE.md`, `.cursor/rules/ui-design.mdc`, `skills/*`, `scripts/agent-check.sh`, `.githooks/pre-commit`).
- Phase 0B (Structural Ponytail guards & AST lint): Done (`bistre_forbid_bare_tap_gesture`, `quality_gates.dart`, `dead_code_audit.dart` strict Dart/Rust/L10n scan, retired 1,000-LOC / 10,000-char caps).
- Phase 0C (Lean CI & dead-code pruning): Done (deleted `version-bump.yml`, rewrote `ci.yml`, deduplicated `release.yml`, narrowed 58 `bistre-core` modules to `pub(crate)`, deleted dead Rust/Dart widgets, icons, and L10n keys).
- Phases 1-2 (Universal `Act | Plan` modes & Persistent Mode): Done (`continuation.rs`, `RunDisposition`, `RunStatus::Incomplete`, bounded auto-continuation, `continue_turn`, `GoalStatus::Stopped`, 4 wire tests; 534/534 Rust tests pass).
- Phase 3 (OpenCode timeline, Markdown peek, unified duration formatter): Done (`formatDuration` rolling `s -> m -> h -> d`, live Markdown peek + zero-`saveLayer` top fade, single streaming header, ICU-pluralized summary + `N actions`, bottom `Collapse`).
- Phase 4 (Mobile ergonomics & `QuillInput` placeholder fix): Done (`kPhoneBreakpoint = 720`, `AnchoredPopoverRegistry`, bezel-scoped gestures using `onHorizontalDragDown`, phone composer/header/message layout, `QuillInput` eager `_wasEmpty` init).

## Next Actions
1. Bump version to `2.4.0` (`just bump 2.4.0`) and update `changelog.md`.
2. Run `just fmt`, `./scripts/agent-check.sh` (full `just check-all` + `just dead-code --strict`), and `just ui-gallery` (visually inspect PNGs).
3. Commit in clean Conventional Commits layers, open PR, merge via `gh pr merge --rebase` once CI passes, and verify `release-tag.yml` + `release.yml` publish `v2.4.0`.
