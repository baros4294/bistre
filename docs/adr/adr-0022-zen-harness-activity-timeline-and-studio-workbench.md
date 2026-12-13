# ADR-0022: Focused AI Harness, Borderless Activity Timeline, Collapsible Studio Workbench, and Non-Blocking Desktop Dictation

- Status: Accepted
- Deciders: Bistre owner

## Context
Accumulated features across v1.x expanded Bistre past a focused AI chat and agent harness into overlapping surfaces:
1. A full fiction and roleplay subsystem (`ADR-0015`: Story Bible, CCv3/`.charx` cards, Lorebook V3, Manuscript canvas, regex pipeline, `Write` mode) added over 4,300 lines of core and UI code, a dedicated Settings tab, a Studio tab, and a fourth top bar above chats.
2. Built-in utility tools (`calc_eval`, `dice_roll`, `todo_write`) and half-wired switches (`ThreadMode::Translate`, `HarnessProfile::MinimalShell`, single-prompt `BatchJob`, `AppSettings.retry_watchdog_max_wait_secs`) increased code size and exposed broken defaults (`todo_write` showed `Allow` in Settings while core treated it as `Off`).
3. `UnifiedThinkingToolDrawer` nested up to four bordered cards, leaked internal tool names (`web_search`, `web_fetch`, `skill_load`, `agent_delegate`), numbered every thought (`Thought #1`) expanded in place, dumped raw stdout for `glob`/`grep`/`web_search`, rendered raw JSON for pending `edit` approvals, and did not display images read by tools.
4. The Studio panel hid active work behind a fuzzy-searchable 5-tab dropdown (`_StudioTabSwitcher`) with empty placeholder tabs and a permanent `Keep awake` card.
5. Windows desktop dictation called `dictation_thread_.join()` synchronously on the Win32/Flutter platform thread while legacy SAPI 5 tore down an active recognizer without `SPRST_INACTIVE_WITH_PURGE`, freezing the window on repeat clicks and reporting `null` as "No speech detected"; Linux showed the microphone button with no backend.
6. CI left `CARGO_INCREMENTAL` enabled on ephemeral runners, compiled `bistre-ffi` twice in debug across `rust-fortress` and `flutter-ffi-roundtrip`, built Linux profile mode twice in `flutter-desktop`, and uploaded all 164 gallery PNGs even when zero scenes changed.

## Decision
1. Focus on an AI chat and agent harness (KISS):
   - Supersede `ADR-0015` and remove Story Studio, Roleplay, `World Book & Cards`, `ManuscriptCanvas`, and `ThreadMode::Write` from Rust core, FFI, and Flutter UI. Keep Schema v7 story tables dormant in `bistre-storage` under Expand-Contract so `N-1` binaries remain compatible with existing databases.
   - Remove `calc_eval`, `dice_roll`, `todo_write`, `ThreadMode::Translate`, `HarnessProfile::MinimalShell`, single-prompt `BatchJob` UI/core, and the unexposed `AppSettings.retry_watchdog_max_wait_secs` FFI field (replaced by core constant `RETRY_WATCHDOG_MAX_WAIT_SECS = 1800` with serde backward compatibility).
   - Collapse Settings from 12 tabs to 7 focused pages: `Providers & Keys` (with `Default Models` integrated), `Assistants`, `Projects`, `Appearance & Language` (folding `Language` and desktop `Shortcuts` in, tucking rarely changed toggles behind `More display options`), `Safety & Budget`, `Agent, Tools & Schedules` (consolidating workspace folders, tool permissions, MCP, skills, sleep survival, and scheduled tasks), and `Updates & Storage`.
2. Borderless consequence-ranked activity timeline:
   - Replace nested drawer cards with one flush disclosure trigger and a 1 px start-edge vertical guide rail when expanded.
   - Name collapsed groups by consequence priority (`edit` > `run` > `tool` > `explore`, e.g., `Edited tools.rs · 2 commands, 5 reads`), and render thoughts-only turns directly as a single collapsible `Thought Xs` row.
   - Use plain localized tool names everywhere (`Read`, `Glob`, `Grep`, `List`, `Edit`, `Write`, `Shell`, `Search web`, `Fetch web`, `Loaded <name> skill`, subagent name, MCP namespace chip), never raw snake_case identifiers.
   - Collapse reasoning blocks inside the expanded group to `Thought Xs` (merging adjacent thoughts, no `#N` numbering), group consecutive `Read`, `Edit`/`Write`, and `Skill` calls, show match-count pills on non-expandable `Glob`/`Grep` rows, render `Search web` as a clickable title/domain/URL dropdown (10 + `N more`) and `Fetch web` as a direct clickable URL row, synthesize live diffs on `awaiting_approval` edits instead of raw JSON, and preserve 1-click BLAKE3 `Rewind`.
   - Extend `tools::tool_read` to ingest workspace images (PNG, JPEG, WebP, GIF within attachment limits) into content-addressed `media_attachments`, and render a clickable `ToolResultImages` thumbnail strip inside the activity group (visible open or closed).
   - Keep `JumpToLatestPill` in a cleared bottom slot so it never overlaps expanded timeline text or badges.
3. Single-column collapsible Studio workbench:
   - Remove `_StudioTabSwitcher` and `StudioTab`. Render one scrollable panel of collapsible sections separated by `FolioDivider`: `Goal`, `Subagents`, `Background tasks`, `Queued`, `Files`, `Sources`, `Other chats running`, and lazy-loaded `Next request` at the bottom, with a conditional 1-line keep-awake footer only when active or requiring Android battery action.
   - Dock beside chat at viewport width >= 960 dp and present as an overlay drawer below 960 dp.
4. Non-blocking desktop dictation and audio-provider STT fallback:
   - Remove UI-thread `dictation_thread_.join()` in `flutter_window.cpp`; use per-invocation cancel handles and generation tokens, resolve superseded calls as `__bistre_status:cancelled`, and follow Microsoft PowerToys SAPI lifecycle (`CLSCTX_INPROC_SERVER`, `SPRST_INACTIVE` before setup, `CreateGrammar(1)`, `SPRST_ACTIVE` on start, `SPRS_INACTIVE` + `SPRST_INACTIVE_WITH_PURGE` + `UnloadDictation` + `SetInput(nullptr, FALSE)` on teardown).
   - Gate the composer Mic button on `BistreDesktopHost.canDictate` (`Windows || Android`), hiding it on Linux.
   - When Windows SAPI is unavailable and an audio-capable provider is configured, fall back to capturing a bounded clip via `waveIn` and transcribing through core `transcribe_dictation_audio` (Wallet Shield gated, zero disk persistence).
5. Zen shell craft, runtime performance, and CI efficiency:
   - Deduplicate `New chat` and `Settings` chrome, center the empty-chat greeting and composer, trim the phone header to 3 items, reveal desktop sidebar row actions on hover/focus, silence `Draft saved`, derive default dark code card backgrounds from active theme surfaces, eliminate `Opacity` `saveLayer` wrappers on settings rows, split voice/dictation state into a dedicated `ValueNotifier`, set `CARGO_INCREMENTAL=0` in CI, share debug `bistre-ffi` from `rust-fortress` to `flutter-ffi-roundtrip`, avoid duplicate Linux profile builds, and upload the full gallery bundle only on failure or manual dispatch.

## Rejected Alternatives
- Keeping Story Studio behind a feature flag: preserves ~6,000+ LOC of UI, FFI, tests, and translation keys for an unrelated product category, defeating KISS and CI/binary budgets.
- Keeping tabs inside Studio with smaller icons: still hides active `Subagents`, `Background tasks`, `Files`, and `Sources` from one another and adds redundant chrome.
- Keeping synchronous `dictation_thread_.join()` with a shorter timeout: still freezes the Win32/Flutter platform thread during SAPI cold load and teardown.

## Consequences & Verification
- Reduces workspace code by ~7,000-9,000 LOC while keeping all existing SQLite tables forward- and backward-compatible (`N-1`).
- Verified by Rust core tests (`cargo nextest`), Flutter unit/widget/gallery suites (`just check-all`, `just dead-code --strict`, `just ui-gallery`), Windows C++ `/W4 /WX` compilation, `actionlint`/`zizmor`, and desktop `just perf`.
