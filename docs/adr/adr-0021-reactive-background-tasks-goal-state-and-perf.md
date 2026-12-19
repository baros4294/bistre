# ADR-0021: Reactive Background Tasks, First-Class Goals, and Hardware-Ceiling Performance

- Status: Accepted

## Context
Long-running shell commands and delegated helper subagents previously blocked the parent agent step synchronously or forced models to poll in a loop, wasting tokens and wall-clock time. Separately, `/goal` lacked an explicit status lifecycle and verification counter, silently re-triggered on abnormal stops or when `goal_complete` was unavailable, and had no live representation beside background tasks and subagents in the Studio panel. On the rendering and CI paths, every tinted `BistreIcon` executed an offscreen `canvas.saveLayer` pass on Impeller, prose streaming re-parsed full Markdown blocks per delta, CI compiled `bistre-ffi` across six test shards and duplicated release Rust compilation during desktop builds, and Flutter widget tests re-parsed unminified localization catalogs on every test pump.

## Decision
1. Event-driven background tasks and async subagents:
   - Schema v14 adds the `background_tasks` table (`crates/bistre-storage/src/bg_tasks.rs`), and `BackgroundTaskManager` (`crates/bistre-core/src/agent/bg_tasks.rs`) auto-backgrounds shell commands exceeding `wait_ms` (default 15 s) or explicitly marked `background: true`.
   - `task_control` (`list`, `status`, `send_input`, `kill`) exposes explicit management, while `agent_delegate(..., background: true)` persists child `agent_runs` with `parent_run_id` and wakes the parent through `tokio::sync::Notify`.
   - When non-daemon tasks remain active at turn end, `resolve_turn_continuation` (`crates/bistre-core/src/agent/reactive_wakeup.rs`) transitions the run to `RunStatus::WaitingForTasks` with zero polling timers and resumes automatically on completion. Persistent daemons (`is_daemon: true`) never trigger auto-wakeup.
2. First-class `/goal` state machine and Studio Overview:
   - `ThreadGoal` (`crates/bistre-core/src/agent/goal.rs`) tracks `GoalStatus` (`active`, `waiting_tasks`, `checking`, `completed`, `stopped`), `verification`, `check_count`, and configurable `max_checks` (1 to 10 via `--checks N`), strictly separate from `todo_write` checklists.
   - `EngineEvent::GoalUpdated` and `EngineEvent::BackgroundTaskUpdated` stream live updates to `RunsDockPanel` (`apps/bistre_app/lib/features/studio/studio_overview_sections.dart`), which groups Goals, Background Tasks (top 3 with See all, expandable output tail, Stop), and Subagents cleanly.
   - Default-model resolution in `folio_controller_session.dart` mirrors Rust core precedence (`thread override -> assistant default -> Settings > Default Models -> last pick -> ready provider`), preventing deleted or fresh chats from falling back to the provider name.
3. Hardware-ceiling Flutter runtime, Rust storage, and CI efficiency:
   - `_VectorPicturePainter` (`apps/bistre_app/lib/design/primitives/ink_primitive_painters.dart`) pre-rasterizes tinted `.vec` icons once at exact device pixel ratio (`toImageSync`) in a bounded LRU cache cleared on memory pressure, eliminating per-icon `canvas.saveLayer` passes; `BistreIconButton` uses direct color alpha instead of `Opacity`.
   - `MarkdownFolioView` caches completed leading blocks across prose streaming deltas (`_proseStreamMemos`), `_InlineRichTextState` scans with zero-substring `allMatches` and memoizes spans, `LiveTurnNotifier` uses `StringBuffer`, `FolioController` caches `visibleBranchNodes`, `FolioMessageFeed` caches `groupVisibleNodes`, and `SidebarDock` skips building closed Studio and Inspector panes via `sidebarBuilder`.
   - `StorageHandle::append_agent_run_partial_text_queued` enqueues streaming checkpoints onto the FIFO writer channel without blocking Tokio worker threads, and `bistre-ffi` opens in-process engines on `spawn_blocking` and drains event bursts immediately.
   - `apps/bistre_app/hook/build.dart` supports `BISTRE_SKIP_NATIVE_HOOK=1` for pure-Dart test shards and `BISTRE_PREBUILT_FFI_LIB` to reuse Cargo-compiled FFI libraries in desktop CI and release builds; `.github/workflows/ci.yml` splits Flutter tests into `flutter-unit-and-widget`, `flutter-gallery-goldens` (with cached Arabic fallback font), and `flutter-ffi-roundtrip`.

## Rejected Alternatives
- Polling loops (`sleep` / periodic timers) to monitor background shells: violates Spec 11 zero idle wakeups and wastes CPU and battery.
- Merging `/goal` into `todo_write` checklist items: conflates session completion criteria with mutable working steps and breaks premature-stop verification.
- Using `VectorGraphic` raster strategy with fixed low-res textures: introduces bilinear blur on HiDPI displays and loses exact-DPR crispness.

## Consequences & Verification
- Verified by Rust unit tests in `crates/bistre-core/src/agent/{bg_tasks.rs, goal.rs, reactive_wakeup.rs}` and `crates/bistre-ffi/src/api/mod.rs`, plus Flutter invariant suites `apps/bistre_app/test/design/design_invariants_test.dart` and `apps/bistre_app/test/chat/chat_streaming_and_perf_test.dart`.
- Full local verification runs `just check-all`, `just dead-code --strict`, `just ui-gallery`, and `just perf --strict`.
