# Session State (Bistre)

Updated: 2026-12-13
Branch: `feat/v2.4.0-persistent-mode-mobile-guard`

## Current Milestone
Preparing release `v2.4.0`:
- Phase 0A (Starter-kit merge): Done (`AGENTS.md`, `docs/STACK.md`, `DESIGN.md`, `docs/DESIGN_TOKENS.md`, `CLAUDE.md`, `.cursor/rules/ui-design.mdc`, `skills/*`, `scripts/agent-check.sh`, `.githooks/pre-commit`).
- Phase 0B (Structural Ponytail guards & AST lint): Done (`bistre_forbid_bare_tap_gesture`, `quality_gates.dart`, `dead_code_audit.dart` strict Dart/Rust/L10n scan, retired 1,000-LOC / 10,000-char caps).
- Phase 0C (Lean CI & dead-code pruning): Done (deleted `version-bump.yml`, rewrote `ci.yml`, deduplicated `release.yml`, narrowed 58 `bistre-core` modules to `pub(crate)`, deleted dead Rust/Dart widgets, icons, and L10n keys).
- Phases 1-2 (Universal `Act | Plan` modes & Persistent Mode): Done (`continuation.rs`, `RunDisposition`, `RunStatus::Incomplete`, bounded auto-continuation, `continue_turn`, `GoalStatus::Stopped`, 4 wire tests; 534/534 Rust tests pass).
- Phase 3 (Borderless activity timeline, Markdown peek, unified duration formatter): Done (`formatDuration` rolling `s -> m -> h -> d`, live Markdown peek + zero-`saveLayer` top fade, single streaming header, ICU-pluralized summary + `N actions`, bottom `Collapse`).
- Phase 4 (Mobile ergonomics & `QuillInput` placeholder fix): Done (`kPhoneBreakpoint = 720`, `AnchoredPopoverRegistry`, bezel-scoped gestures using `onHorizontalDragDown`, phone composer/header/message layout, `QuillInput` eager `_wasEmpty` init).
- Phase 5 (UI Polish, 2-Step Mobile Settings Nav, OTA Deduplication & `wallet_local_first` Removal): Done (removed `wallet_local_first` across Rust/FFI/Flutter/L10n/specs + added Privacy heading; deduplicated OTA top banner/toast/installing label and unified download+reinstall progress bar; fixed `QuillInput` multi-line placeholder wrapping, `BistreDropdown.preferAbove`, centered API key eye icon, single-line stored key row, 2-step phone master-detail nav for Providers/Assistants/Projects, 1-row tinted phone composer tray, Thinking levels checkmark chips, MCP segmented transport + uniform actions, labeled Scheduled tasks, Bistre's skills layout, localized Title-Case syntax themes, quiet `BistreStatusNote` OK states, balanced `BistreActionBar` grids, and ICU pluralization).

## Next Actions
1. Bump version to `2.4.0` (`just bump 2.4.0`) and update `changelog.md`.
2. Commit in clean Conventional Commits layers when requested by the user.
