# Changelog

Each release, newest first. Release dates, installers, checksums, and build attestations are on [GitHub Releases](https://github.com/baros4294/bistre/releases). Architecture and workspace details are in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## v3.4.0

### UI Craft, Motion, and Small-Scale Icons

- Carved-in composer deck and tactile surfaces: Recessed `BistreComposerDeck` into the canvas at rest with an analytical SDF fragment shader (`shaders/carved_well.frag`) and raised cardstock elevation on hover or focus, paired with pushable 3D `ComposerModelPill` and `EngravedButton` keycaps across Settings Data transfer controls. Replaced expensive `ClipRSuperellipse`, `MaskFilter.blur`, and `Path.combine` passes with fast Skia `RRect` and `ImageShader` painters (`bistre_forbid_expensive_skia_ops`).
- Smooth docked panels, sliders, hover stability, and unfocus state preservation: Synchronized docked `SidebarDock` content resizing 1:1 with sliding left Sidebar and right Studio panels while preserving zero-relayout GPU translation in overlay mode. Fixed `BistreSliderPainter` to drive thumb geometry directly from its `Animation<double>` listenable with `thumbInset` alignment and horizontal trackpad/wheel scrolling so the Thinking level slider tracks continuously mid-step. Eliminated assistant message vertical hover jump (`0.0 px`), kept desktop `TickerMode` active while visible-but-unfocused, and stabilized `FolioPresence`, `FolioFadeSlide`, and `FolioSwitchTransition` widget topologies so unfocusing the window never resets open Settings subpages or scroll offsets.
- Adaptive Settings polish and small-scale icon redraw: Tightened code card headers while keeping touch targets and 200% text-scale growth intact, expanded Provider model list height, compacted the `Interface language` picker adaptively, aligned `Default model` box height with `Default provider`, flush-right aligned Storage reset buttons, removed the redundant `Verified thinking` badge, updated helper-agent delegation copy across `en`/`vi`/`ar`, and redrew 9 small-scale UI `.vec` glyphs (`pin`, `pin_filled`, `sliders`, `think`, `branch_tree`, `audio_lines`, `globe`, `assistant`, `settings`) for 14-16 px legibility.
- Plate-less universal brand mark: Removed the rounded background plate from `apps/bistre_app/assets/icons/bistre-icon.svg` for crisp small-resolution taskbar visibility across desktop while retaining the opaque Android adaptive icon background, enforced by `tools/sync_brand_icons.py` (`just sync-icons`) and `brand-icon-sync`.

### Startup Latency, Memory, and Runtime Performance

- Faster cold start and lower steady-state RAM: Cut Windows release cold start and chat-ready time from `48 ms` to `35 ms` and lowered interactive steady-state combined private RAM from `143 MiB` to `135 MiB` (`133 MiB` desktop, `2 MiB` daemon) without visual trade-offs. Removed a 100%-occluded duplicate `BistrePaperAtmosphere` inside `folioFloatingSheet`, skipped SDF fragment evaluation on sharp-cornered code cards, deferred `carved_well.frag` past Frame 1, lazily mounted closed modal overlay hosts, tightened idle feed `scrollCacheExtent` to `160 dp`, pre-warmed 16 high-frequency first-click UI icons on post-boot idle, precomputed static OKLCH composer endpoints, cached `contextRingTrack`, and narrowed desktop shell resize and dock rebuild scopes via `ViewportLayoutScope` and `ListenableSelector`.
- Bounded Rust daemon and FFI memory: Added a strict `2 MiB` payload byte cap and `trim_for_idle()` tail shrink to `EventReplayRing`, switched `InvariantBreakdownCache` from strong `Arc<RateTable>` to `Weak<RateTable>`, wired `pricing.evict_resident()`, `breakdown_cache`, `exact_token_cache`, and opened `vault.clear_read_cache()` into `InProcessEngine::reclaim_idle_memory()`, tuned glibc `mallopt` arenas at Linux daemon startup, added `/DELAYLOAD` for 5 Win32 DLLs plus `/DEPENDENTLOADFLAG:0x0A00` in `bistre-daemon`, cached process user SID in `OnceLock`, cached vault key-presence sets by file stamp, deferred cold-boot housekeeping by `180 ms` to stay on 1 SQLite reader, switched `find_assistant` to primary-key `get_assistant`, and preloaded pricing off the Tokio reactor via `ensure_loaded_async()`.
- Android AOT tree-shaking: Tree-shook desktop-only Dart code out of Android AOT builds and gated `libapp.so` via `verify-apk --ci-fast` (#1457).

### Architecture, Safety, and Developer Tooling

- Permanent internal v1 format lock: Locked all internal Bistre formats (SQLite schema, IPC wire, snapshots, render rows, branch compare, encrypted archives, OTA manifests, settings bundles, chat archives, price cache, clean sentinel) permanently at v1 (`internal-version-lock`), keeping forward-compatible unknown-field tolerance while removing legacy migration branches.
- Windows ComCtl32 crash fix: Replaced `LoadIconMetric` (ComCtl32 v6 ordinal 380) with `user32` `LoadImageW` across Windows runner and tray icon loading, backed by `win-no-comctl-v6-ordinals`, fixing `STATUS_ORDINAL_NOT_FOUND` (`0xC0000138`) on clean Windows launches.
- Concise naming, test-signal hygiene, and SSD-safe pruning: Added cross-language `<= 32`-character and zero-`&`/zero-standalone-`and` filename and function-name guards (`filename-concise`, `filename-no-bundling`, `fn-name-concise`, `fn-name-no-bundling`, `bistre_fn_name_concise`, `bistre_fn_name_no_bundling`), replaced low-signal wire-mock tests with `bistre_forbid_test_wire_encoders` and `bistre_require_test_assertions`, de-hardcoded host wall-clock benchmark thresholds in favor of `.guard/*.json` relative baselines, added generational `bistre-tool prune` (`just prune`, integrated into `just check-all`), tuned `just demo-mp4` to balanced CRF 18 encoding, and aligned Source Serif 4 OFL license notices (#1458).

## v3.3.0

### Bistre Atelier 2.0 UI, Icons, and Motion

- Tactile 3D design system (`Light` and `Dark`): Replaced flat chrome with an intentional 3-plane Atelier material system built on continuous `ClipRSuperellipse` bookplate frames, directional top specular bevels, recessed carved wells (`FolioCarvedWell`), milled brass switches with fluted thumb grooves, vernier slider tick marks, sculpted crimson-wax Stop and satin-bronze Send orbs, carved jewel-filled progress and storage gauges, and decorative colophon turn dividers. Streamlined built-in palettes to `System`, `Light` (warm parchment), and `Dark` (candlelit espresso), removing `Sepia` and `Pure Black` with automatic preference migration.
- Pure-vector brand emblem and engraved duotone icons: Authored a 100% pure-vector 45-degree fountain-nib folio mark across SVG/VEC, Windows `.ico`, Linux `.png`, and Android adaptive icons, and unified all 60 UI `.vec` glyphs into engraved duotone strokes.
- Code blocks, search wells, and first-class desktop/mobile ergonomics: Added compact digit-measured line-number gutters across desktop code blocks, mobile wrapped code blocks, tool approval diffs, split-diff views, and syntax specimens; unified sidebar chat and assistant search bars with tucked filter, multi-select, and add buttons behind a vertical divider; unified the mobile drafting deck with an icon-only Context Ring and polished Mobile Pocket Hub scroll fading and dock alignment.
- Motion choreography and deterministic live status: Added `260 ms` critically damped `Light <-> Dark` theme crossfades (`AnimatedBistreTheme`), Frame-0 `+2.0 px` keycap press detents (`PressFeedback`), zero-idle-cost desktop hover specular sheen, gliding 3D selection slates, anchor-origin popover unfurling, continuous scroll-coupled header cast shadows, and injected-clock elapsed timers for live streaming status.

### Rust Engine, Protocols, and Storage

- Native HTTP/2 multiplexing and speculative tool prefetch: Enabled `CURL_HTTP_VERSION_2TLS` and `CURLPIPE_MULTIPLEX` on Linux `libcurl` and `WINHTTP_PROTOCOL_FLAG_HTTP2` on Windows `WinHTTP` with automatic HTTP/1.1 fallback, and added zero-allocation mid-stream speculative prefetch, post-write multi-segment parallel prefetch, and subagent parallel prefetch across 7 pure local read-only tools (`read`, `grep`, `glob`, `diff`, `history_search`, `history_open`, `mcp_schema`).
- 100% binary DTO IPC and zero-base64 live voice PCM: Converged the remaining structured engine DTO RPCs onto compact binary IPC framing (`52` core `Bin` and `47` `BinExtra` codecs) and routed live voice microphone PCM16 audio as raw bytes over `FrameKind::RpcRequestBin` from Desktop and Android capture directly to the upstream WebSocket boundary.
- Covering SQLite DAG walks and query planner optimization: Added covering index `idx_dag_edges_child_ord_parent`, replaced recursive `payload_json` scanning in branch snapshot unfolding and reachable subgraph loading with `CROSS JOIN dag_edges`, and wired decimal `PRAGMA optimize(65538)` on dirty shutdown and active writer opens while preserving zero WAL writes on clean boot.
- Workspace modularity, audio playback, and memory efficiency: Extracted `bistre-platform`, `bistre-runtime`, `bistre-catalog`, and `bistre-ota` from `bistre-core`, batched thread snapshot SQL with CTEs, coalesced off-worker phase commits, unified idle memory reclamation, froze offstage surface deck slots with lazy LRU frame hydration, bound full todo CRUD in `SharedTodoLedgerBar`, added cursor-aware Rust trigger spans, and replaced simulated audio cards with shared native playback sessions.

### Android, Security, and Reliability

- Signed Android OTA and native notification audio: Enabled offline `minisign-verify` format-2 OTA manifest verification for Android direct builds alongside desktop, and wired native Android notification sound playback into Settings and live run events.
- Fail-closed containment and lifecycle hardening: Enforced fail-closed process and filesystem containment, replaced loose live voice flags with sealed `LiveVoiceLifecycle`, serialized model removal with fail-fast HTTP 206 drift checks, fixed single-pass feed hit-test reconciliation on newly revealed approval controls, rebuilt `AdaptiveTapTarget` around real layout hit boxes, and removed dead competitor discovery paths and legacy shims.

### CI, Demos, and Packaging

- 60 fps showcase walkthroughs and faster CI: Overhauled deterministic 60 fps Desktop (`1920x1080`) and Mobile (`1080x2340`) H.264 walkthroughs with HCI-calibrated pacing, brass focus spotlights, and physical 3D keycap shortcut HUDs; added crate-aware CI routing, pruned Flutter SDK caching, native Windows `bsdtar` cache restoration, and split Android/Rust CI jobs.

## v3.2.5

### Added

- zero-flash motion engine, offline STT parity, unified Settings, and a11y/RTL overhaul (#1365)

### Internal

- rebalance docs to single-source-of-truth and harden Rust/Dart guards (#1364)
- standalone AOT bistre_lints, hybrid Rust dev profile, RGBA demo pipe, and 10-job CI (#1363)
- speed up CI and local tooling, harden release supply chain (#1362)

## v3.2.2

### Fixed

- keep press/motion topology stable and mount modal overlays after boot (#1360)

## v3.2.1

### Fixed

- dismiss open overlays and popovers and complete overlay fade-out when opening Settings so Settings remains interactive (#1358)

## v3.2.0

### Added

- wire desktop local offline speech-to-text end-to-end (#1339)
- add offline desktop local STT engine and model manager (#1332)

### Fixed

- drain stdout/stderr and detect early exit in interactive perf (#1349)
- pin model picker footer with scrollbar, measure header, and wrap text at 200% scale (#1322)
- sanitize error banners, persist dialog and slider edits, localize bulk counts, and add slash precondition feedback (#1314)
- eliminate button/overlay reparenting reflash and outside-click dismissal race (#1298)

### Internal

- default Windows to Skia, cut chat-ready latency, and reclaim post-stream memory (#1355)
- add zero-dependency ThinDeserialize derive macro and remove SliceRead (#1330)
- prewarm FFI and IPC in native runners and mount shell scaffold on frame 1 (#1328)
- replace post-trim repaint with idle ELF madvise and host drain (#1327)
- optimize demo asset capture, encoding, audit, and FFI coordination (#1319)

## v3.1.0

### UI, Motion, and Layout

- Sidebar and drawer state machine: Unified sidebar, drawer, and shell layout transitions into a single-source state machine with critically damped spring motion across onboarding, overlays, and modal chrome.
- UI module decomposition: Decomposed Flutter chat, composer, markdown, sidebar, shell, settings, studio, color studio, overlay, and lightbox monoliths into deep modules under 450 production SLOC per file.
- Visual hierarchy and controls: Upgraded typography, spacing, surface hierarchy, APCA focus rings, and interactive overlays across chat, composer dock, context gauge, model picker, global search, sidebar, settings, color studio, and attachment lightbox.
- Visual and layout defect fixes: Fixed inline code wrap spacing, 200% text-scale phone model picker bounds, Arabic RTL search caret clearance, settings gear icon centering, and Windows `OnDestroy` shutdown state handling.

### Desktop Audio and Native Backend

- Unified Rust FFI desktop audio: Moved Windows and Linux desktop audio playback and microphone capture into Rust FFI, replacing the Windows C++ `MethodChannel` audio path and fixing `playWavBytes_missing_plugin` and `startMicCapture_missing_plugin` in dictate and live voice modes.
- Native backend decomposition: Decomposed oversized Rust, Android Kotlin, Windows C++, and Linux GTK runner modules across `bistre-core`, `bistre-protocol`, `bistre-storage`, `bistre-daemon`, `bistre-ipc-client`, and platform runners so 0 Dart and 0 Rust production files exceed 450 production SLOC.
- Daily-user journey E2E coverage: Added 20/20 non-mocked daily-user journey E2E tests covering real FFI, daemon IPC, and desktop audio playback and capture paths.

### Performance and Memory

- Desktop idle memory and frame pacing: Reduced Windows release idle working set from 175 MiB to 65 MiB private and 106 MiB RSS, and Linux idle memory to 66 MiB private and 80 MiB RSS without foreground UI eviction, while maintaining 0.00% UI jank.
- Startup, streaming, and cache efficiency: Unified transient Dart caches under a byte-budgeted coordinator, eliminated per-frame painter and off-viewport markdown allocations, used zero-copy SSE framing and zero-sized `WireErr`, and trimmed desktop and Android cold-start paths.
- Binary and Android FFI size: Shrunk `libbistre_ffi.so`, `bistre-daemon`, and Android APK packaging overhead via linker `--icf=all`, pruned release features, font table stripping, and R8 profile optimization.

### CI and Guards

- Sharded Flutter tests and golden stability: Generated deterministic Flutter test shards through `bistre-tool` with duplicate-alias guards and unified the `flutter-goldens` test invocation to eliminate the `impellerc` shader race.
- Desktop smoke gates and faster pipelines: Added headless desktop `--self-test` smoke gates for Linux and Windows release workflows, removed redundant `--analyze-size` release builds, enabled unconditional pub caching, and deduplicated Windows Rust audio tests.
- Static, C-ABI, and doc guards: Added bidirectional C-ABI symbol matching, stale guard allowlist verification across Rust and Dart lints, `perf-budget-doc-sync` coverage for size and memory budgets, and expanded `no-hot-path-json-dom` checks for extracted submodules.

## v3.0.2

### Fixed

- Onboarding vault hydration and progress stages: Hydrated the active platform vault on boot, refreshed onboarding state after vault invalidation, and replaced the boolean progress rail with a deterministic stage state machine.
- Windows WASAPI audio negotiation and recovery: Hardened WASAPI endpoint and 44.1/48 kHz format negotiation, added recovery geometry checks and a stall guard, and surfaced all audio capture and playback failures.
- Daemon IPC and idle compaction stability: Passed `null` params for `reclaim_idle_memory` over daemon IPC and prevented foreground UI unloading and Windows working-set purges during idle compaction.
- Desktop wheel scrolling and frame pacing: Replaced wheel `AnimationController` and `jumpTo` calls with a persistent VSYNC `ScrollActivity`, removed per-tick wheel allocations, and fixed debug wall-clock jank flakes.
- Sidebar layout transitions: Synchronized main and studio sidebar transitions with the chat layout and isolated `HeaderTitleRow` assistant cue updates via `ViewportLayoutScope`.
- Model catalog refresh and capability detection: Awaited cold-cache catalog refresh before model selection and auto-detected model modalities and capabilities when choosing default or composer models.

### Documentation

- User experience and architecture docs: Updated `SOUL.md`, `AGENTS.md`, `docs/*.md`, and repo skills to document maximizing user experience through objective human psychology alongside minimalist code rules.

## v3.0.1

### Added

- Smooth transitions and scrolling: Added `BistrePageRoute` for root page transitions, upgraded `ModelPickerField` to `FolioOverlayController` with `FolioOverlayFade`, added `BistreSmoothScrollPhysics` and critically damped desktop wheel smoothing in `BistreScrollBehavior`, and removed ad-hoc `ClampingScrollPhysics` overrides.

### Fixed

- Cross-platform audio capture and playback: Negotiated native WASAPI mix formats with PCM conversion on Windows and surfaced audio capture and playback errors across Windows, Linux, and Android.
- Settings, sidebar, and assistant editor: Fixed sidebar row truncation, wired agent tool permission toggles, added assistant icon editing with an icon catalog, and corrected storage footprint bar contrast colors.
- Streaming render projections: Rejected stale streaming render projections after run completion during thread activation and history window updates.
- Built-in presets and prompts: Removed extra hardcoded provider presets, starter prompts, canned prompt templates, and unused provider lab icons, retaining the four built-in presets (`OpenRouter`, `OpenAI`, `Anthropic`, `Google`) and Custom.

### CI and Tooling

- Static motion, scrolling, and preset guards: Added `bistre-tool` and `bistre_lints` guards enforcing smooth transitions, smooth scrolling, and the four-provider preset limit, removed motion and scroll baseline allowlists, and updated blockquote border guards and UI docs to permit colorized left borders inside rounded-rectangle containers.
- Parallel pipelines and search benchmarks: Parallelized release packaging, demo asset capture, and Flutter test shard pipelines, tightened `publish-demo-assets.yml` matrix job names, and stabilized inline find linear scaling tests with warm-up passes and interleaved minimum-duration sampling.

## v3.0.0

### Added

- Content-Addressed Node DAG and branch folding: Added a content-addressed node DAG with deterministic branch folding, `unfold_branch` RPC, lossless replay, `BranchCompareCanvas`, DAG-native hybrid search, and scoped memory recall.
- Rust-projected binary UI architecture: Added an authoritative Rust `ShellState` reducer, stateless `RenderRow` and `DisplayFrame` projection for Markdown, diffs, citations, and streaming deltas, a `v4` binary FFI projection wire, and schema-driven `SchemaSettingsSheet` projection.
- Perceptual OKLCH/APCA color system and four built-in themes: Rebuilt the color solver with OKLCH and APCA contrast rules, critical-only red semantics, Custom Color Studio, and four presets (`Light Bistre`, `Sepia`, `Dark Bistre`, `Pure Black`).
- Workspace, Studio, and Settings redesign: Rebuilt first-run onboarding, the floating Quick Ask window, composer voice and attachment controls, Assistant Studio, Scheduled Automations, Run-History Ledger, Diff Review Workbench, Memory Ledger, Branch Tree Navigator, and vertical Settings navigation with unlimited-item fuzzy-searchable dropdowns.
- Unified agent runtime and project workspaces: Unified primary and subagent run loops on `AgentRunMachine`, added checkpoint-verified speculative edits, added the Project Workspace hub with scoped memory and automations, separated structured context attachments with multi-root mentions, and added a model-calibrated tokenizer.
- Native platform audio, vault, and handoff: Replaced Windows WinMM audio and SAPI 5 dictation with WASAPI and audio STT, replaced Linux `oo7` with a direct `zbus` v5 Secret Service client, unified cold-start host handoff across Android, Linux, and Flutter, and added Rust-owned `clock_format` localization across `en`, `vi`, and `ar`.

### Fixed

- Zero-DOM wire and storage pipeline: Replaced hot-path `serde_json::Value` DOM parsing, `serde(flatten)` and untagged buffering, and `json!` round-trips across `bistre-core`, `bistre-protocol`, `bistre-storage`, `bistre-ipc-client`, and MCP transports with typed zero-copy structs and streaming deserializers.
- Startup latency, idle memory, and binary size: Added single-frame desktop shell mount with batched boot snapshots, OS readiness signaling for daemon bootstrap, a unified `WriterActor` for atomic SQLite WAL writes and idle eviction, a post-settle idle memory manager, split Flutter platform entrypoints, and Android cold-start and idle PSS reductions.
- Dependency reduction and native scanners: Replaced all 24 static regexes with single-pass byte scanners, replaced `regex-lite` with linear-time `MiniRegex` so `bistre-ffi` and `bistre-daemon` stay `regex-lite`-free, replaced the external `http` crate with internal `http_types`, replaced `jni` with `jni-sys`, and gated desktop-only subsystems behind `desktop-host`.
- UI layout, VSYNC motion, and stability: Aligned modals, popovers, dropdowns, MCP inspector controls, and Context Ring segments, hardened 60 fps VSYNC transitions with reduced-motion snapping and `RepaintBoundary` isolation, fixed Linux Secret Service `CreateItem` calls, and preserved migration boot state and cron watcher shutdown draining.

### Security and Durability

- Capability-scoped tool sandbox: Added per-turn capability-scoped tool sandboxing with monotonic subagent narrowing, fail-closed OS handle verification in `fs_confinement`, fail-closed git worktree isolation, and `pre_tool_use` hooks with canonical permission keys in subagents.
- Input framing, allowlists, and bounded I/O: Enforced bounded file reads across production crates (`no-unbounded-fs-read`), truncate-before-wrap framing across untrusted surfaces, fail-closed CSPRNG boundaries, tightened shell secret parsing and direct-argv allowlists for `git`, `dotnet`, and `rustc`, and unified settings import and local path scrubbing guards.
- Atomic storage and sync boundaries: Added engine `RwLock` maintenance barriers for store swaps, atomic DAG deletes and live restores, two-phase rewind preflight with reverse rollback, fail-closed sync archive packaging with ETag CAS manifests, and `#[serde(other)]` fail-closed enum fallbacks.

### CI and Tooling

- Consolidated release pipeline and SBOM attestation: Consolidated release scripts into `ota_manifest` and `bistre-tool`, added weekly `release-train.yml` automation with attested CycloneDX SBOM verification, hardened GitHub API retries and fail-closed tag lookup, and dropped `DT_RELR` from glibc 2.31 Linux builds with ELF guards.
- Automated demo publishing and tiered CI: Added `publish-demo-assets.yml` to refresh desktop and mobile 1080p60 MP4 walkthroughs and hero PNGs on the orphan `assets` branch, split PR CI into fast Linux gates with parallel Rust, Android, and Windows-cross lint jobs and sharded tests, and expanded `bistre-tool` and `bistre_lints` static guards.

## v2.8.0

### Added

- **Plan Mode, dual-lane steering, and AgentRunMachine:** Added the interactive Plan Mode pill, `Shift+Tab` shortcut, and `exit_plan_mode` approval card, dual-lane steering with tool-boundary injection and queue editing (Schema v23 `steering_queue.lane`), unified main-chat and subagent approval cards delivering steering notes across all decisions, stage-handoff ledgers carried across compaction and subagent delegation, and the deterministic `AgentRunMachine` kernel.
- **Studio diff viewer, rewind dialog, and `/fork`:** Added the Studio diff viewer, `/diff` command, and worktree preview gate, a split-pane turn rewind dialog with an explicit preview state machine, unified bare slash-command dispatch with `/fork` and SessionTreeOverlay fork actions, ephemeral model override with an inline picker for regenerating replies, selection quote action preserving selected passage text, and an inline helper strip with direct drawer links and Studio badge.
- **Resumable subagents, hierarchical rules, and CJK/global search:** Wired resumable subagent runtime, worktree lifecycle, and conflict diff RPC with shared async panel and inline error banners, hierarchical project rules and cross-harness skill discovery, a CJK unigram/bigram FTS5 index (Schema v22 `nodes_fts_cjk`) with filter indexes and a 1-character global search guard, compact filter dropdowns and `FolioAsyncPanel` in Global Search, and core-persisted protocol catalog favorites.
- **Unified vault, atomic commits, and self-healing storage/SSE:** Added a unified vault lifecycle with runtime unlock and versioned crypto, atomic turn commits with WAL backpressure recovery, a unified self-healing FTS5 invariant and background repair engine, a self-healing SSE protocol layer with provider-quirk replay coverage, immutable prefix prompts with provider cache wire integrity and compaction accounting, a lock-coupled daemon IPC upgrade protocol with semver skew guard, and forward-compatible wire contracts with sequenced event envelopes.
- **Desktop, Quick Ask, and composer UX:** Added unfocused OS alerts and urgency cues for tool approvals and run failures, unified Linux daemon supervision with D-Bus inhibition and bounded hotkeys, `ComposerNotice` with screen capture, file picker, and file drop in Quick Ask, shared `BistreRootAppShell` for main and Quick Ask windows, an adaptive chat header overflow menu and unified export sheet, keyboard listbox navigation and stepped Enter variable fill in the prompt library, and two-press confirmation across all five destructive controls.
- **Accessibility, BiDi/RTL, and typography:** Added `BistreLiveStatus.announcer` across panels and overlays, `BistrePanelHeader` and default `InkText.title` heading semantics, technical LTR presets and BiDi isolation across shared primitives and overlays, WCAG 3:1 contrast tokens across 10 controls, default `excludeSemantics` on labeled controls, default `BistreIconButton` toggle semantics and disclosure wiring, pill inline code and scaled wrap in reading primitives, unified typography and responsive primitives, HTML5 export `h2` turn headings and locale metadata, and complete localization coverage across `en`, `vi`, and `ar`.

### Fixed

- **Voice, media, and platform stability:** Restored Windows, Linux, and Android WAV playback, dictation flush, and Live Voice flows with error recovery actions, added `dataSync` FGS type and bounded retries to Android `AgentRecoveryWorker`, unified Android lifecycle teardown and host channel contracts, bounded Linux Secret Service keyring calls and pre-subscribed portal `Response` signals, drained background supervisors and MCP stdio sessions before storage shutdown, centralized Windows rename retry and owner-only DACLs, and hardened daemon shutdown budgets and permit-first IPC.
- **Storage, UI, and accessibility fixes:** Fixed cross-thread privacy and workspace scope filters in FTS scan fallback, enforced thread and project scope isolation in `agent_memory`, extended FTS corruption recovery to memory triggers and read fallbacks, aligned in-memory subagent recovery status with SQLite, guarded event stream reconnect timers, cancelled post-boot checks on restore rollback, replaced the global approval key trap, scrolled focused overlay items into view and silenced ghost stops, revealed the message navigation rail on keyboard focus, reused `QuillInput` in the subagent composer with step status text, fixed prompt editor save and export error handling, and removed the extra composer horizontal bar and hardcoded starter prompts.
- **Performance and responsiveness:** Pre-encoded IPC requests in `IpcMuxPool`, added Aho-Corasick matching and null finish/usage handling on the SSE fast path, drove unread summaries from `kv_meta` indexed seeks, offloaded 13 data-scaling RPCs to `off_worker` with SQL prompt counts, cached invariant context breakdown and deduped provider/MCP reads, overlaid only Git-dirty files in worktrees with a writer cap, guarded daemon event replay and offloaded SQLite fallback, split `MediaVoiceStore` and subagent notifiers with virtualized transcripts, optimized inline find matching and feed rebuild isolation, and precomputed turn file counts with virtualized `TurnRewindOverlay`.

### Security & Durability

- **Two-phase transactional restore and atomic backups:** Added a two-phase transactional multi-store restore flow (staging SQLite, vault, and attachment digests with rollback on failure) and an atomic backup pipeline with bounded pruning (`#273`).
- **Shell confinement and skill/subagent isolation:** Unified the shared shell confinement gate with bundled short-flag path extraction and strict subcommand/flag allowlists for `rustup`, `dotnet`, Go, and build runners, confined `skill_resource` slug resolution and enforced skill enablement and manual-only policy, and enforced caller ownership checks in `subagent_control`.
- **Release verification and process containment:** Extracted the pre-sign OTA manifest verifier, disabled Android v4 `.idsig` generation with `dist/` verification, and hardened daemon pipe security and process containment.

### CI & Tooling

- **Fast tiered CI, fuzzing, and guardrails:** Tiered PR checks to fast Linux gates, added 7 parser fuzz and property-test suites with sharded diff-scoped mutation testing, expanded Linux golden coverage to 85 scenes with automated golden-sync PRs, measured Android cold start and idle memory on emulator, enabled metadata-only release PRs and serialized auto-merge in `stitch-automerge.yml`, and strengthened `bistre-lint-ast` with unified spec-parity, executable SLOC, naming, and writing-rule checks.

## v2.7.0

### Added

- **Worktree-isolated subagents & dual-actor control:** Added `explore`, `verifier`, and `worker` subagent profiles (plus custom `.agents/agents/<name>.md` profiles), isolated `subagent-worktrees/` with 3-way patch apply and conflict abort, adaptive host-RAM scheduling, monotonic privilege attenuation, symmetric user/parent `stop`/`continue`/`steer`/`inspect` control with durable FIFO `subagent_mailbox`, and the Subagent Inspector tree, Live Child Drawer, and 3-Way Conflict Preview Sheet.
- **Dynamic context engine, `agentskills.io` runtime, & MCP deferral:** Added full `agentskills.io` frontmatter support (`globs`, `triggers`, `allowed-tools`, `disable-model-invocation`, `read_only: true`), opaque skill slugs, global and per-thread skill toggles, `skill_unload`, `skill_search`, and `skill_resource` runtime tools, `memory_entries_fts` BM25 recall, KV-stable MCP deferral (`mcp_search` BM25 on OpenAI/Gemini/local dialects and Anthropic `tool_search_tool_bm25_20251119` with `defer_loading: true`), and an expanded Context Breakdown popover with prompt cache hit stats and not-sent skill rows.
- **Local prompt library, turn rewind, & floating Quick Ask:** Added a SQLite-backed local prompt library (Schema v21 `prompt_templates`) with composer `/` slash menu, a unified turn rewind menu with multi-file diff preview, and an always-on-top floating Quick Ask mini-window with global hotkeys on Windows and Linux.
- **Hierarchical MCP permissions, shell prefix allowlists, & pre-send cost estimates:** Added per-server and per-tool MCP permissions and a JSON paste dialog importing `env` and Bearer auth headers, interactive tool approval controls with local direct-argv shell prefix allowlists and inline feedback, pre-send request cost estimates, Safety & Budget spend breakdown with daily ledger export, and inline cap bump in `ComposerNotice`.
- **Branch-aware export, split search, & encrypted snapshot sync:** Added branch-aware Markdown and print-ready HTML5 thread export, split `Ctrl+F` inline find and `Ctrl+Shift+F` filtered global search modal, validated local SQLite snapshot restore and encrypted WebDAV/S3 snapshot sync, atomic Rust batch RPCs with sidebar multi-select, and an event stream supervisor with declarative diagnostic recovery actions.
- **Onboarding, Settings IA, & desktop/UI polish:** Added an inline first-run quick-setup desk with live credential verification, a curated 12-preset provider catalog with keyless local presets and ready-model filtering, scoped Settings sub-tabs and structured Settings search with scroll-to-control highlight, scoped chat inspector overrides, split-view secondary pane with thread switcher and Markdown rendering, adaptive chat header overflow menu, `AsyncPanelState` parchment skeletons, centered inline editor modals with native project folder picker, and automatic syntax theme matching.
- **WCAG 2.2 accessibility & plain-word copy:** Added `BistreLiveStatus` live-region announcements across dynamic surfaces, dual-color focus rings, `borderControl` contrast tokens, `BistreSelectionFrame`, semantic `StreamingPulseDot`, `InkText.isHeader`, spoken math AST semantics, shared keyboard listbox and overlay focus trap helpers, inline focusable Markdown links, hover-focus bridge on `HoverHint`/`InkChip`, 24 px chat tab targets, required `QuillInput` labels, and plain everyday UI copy across `en`, `vi`, and `ar` (`1,620` keys).

### Fixed

- **Dictation, Read Aloud, notifications, & mobile composer:** Preserved `dictationSeq` across `stopDictation` flush, added Android mic fallback and bounded Windows SAPI flush, encoded dictation WAV audio as base64 over IPC, enforced uncompressed WAV synthesis with empty/non-audio payload checks and live Listen/Stop toggling on Read Aloud, wired Android completion notifications with sound settings and `desktopNotifySound` enabled by default, honored `playSound` in Windows tray balloons, and pinned the mobile composer tools trigger and context gauge cleanly.
- **Reliability, diagnostics, & safe deletion:** Added per-field inline form errors, scoped `SettingsErrorBanner`, MCP inline error reporting, boot recovery and safe-mode banner, failed KV save rollbacks, media image error toasts, deferred message and thread deletion with undo toasts and two-press destructive confirmations, inline rename focus restoration, collapsed sidebar thread row actions for 200% RTL tabs, and guarded `PopoverPlacement` anchor mounts.
- **Streaming, storage, & UI performance:** Added Schema v20 partial index `idx_nodes_attachments_thread_rowid`, clean-shutdown fast path with deferred deep integrity checks, EVO-01 deferred trigram forensic scrub with narrowed read-pool quiesce and off-worker cleanup, coalesced two-transaction tool-call writes, single-pass `ParsedHistory`, streaming wire-meta parsing, SSE fast-path restoration, SQLite grounding candidate filtering, bounded client IPC concurrency, domain-store notifiers, lazy thinking-rope disclosure, and granular `MediaQuery` lookups.

### Security & Durability

- **Schema v19-v21 & Round-2 hardening:** Shipped the unified atomic `v18 -> v19` migration (worktree subagent tables/columns, `tool_execution_intents` `ON DELETE CASCADE`, `memory_entries_fts`, and Contract drop of 10 dormant Story Studio tables and 5 indexes), `v20` attachment partial index, and `v21` `prompt_templates`, alongside Round-2 daemon, storage, crypto, IPC, Android (`SafWorkspaceMirror` write lock, `TermuxStageSession` cleanup, `FlutterFragmentActivity`), and Windows (per-data-dir single-instance mutex/message, Win32 file/pipe confinement) hardening.
- **Sandboxing, URL/OAuth guards, & secret hygiene:** Hardened direct-argv shell allowlist flag and subcommand validation, blocked all `.git` directory internals and nested `.git` gitfiles in workspace tools, exported canonical scrubbed env lists from `bistre-crypto`, canonicalized URLs with backslash-authority fixes in host guards, restricted MCP OAuth loopback endpoints to loopback servers, and removed unreachable interactive MCP OAuth and deprecated `web_tools_enabled` / `allow_unpriced_media_once` paths.

### CI & Tooling

- **Native guard & CI security closures:** Retired duplicated Dart static-gate modules in favor of `bistre-lint-ast`, added live SHA-256 disk fallback, stale allowlist detection, NTFS case-collision checks, `AGENTS.md` / `justfile` recipe parity, feature-proportional Flutter test budgets, and locked scripts, packaging, and CodeQL in `.guard/policy.lock.json`.
- **Release integrity & test pipelines:** Added SBOM SHA-256 checksums and Sigstore attestations, idempotent draft release creation with upload retries, `appstreamcli` metainfo validation in `packaging-validate`, `workflow_run` migration for `policy-gate` and `dependabot-automerge`, scoped PR mutation testing, Android Gradle unit tests (`just test-android`), and automated `sync-goldens` PRs on `main`.

## v2.6.0

### Faster startup, smaller binaries, and 120 Hz streaming UI

- **Faster cold start and lower idle wakeups:** Desktop `bistre_ffi` now links IPC-only (shrinking `bistre_ffi.dll` by 88% to `2.08 MiB`), `bistre-daemon` builds with a dedicated size-optimized `panic = "abort"` profile (`9.80 MiB` on Windows, `13.35 MiB` on Linux), boot RPCs coalesce into a single pipelined snapshot, `tiktoken` vocabulary decompression runs lazily off the startup path, and idle repaint timers stop when settled (`desktop_chat_ready_300` down to `90 ms` on Windows CI and `139 ms` on Linux CI, with `0-2` settled idle frames over 8 s).
- **Bounded memory and zero-copy streaming:** Capped inline IPC frames at `<= 4 MiB` with atomic subscribe/reconciliation on `EventsLaggedEvent`, fixed the 64 MiB `copyPicture` leak, stabilized Markdown block caching, virtualized `ToolDiffViewer`, memoized timeline JSON/diff parsing, debounced `ChatInspectorDrawer` edits, and committed frozen Markdown blocks in `LiveTurnNotifier` for O(1) amortized streaming updates (`22-24 MiB` Dart-owned heap at 10 s idle across 300 chats).
- **Faster local storage and search:** Added a pooled SQLite read path, multiplexed Named Pipe / Unix domain socket IPC (`~0.06 ms` RPC p50), Schema v16 indexes and FTS5 triggers (`~0.70 ms` word search, `~1.02 ms` trigram search), and lazy checkpoint loading.

### Lossless Persistent Mode, MCP 2026, voice, and scheduled worktrees

- **Lossless Persistent Mode (`ContinuationPlan`):** Upgraded auto-continuation to deterministic Tiers `0..1D` without downgrading reasoning effort, keeping full thought-chain continuity across OpenAI `previous_response_id`, Anthropic thinking signatures, and Gemini thought signatures, alongside submodular UTF-8-safe context compaction.
- **MCP 2026 & agent harness:** Added MCP OAuth 2.1 (`PKCE S256`, RFC 8707/9207, `127.0.0.1:0` loopback callback, OS-vault tokens), stdio server vault `env` injection, Streamable HTTP transport, atomic non-overlapping cron worktrees, and pure-Rust PDF text extraction.
- **Voice & Wallet Shield:** Added catalog-driven STT model discovery and audio billing settlement in Wallet Shield alongside Live Voice, plus consolidated 7-tab Settings navigation.

### Durability, zero-data-retention privacy, and security hardening

- **Schema v16-v18 & safe shutdown:** Upgraded SQLite migrations to online `rusqlite::backup::Backup` (`.pre-v*.bak` with `ENOSPC` rollback), added durable `v17` `pending_remote_deletions` cleanup for ephemeral provider uploads, added `v18` `tool_execution_intents` so non-idempotent tool calls fail closed to `Indeterminate` on crash recovery, added authenticated `bistre-daemon --stop` and Unix `SIGTERM` WAL truncation, and eliminated duplicate mutating `Reply` replays across daemon restarts.
- **Fail-closed privacy & sandboxing:** Enforced OpenRouter `provider.zdr: true` fail-closed handling, prevented `extra_body_fields` from clearing `store: false` or ZDR flags, added window-title and notification privacy masking, hardened workspace file tools with `cap_std` and Windows Job Object containment, expanded `BLOCKED_OPEN_EXTENSIONS` to 49 entries, verified Ed25519 OTA packages over FD-pinned `0700` `O_NOFOLLOW` files with Linux AppImage rollback, and scrubbed PII from crash/panic hooks with per-`data_dir` single-instance locking.

### Accessibility, localization, and platform parity (Windows, Linux, Android)

- **WCAG 2.2 AA & RTL/IME polish:** Audited focus order, `Esc` stack restoration, live-region phase/approval announcements, auto-follow scroll disengagement during active streaming, and 36-site Vietnamese/CJK IME, Arabic BiDi isolation, and CLDR plural handling (`1,279` keys across `en`, `vi`, and `ar`, with bundled `Noto Sans Arabic`).
- **Native platform hardening:** Added Android SAF workspace mirroring, `TermuxResultReceiver`, foreground-service `onTimeout` WAL flush, and JDK 17/21/25 Gradle compatibility; hardened Linux Wayland/X11 tray (`tray_linux.rs`), GTK3 window bounds, and AppStream metadata (`dev.bistre.bistre_app`); and hardened Windows `TaskbarCreated` tray recovery, DWM framing, and graceful Inno Setup upgrades.

### Engineering toolchain, release automation, and quality gates

- **Native Rust `bistre-guard` & CI speed:** Consolidated static, policy-lock, SLOC, hygiene, i18n, doc, version, and workflow checks into one parallel Rayon Rust binary (`~150 ms` warm), split Flutter tests into 4 balanced shards (`<= 10.0 s` per suite), added Valgrind Callgrind `Ir` and Linux `systemd-run` cgroup v2 / Windows Job Object stress gates, replaced legacy gallery baselines with 40 pairwise Linux golden PNGs (`1:1` bijection) plus opt-in `sync-goldens.yml` / `just sync-goldens`, and wired GitHub Release notes to sync directly from `CHANGELOG.md`.

## v2.5.0

### Evolved UI/UX engines: perceptual OKLCH/APCA/CVD color solver, incremental streaming Markdown, and EN/VI/AR fuzzy search

- Added a perceptual OKLCH + APCA (SA98G) + 4-observer Machado CVD palette solver (`bistre_perceptual_color.dart`, `bistre_palette_solver.dart`) integrated into `BistreThemeData` and `BistreApp` with system High Contrast (`MediaQuery.maybeHighContrastOf`) support, deriving `codeBg`, `defaultSyntaxThemeId` (`slate_dark` on Dark Slate), and CVD-safe status colors across all 9 presets.
- Added 120 Hz streaming frame scheduling (`streaming_frame_scheduler.dart`) and O(1) incremental Markdown streaming fast paths (`markdown_streaming_fast_paths.dart`) covering paragraphs, GFM tables, tight lists, multi-paragraph blockquotes, and open math blocks with structural block reconciliation.
- Upgraded `fuzzy_search.dart` (`fuzzy_search_scoring.dart`) with a prefiltered `FuzzySearchIndex<T>` supporting English, Vietnamese diacritic folding, Arabic normalization/stems, 1-edit Damerau-Levenshtein typo tolerance, and DP acronym matching.

### UI craft, accessibility, RTL/i18n completeness, haptics, and native OS parity

- Unified shared design tokens (`BistreBreakpoints`, `BistreRadius`, `BistreInteractive`, `BistreModalDialog`, `BistreMasterDetailPane`, `BistreAnchoredPopover`, `formatters.dart`), introduced a 4-profile tactile haptics vocabulary (`bistre_haptics.dart`), and added the `bistre_forbid_raw_radii_and_breakpoints` AST lint rule.
- Hardened accessibility and desktop/mobile UX: fixed `_RenderTapTargetExpander.semanticBounds`, `BistreSwitch` 48 dp hit targets, `BistreSlider` semantic increment/decrement actions, `InkText` bold-text adaptation, `ContextMenuRegion` Escape/focus restoration, middle-click and context menu on `ChatTabStrip`, `ScrollEdgeFade` on horizontal code cards, all 4 RTL chevron double-flips, provider recovery CTAs, run/thinking timer preservation across thread switches, auto-scroll lock, grouped assistant turn reveals, and sticky non-nested tool diff scrolling.
- Completed 6-form CLDR Arabic plurals across all 21 keys, tightened Vietnamese and English `max_chars` overflows, added `shell.tabs.close_others` and `GB` file-size formatting, localized Android Accessibility and foreground service strings, upgraded Windows Win32 DWM High Contrast/Win10 fallback and `420x480` minimum bounds, and added Linux GTK window bounds/title/theme/focus handlers plus `packaging/linux/dev.bistre.bistre_app.metainfo.xml`.

### Agent harness, KV-cache preservation, Schema v15 WAL chunking, and 24 MiB cache/pager

- Added salience-aware tool output compaction and Tier-2 extractive summaries (`compaction_salience.rs`), froze `effective_system_prompt` per run (`engine_runs.rs`), restricted read-dedup scans to the frozen quantum prefix (`compaction.rs`), quantized image retention eviction, cleared truncated tool calls on interrupted streams with a consecutive identical tool-batch loop breaker, sanitized terminal ANSI/CR progress with `4 MiB` head+tail caps (`shell_progress.rs`), sorted skills before capping (`skills.rs`), hoisted `web_tools.rs` regexes to `LazyLock`, and isolated helper cache replay (`delegate.rs`).
- Added Expand-Contract Schema v15 (`agent_run_chunks` `WITHOUT ROWID`, `wal_maintenance.rs`) with `StreamingWalCheckpointer` group-commit staging and CRLF normalization for O(1) streaming WAL checkpoints, plus `UnifiedMobileCacheManager` (`24 / 8 / 2 MiB` pressure budgets) and `AdaptiveThreadWindowLoader` wired into `main.dart` and `FolioController`.

### Security hardening, zero-polling runtime, HTTP compression, Android AOT profiles, and selective CI

- Scrubbed child-process secret env vars (`SCRUBBED_ENV_VARS`), synchronized the 42-entry `BLOCKED_OPEN_EXTENSIONS` list across Rust, Dart, and Windows, hardened `grant_scope` against shell interpreters/metacharacters, protected `bistre_vault*` and symlinks in storage/workspace file tools, added `catch_unwind` at FFI/Win32 boundaries, migrated third-party notices to `THIRD_PARTY_NOTICES.md`, and added RFC1918/link-local/IPv4-mapped-IPv6 SSRF property tests.
- Eliminated 50 ms busy polling in `until_cancelled` and `stalled_across_resume` using `tokio::sync::watch`, killed orphaned thread background tasks on `stop_previous_run`, dropped unused `reqwest` `"charset"` while enabling `"gzip"` and `"brotli"` with HTTP/2 keepalive, offloaded `subagents.rs` filesystem checks, capped `SseFramer` buffer retention, eliminated `Vec<char>` allocations in fallback search, added proportional retry jitter and `5 ms` daemon startup polling, paused background animations with `TickerMode`, fixed Dart/Kotlin lifecycle leaks, added Android `baseline-prof.txt`/`startup-prof.txt` + `androidx.profileinstaller:1.4.0` + `en`/`vi`/`ar` resource filtering, and integrated `tools/bistre_guard/scripts/ci_planner.py` into `.github/workflows/ci.yml`.

## v2.4.0

### Default Persistent Mode, universal Act / Plan modes, and one-tap Continue

- Added default Persistent Mode (`AppSettings.persistent_mode = true`, per-thread toggle in composer Tools, global default in Settings > Agent, Tools & Schedules, `ADR-0023`): Tier 1 automatically recovers from thinking-only stops, `eof_without_finish` stream drops, and `max_tokens` length truncations with bounded auto-continuation (`MAX_AUTO_CONTINUATIONS = 3`, independent Wallet Shield reservation/settlement per request, bounded <= 4,000-character thought-tail replay without synthetic user bubbles, 1-notch reasoning effort step-down on a second consecutive thinking-only EOF, and immediate partial commit if a recovery POST fails); Tier 2 runs bounded verification checks when an explicit `/goal` is open and persists `GoalStatus::Stopped` on exhaustion or cancellation, while single-turn Q&A incurs zero extra LLM calls.
- Introduced exhaustive `RunDisposition` and `RunStatus::Incomplete` (`crates/bistre-core/src/continuation.rs`, `FfiNodeRecord.interrupted` / `truncated`) so interrupted, truncated, or thinking-only runs never finish as `RunStatus::Completed`, paired with a dedicated `continue_turn(thread_id, assistant_node_id)` RPC/FFI action, an inline `Continue` button on incomplete replies, and `/continue` resuming without duplicate user messages.
- Simplified thread modes into universal `Act | Plan` (`ThreadMode::Act | ThreadMode::Plan`, with `/act`, `/plan`, and `/build` alias support; legacy `"chat"`, `"code"`, and `"build"` thread records parse directly into `Act` with zero database migration) and added inline objective and `max_checks` editing to Studio Goals (`studio_overview_sections.dart`).

### Borderless activity timeline, live Markdown thought peek, and unified duration formatting

- Fixed duplicate `"Thinking"` headers during streaming by placing `InlineLiveRunStatus(compactMetaOnly: true)` inside `UnifiedThinkingToolDrawer`'s trigger row and moving the speaker header outside `FolioSurface` in Bubbles mode (`folio_message_cards.dart`).
- Upgraded the collapsed live thought peek (`unified_thinking_tool_drawer.dart`, `turn_timeline.dart`) to a 128 dp viewport rendering real `MarkdownFolioView(compact: true, isStreaming: true)` via an O(1) backward tail scan and a zero-`saveLayer` top fade painter, added ICU-pluralized consequence-ranked collapsed timeline headers (`Explored 2 files, 1 search, 1 web search`) with trailing `N actions` counts, and added a bottom `Collapse` button on long expanded thoughts and timelines.
- Unified elapsed and countdown formatting through `BistreLocalizationController.formatDuration` across live timers, thinking headers, tool rows, backoff countdowns, usage metrics, and connection toasts, rolling cleanly across `s -> m -> h -> d` in `en`, `vi`, and `ar`.

### Mobile ergonomics and input polish

- Unified the phone breakpoint at `kPhoneBreakpoint = 720` (`bistre_decorations.dart`), added LIFO `AnchoredPopoverRegistry` Back dismissal and keyboard-aware `PopoverPlacement.verticalPlacementFor` across popovers, gated closed sidebar swipes (`InteractiveSidebarHost` 36 dp) and phone Settings back-swipes (`settings_mobile.dart` 32 dp) to start-edge touch-down bezels so sliders and horizontal code/table scrolling are never stolen, fixed phone Settings deep links (`Providers & Keys`), cleaned up the phone chat header and message action footer, kept `MessageNavRail` hidden on phones unless set to Always, clamped drawer/popover heights against the soft keyboard, added inline `Send now` while streaming on phones, and flushed empty drafts immediately on send.
- Fixed `QuillInput` (`ink_primitives.dart`) placeholder overlap during the first keystrokes when the parent widget does not rebuild on `onChanged` by eagerly initializing `_wasEmpty` in `initState` instead of using a `late` field.

### Structural quality guards, lean CI, and codebase pruning

- Replaced superficial line/character caps with structural guards in `tools/bistre_guard` and `tools/bistre_lints`: added the `bistre_forbid_bare_tap_gesture` AST lint (converting all 14 bare tap handlers in `lib/` to `PressableArea`), complexity ratchets for `FolioController` and `EngineClient`, no-new-`part of` enforcement, strict Rust/Dart/L10n dead-code gating in `just check-all`, and repository agent workflow docs (`AGENTS.md`, `docs/STACK.md`, `DESIGN.md`, `docs/DESIGN_TOKENS.md`, `scripts/agent-check.sh`).
- Removed the auto-pushing `version-bump.yml` bot, simplified `.github/workflows/ci.yml` and shared `.github/scripts/`, narrowed 58 internal `bistre-core` modules to `pub(crate)`, and deleted dead Rust items, legacy timeline widgets (`reasoning_block.dart`, `ToolTimelineView`), unused `.vec` icons, and unused localization keys.

## v2.3.1

### Smooth Studio and sidebar flight, single-activity wheel scroll, cursor hygiene, and Android image/GIF paste

- Fixed the Studio right-panel composer pop, Frame 1 left-sidebar overlap, 60 Hz sample-and-hold jumpiness, and per-frame full-screen repaints in `SidebarDock` (`sidebar_slide_reveal.dart`, `bistre_theme_metrics.dart`, `folio_shell_screen.dart`): converted `SidebarDockSlideFollower` to a repaint-boundary-isolated paint-time GPU `TransformLayer` render object (`_RenderSidebarSlideFollower`, cutting sidebar and Studio `raster_p99` by ~40% on Windows), tuned panel slide pacing (`panelSlide` 240 ms, `Cubic(0.22, 0.61, 0.36, 1.0)`, halving peak 60 Hz displacement from 68 px/frame to 31 px/frame while keeping instant Frame 1 motion), aggregated nested same-edge `SidebarDock` channels (Studio around Inspector) inside `SidebarDockMotion`, preserved the last measured panel width across `Offstage`, clamped first-frame mount stalls above 24 ms via `_ClampedCurveSimulation`, and aligned split-view slide factors.
- Fixed Windows 11 choppy sidebar and scrolling animations caused by upstream Flutter Windows vsync and timer throttling (`apps/bistre_app/windows/runner/win_vsync_fix.cpp`, `main.cpp`, `flutter_window.cpp`, `folio_controller_navigation.dart`): opted the Windows runner out of `PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION` with `timeBeginPeriod(1)` (preventing 15.625 ms timer wakeups from beating against 60 Hz frames), stabilized `flutter_windows.dll`'s delay-loaded `DwmGetCompositionTimingInfo` `rateRefresh` with +50 ppm anti-backpressure padding (refreshed on `WM_DISPLAYCHANGE` or > 0.5 Hz refresh changes, preventing 100 ns DWM jitter from shifting `SnapToNextTick` phase mid-animation; `flutter/flutter#97334`, `#190289`), enabled swapchain vblank sync (`eglSwapInterval(1)` / `Present(1, 0)`) so repeated toggles never drift across DWM's composition deadline (`flutter/flutter#97334`, `#122570`), and deferred `toggleSidebar()`'s quiet SQLite write to 350 ms (after the 240 ms slide finishes). In wall-clock 60 Hz Windows profile sweeps this cut vsync overhead from 13.7-14.4 ms to 0.85-1.28 ms and dropped/phantom frames to 0 across 24 consecutive settled sidebar toggles, Studio toggles, and Settings scrolling (`BISTRE_WIN_VSYNC=sync|stable|off` override retained for diagnostics).
- Fixed sluggish and pulsing mouse-wheel scrolling in Settings and plain scroll views (`smooth_scroll.dart`, Settings views): replaced the zero-initial-velocity spring in `_SmoothWheelActivity` with C1 velocity-continuous cubic Hermite segments (170-240 ms, immediate ~20% Frame 1 movement from rest with pulse-free velocity continuity across consecutive wheel notches and zero overshoot), replaced `_GlobalSmoothWheelScope`'s per-frame `jumpTo` / `IdleScrollActivity` thrashing with one continuous `_SmoothWheelActivity`, and backed primary Settings scroll views with `SmoothScrollController` directly.
- Fixed button text hover cursors inside `SelectableRegion` (`ink_primitives.dart`, `press_feedback.dart`, `unified_thinking_tool_drawer.dart`, `activity_timeline_rows.dart`, `tool_timeline_view.dart`, `reasoning_block.dart`, `usage_details_pill.dart`, `folio_message_feed.dart`): wrapped clickable button and row labels in `DefaultSelectionStyle.merge(mouseCursor: MouseCursor.defer)` so hovering button text keeps the pointer cursor (`SystemMouseCursors.click`, or `basic` when disabled) instead of an I-beam while still allowing left-click drag selection and copy.
- Enabled Android keyboard image and GIF insertion (`ink_primitives.dart`, `folio_composer.dart`, `folio_controller_studio.dart`) by wiring `ContentInsertionConfiguration` (`image/png`, `image/jpeg`, `image/jpg`, `image/webp`, `image/gif`) into `QuillInput` and `FolioController.attachInsertedImage`, and hardened Android clipboard pasting (`MainActivity.kt`, `SharedFiles.kt`) to read `ClipboardManager.primaryClip` on the main thread, infer missing extensions from MIME types or magic bytes, fall back to `openTypedAssetFileDescriptor` for virtual image streams, and prune stale `shared_paste` cache folders on startup.
- Fixed Android 15 soft keyboard immediately dismissing and resetting Settings scroll position when bottom system bar padding is zero (`bistre_safe_area.dart`): `BistreSafeArea` now always renders a constant `Padding -> MediaQuery -> child` tree instead of omitting `Padding` when resolved insets equal `EdgeInsetsDirectional.zero`, preventing `viewInsets.bottom` transitions (`0 <-> keyboardHeight`) from swapping element types and unmounting descendant pages, scroll controllers, and focused text fields.
- Extended `integration_test/streaming_perf_test.dart` with Studio toggle, slow/rapid sidebar reversals, and slow/rapid Settings wheel scroll sweeps, and verified Windows Flutter 3.50.1 Impeller (`ImpellerSwitch::Default`) against Skia (`BISTRE_IMPELLER=off`): Impeller measured 4-6x faster raster p99 across streaming (6.06 vs 24.47 ms), left sidebar (6.18 vs 39.54 ms), Studio (6.03 vs 35.90 ms), and Settings scrolling (5.00 vs 29.16 ms), alongside 8 ms cold first frame and 19 MB profile app-owned memory.

## v2.3.0

### Zero-reflow motion, compositor rendering, and lazy Settings

- Standardized motion tokens (`BistreMotion` in `bistre_theme_metrics.dart`), cached single-pass shadows (`bistre_theme.dart`), and installed a global `BistreScrollBehavior` (`smooth_scroll.dart`, `main.dart`) that smooths discrete mouse-wheel ticks (`PointerDeviceKind.mouse`, delta above 16 px) on a refresh-aware critically damped spring while passing trackpad, touch, and Reduce motion straight through.
- Rebuilt `SidebarDock` (`sidebar_slide_reveal.dart`, `folio_shell_screen.dart`) to eliminate per-frame layout reflow: both sidebar and main pane stay cached in `RepaintBoundary` layers under constant layout constraints during flight, `SidebarDockSlideFollower` translates leading header chrome and the centered reading column on the GPU while trailing actions stay pinned, narrow desktop viewports (`viewportWidth - panelWidth < readingWidth`) switch to a compositor overlay sheet, and `[sidebar, main]` focus order stays intact.
- Replaced full-width `Opacity` `saveLayer` fades in `DisclosureReveal` (`disclosure_reveal.dart`) with GPU clip-and-glide and `_ClampedStartSimulation` (fixing the frame-1 jump on first mount), added `SliverDisclosureReveal` and `SliverSettingsSection` (`bistre_settings_section.dart`), converted Appearance Settings and `More display options` to lazy `CustomScrollView` + `SliverList`, and converted the remaining Settings tabs to lazy `ListView(primary: false)` with `FolioFadeSlide(fade: false)` category transitions.
- Eliminated `Opacity`, `AnimatedOpacity`, `ColorFiltered`, `ShaderMask`, and double-nested `FadeTransition` across `ScrollEdgeFade`, `EngravedButton`, `FolioPassageItem`, `FloatingVoicePill`, `MessageNavRail`, `ThinkingControl`, `FolioModalBackdrop`, and popovers; rebuilt `BistreSlider` as a leaf `CustomPaint` (`BistreSliderPainter`) on one spring; unified `BistreSwitch` to one controller; memoized `BistreSegmentedControl`; replaced the 120 Hz `Ticker` and per-delta `jsonDecode` in `LiveRunStatusBar`; isolated `QuillInput` rebuilds to empty-state changes; suppressed `HoverHint` until pointer motion reaches 4 px after overlay dismiss; and extended `bistre_forbid_layout_animations` (`forbid_layout_animations.dart`) to reject `saveLayer`-inducing animation widgets mechanically.

### Compact anchored color picker

- Replaced the inline color picker dropdown beside `#RRGGBB` in `appearance_settings_view.dart` and per-surface rows in `appearance_theme_customizer.dart` with `BistreColorPickerButton` (`bistre_color_picker.dart`): a circular swatch trigger opening a 268 px anchored popover with separated `RepaintBoundary` saturation/value and hue painters, vsync-throttled drag updates (`onChangeEnd` on release), `#RRGGBB` input, and live WCAG contrast readouts.

### CI, release workflows, and motion benchmarks

- Extended `integration_test/streaming_perf_test.dart` with sidebar toggle, disclosure reveal, popover open/close, and mouse-wheel scroll sweeps for Linux profile-mode CI gating.
- Refined `.github/workflows/ci.yml` `plan` path routing to separate `ffi_roundtrip` and `desktop_build` from unit-test-only edits, passed `--no-pub` on desktop `flutter build` and `flutter drive` invocations, stabilized `rust-cache` keys across `ci.yml` and `release.yml`, and prepared writable Android SDK directories before cache restore in `sign-android`.

## v2.2.0

### Universal keyless web search

- Replaced the Wikipedia-biased `Free (OSS)` search cascade with a simpler universal `Free` (`auto`) cascade in `crates/bistre-core/src/web_search.rs`: Exa keyless MCP (`https://mcp.exa.ai/mcp`, `web_search_exa`) -> Tavily keyless REST (`https://api.tavily.com/search`, `X-Tavily-Access-Mode: keyless`) -> hedged public `SearXNG` pool (promoting working JSON hosts) -> paced DuckDuckGo HTML with extracted result snippets, backed by per-provider cooldowns (60 s or `Retry-After` on HTTP 429, 15 min on HTTP 403, tool errors, or `isError: true`) and the 64-entry 10-minute LRU cache.
- Deleted `crates/bistre-core/src/web_search_engines.rs` and removed the Wikipedia Action API, Marginalia, DuckDuckGo Instant Answer, and topic-vertical API fan-out so general web queries return balanced web results across languages and subjects.
- Renamed `Free (OSS)` to `Free` across Settings, Assistants, the composer Tools popover, localization catalogs (`settings.agent.web_free` in `en`, `vi`, and `ar`), tests, and specs.

### CommonMark and GFM Markdown renderer

- Replaced the flat regex Markdown parser with a zero-dependency pure-Dart CommonMark + GFM + TeX AST engine (`markdown_block_parser.dart`, `markdown_inline_parser.dart`, `markdown_folio_view.dart`, `markdown_cards.dart`): distinct H1-H6 and Setext headings with inline formatting, 3+ backtick and `~~~` code fences matching exact fence length, nested bullet and ordered lists with tabular auto-sized markers, GFM task-list checkboxes (`[ ]` / `[x]`), escape- and code-span-aware GFM tables with rich-text wrapping cells, non-italic blockquotes and localized GFM callouts (`[!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]`, `[!CAUTION]`), collapsible `<details><summary>` disclosures via `DisclosureReveal`, and per-block bidi direction.
- Upgraded inline rendering with a CommonMark flanking delimiter stack supporting arbitrary emphasis nesting (`***`, `**bold *italic* \`code\`**`, `~~**strike**~~`), CommonMark intraword underscore and arithmetic asterisk protection (`snake_case_name`, `2 * 3 * 4`), multi-backtick code spans with RTL Unicode isolates (`LRI`/`PDI`), backslash escapes, HTML entities, balanced-parenthesis and reference-style links, bare autolinks, safe inline image links, stricter currency guards with Unicode inline math scripts (`x²`, `αᵢ`, `1/2`, `√x`), language-aware syntax highlighting comments (`code_syntax_highlighter.dart`), updated `markdownToPlainText` (`plain_preview.dart`), and active streaming tail stabilization (`isStreaming: true`) while keeping 8-line code chunks and the bounded 256-entry / 4 MiB parse cache.

## v2.1.1

### Compact vertical dropdowns and UI gallery polish

- Converted remaining horizontal segmented bars and wrapping chip selectors across Settings, Studio, and the Composer Tools popover into compact `BistreDropdown` triggers beside their labels: `Code syntax theme`, `Message navigation rail`, `Theme`, `Chat layout`, `Wrap code`, `Motion`, `Web search provider`, `Unattended approval policy`, `Tool access` (Safety & Budget, Assistants, and Composer Tools), `Release channel`, `Default provider` and utility slot providers, custom `API format`, `Auth header mode`, `Service tier`, Model `Output kind`, and Studio `Files` filter, while keeping already-clean horizontal switchers (`Assistant | Chat | Pinned`, `Mode`, and desktop inline `Ask | Allow | Off`).
- Fixed `Phone use` (`agent_tools_settings_view.dart`) and `Play sound on notification` (`appearance_preferences_extra.dart`) switch alignment so every `BistreSwitch` stays pinned on the trailing edge instead of dropping into the middle next to a badge or button on narrow widths; replaced Android Termux `On` / `Off` chips with a trailing `BistreSwitch`.
- Fixed four UI gallery defects: rendered a consistent disabled trailing switch on `Allow server-side storage` when `Private requests` is on (`provider_subpages.dart`), removed search boxes over the 4-item `Add an AI provider` template and `API format` lists with `API format` wording (`providers_settings_rows.dart`, `fuzzy_search.dart`), aligned Studio's `Runs` count pill beside its title to match `Goals`, `Subagents`, and `Background Tasks` (`runs_dock_panel.dart`), and switched `FolioTopBanner` to `LabelControlLayout` so update notices stay legible at 200% text on phones (`bistre_motion_widgets.dart`).

## v2.1.0

### Settings layout polish, compact dropdowns, and custom calm notification chime

- Added reusable compact vertical dropdown control `BistreDropdown` (`bistre_dropdown.dart`) composed from Bistre's Ink Primitives with keyboard navigation, RTL mirroring, viewport clamping, and Reduce-motion support.
- Replaced stretched horizontal segmented bars and stacked mobile controls across Settings: `HistoryLimitRow` (`auto_compact_row.dart`) now sits beside its label as a compact `BistreDropdown`; `AgentToolsSettingsView` (`agent_tools_settings_view.dart`) and `AssistantToolsSection` (`assistant_tools_section.dart`) keep `Ask | Allow | Off` beside each tool label when it fits and switch the section uniformly to compact inline `BistreDropdown` triggers when narrow widths would otherwise stack controls below labels; `ShortcutsSettingsView` (`shortcuts_settings_view.dart`) aligns all keycaps on one trailing column with zero zig-zag.
- Removed the redundant hardcoded `App text size` and `Code text size` preset rows (90, 100, 115, 130%) from Appearance (`appearance_settings_view.dart`) along with their unused state and localization keys, keeping the continuous `Font size` control (12 to 28 px) and native OS text scaling.
- Replaced harsh OS system alert beeps with a custom synthesized calm harmonic chime (`calm_chime.dart`): Windows tray balloons now set `NIIF_NOSOUND` and play the chime through `waveOut` (`flutter_window.cpp`), Linux `notify-send` sets `boolean:suppress-sound:true` and plays the WAV through bounded `desktop_helpers::play_wav_bytes` (`pw-play`, `paplay`, `aplay` with GStreamer fallback), and Android plays the same WAV via `playWavBytes`.
- Hardened `bistre_guard` version synchronization (`app_version.dart`, `static_gates.dart`): `writeAppVersion` now matches any prior semver tag in `README.md` so drifted download links and badges self-heal on bump, and `checkSingleVersionSource` fails with `[version-sync]` when any `README.md` release URL, artifact name, or version badge disagrees with `Cargo.toml`.

## v2.0.1

### Gemini Interactions streaming tool arguments and diagnostic log fixes

- Fixed Gemini Interactions (`/v1beta/interactions`) streaming tool-call argument accumulation (`wire_stream_gemini.rs`, `wire_stream.rs`): `step.start` and `step.delta` (`arguments_delta` and `arguments`/`partial_arguments`) now share the same accumulator key by top-level `index` (with `call_id`/`step_id` fallback), preventing tool arguments from being stripped to `{}` and failing with `diag.validation.invalid_input` until `tool_failure_breaker` aborted the run.
- Prevented double-encoding when a gateway delivers `arguments` as a JSON string, ignored empty `{}` placeholders on `step.start` and final `interaction.steps`/`outputs` summaries when streamed arguments exist, and preserved `thought_signature` on streamed Interactions tool calls across `StreamState::finalize()`.
- Added `interaction.requires_action` and `interaction.completed` (`interaction.status == "requires_action"`) handling to `wire_parse.rs` and `finish.rs` (`FinishKind::ToolUse`).
- Scoped diagnostic log secret redaction (`diag_log.rs`) so credential fields (`api_key`, `x-api-key`, `x-goog-api-key`, `authorization`, `token`, `secret`, `password`, and `?key=`/`&key=`) stay scrubbed while `key=diag.*` and `failed_key=` remain readable, and added `missing_url`, `missing_query`, and `missing_command` detail codes on `web_fetch`, `web_search`, and `shell` validation errors (`agent_tools.rs`).

## v2.0.0

### Focused AI chat and agent harness (ADR-0022)

- Removed the fiction and roleplay subsystem (`ADR-0015`: Story Bible, `World Book & Cards`, CCv3/`.charx`/PNG cards, Lorebook V3, `ManuscriptCanvas`, regex pipeline, and `Write` mode) while keeping Schema v7 tables dormant in `bistre-storage` under Expand-Contract so `N-1` binaries remain compatible with existing databases.
- Removed low-value built-in tools and half-wired switches (`calc_eval`, `dice_roll`, `todo_write`, `ThreadMode::Translate`, `HarnessProfile::MinimalShell`, single-prompt `BatchJob`, and the unexposed `AppSettings.retry_watchdog_max_wait_secs` FFI field, replaced by core constant `RETRY_WATCHDOG_MAX_WAIT_SECS = 1800` with backward-compatible JSON parsing).
- Consolidated Settings from 12 tabs into 7 pages: `Providers & Keys` (with `Default Models` integrated), `Assistants`, `Projects`, `Appearance & Language` (folding `Language`, desktop `Shortcuts`, and collapsible `More display options`), `Safety & Budget`, `Agent, Tools & Schedules` (consolidating workspace folders, tool permissions, web search, MCP, memory, skills, sleep survival, and scheduled tasks), and `Updates & Storage`.

### Borderless activity timeline and collapsible Studio workbench

- Redesigned `UnifiedThinkingToolDrawer` (`unified_thinking_tool_drawer.dart`, `activity_timeline_rows.dart`, `activity_timeline_helpers.dart`) into a borderless disclosure trigger with a 1 px start-edge guide rail when expanded, consequence-ranked collapsed headers (`edit > run > tool > explore`), plain localized tool names across timeline rows and live status (`Read`, `Glob`, `Grep`, `List`, `Edit`, `Write`, `Shell`, `Search web`, `Fetch web`, `Loaded <name> skill`, subagent label, MCP server chip), collapsible `Thought Xs` rows without `#N` numbering, match-count pills on `Glob`/`Grep`, clickable `Search web` URL dropdown (10 + `N more`), direct clickable `Fetch web` rows, synthesized unified diffs on pending edit approvals, and 1-click BLAKE3 `Rewind`.
- Extended `tools::tool_read_with_media` (`tools.rs`) to ingest workspace images (PNG, JPEG, WebP, GIF within attachment caps) into content-addressed attachments and render a clickable `ToolResultImages` thumbnail strip visible whether the activity group is open or closed.
- Replaced the 5-tab Studio switcher (`_StudioTabSwitcher`, `StudioTab`) with one borderless scrollable workbench (`runs_dock_panel.dart`) of collapsible sections (`Goal`, `Subagents`, `Background tasks`, `Queued`, `Files`, `Sources`, `Runs`, lazy-loaded `Next request`), a conditional 1-line keep-awake footer, and >= 960 dp docking with overlay drawer fallback below 960 dp.
- Cleared bottom feed padding so `JumpToLatestPill` and `FloatingVoicePill` never overlap expanded timeline text or badges; centered the empty-chat greeting and composer with flip-aware `PopoverPlacement.verticalPlacementFor`; deduplicated `New chat` and `Settings` in the desktop header when the sidebar is open; trimmed the phone header to 3 items; revealed project row actions on desktop hover/focus; silenced `Draft saved`; derived default dark code card surfaces from active theme surfaces (`BistreThemeData.codeCardSurface`); and right-aligned Turn details values.

### Non-blocking desktop dictation, runtime performance, and CI efficiency

- Rewrote Windows SAPI dictation (`host_speech.{h,cpp}`, `flutter_window.{h,cpp}`) to remove UI-thread `dictation_thread_.join()`, use per-invocation cancel handles and generation tokens (`__bistre_status:cancelled`), preserve partial hypotheses on manual stop, and follow PowerToys SAPI lifecycle teardown (`SPRST_INACTIVE_WITH_PURGE`); gated the composer microphone button on `BistreDesktopHost.canDictate` (`Windows || Android`); and added a bounded `waveIn` + Wallet-Shield-gated `transcribe_dictation_audio` fallback (`media_fallback.rs`, `folio_controller_media.dart`) when Windows SAPI is unavailable.
- Split dictation, read-aloud, and Live Voice state into `FolioController.voiceState` (`ValueNotifier<int>`), eliminated `Opacity` `saveLayer` wrappers on `BistreSwitch` and `ComposerToolsControl`, and memoized `TextPainter` layout widths in `AgentToolsSettingsView`.
- Optimized GitHub Actions workflows (`.github/workflows/{ci,release}.yml`): disabled `CARGO_INCREMENTAL` on ephemeral runners, reused the debug `bistre-ffi` library built by `rust-fortress` in `flutter-ffi-roundtrip`, and uploaded the full `ui-gallery-linux` bundle only on failure or manual dispatch while keeping `ui-gallery-linux-diff` on every run.

## v1.8.0

### Minimal agent harness and 4-tier lossless compaction

- Slimmed the default workspace tool catalog (`tools.rs`, `agent_tools.rs`, `harness_prompt.rs`) to 6 core tools (`read`, `edit`, `write`, `grep`, `glob`, `shell`) with a descriptive <= 140-word runtime prompt and an opt-in desktop `MinimalShell` profile (`agent.harness_profile`). Stripped per-line hash anchors from `read`, folded directory listing and thread-scoped `blob:` spill reading into `read`, consolidated `replace_all` and `edits[]` into `edit` with conflict-safe rewind, windowed `grep` lines to 240 chars, raised shell timeout cap to 3,600 s and default background-promotion wait to 60 s, reduced direct MCP tools to 2 before `mcp_schema` deferral, and made `todo_write`, `agent_memory`, `task_control`, `skill_load`, and `context_prune` strictly conditional.
- Added concurrent Tier-0 read prefetching (`tool_batch.rs`), 32 KiB 50/50 head+tail spill previews (`tool_spill.rs`), and a 1-line `[meter: ...]` footer appended to tool batch tails so static system prompts stay byte-identical across turns for prompt-cache reuse.
- Added 4-tier lossless compaction (`compaction.rs`, `context_prune.rs`, `history_recall.rs`): prefix-cache break-even math (`R * c * B > (1 - c) * S`) governing Tier-1 observation dedup and masking, conditional Tier-2 `context_prune` (`mask`/`fold`), token-budgeted hierarchical summary DAG nodes with provenance metadata, and SQLite FTS5 + trigram `history_search` with summary-aware `history_open`.

### Dec 2026 wire protocol compliance, prompt caching, and keyless web tools

- Upgraded all 4 wire dialects (`dialect.rs`, `request_body.rs`, `wire_parse.rs`, `wire_history.rs`, `wire_history_gemini.rs`, `replay_policy.rs`, `error_policy.rs`, `capability_cache.rs`): Anthropic `anthropic-version: 2026-10-21` (omitting `temperature`/`top_p` with cached `2023-06-01` fallback and Bedrock block-cache downgrade), OpenAI `cache_write_tokens`/`ttl_12h_tokens` billing and `prompt_cache_options: {"mode":"explicit"}` on one-off utility calls, Gemini Interactions `Api-Revision: 2026-05-20`, `step.start` initial text/thought capture, and `generateContent` camelCase `serviceTier`, plus OpenRouter sticky `session_id` / `x-session-id` routing and top-level `cache_control`.
- Hardened mid-chat model switches with `A -> B -> A` foreign-turn signature stripping (`latest_foreign_turn_index`), same-provider Gemini thought replay (`can_replay_gemini_thought`), modality-gated attachment degradation (`filter_attachments_for_reads`), and plain-text tool-history flattening when tools are off.
- Upgraded keyless `web_search` and Markdown-first `web_fetch` (`web_search_engines.rs`, `web_search.rs`, `web_tools.rs`): hedged 2-instance SearXNG race, Reciprocal Rank Fusion (`k = 60`) with canonical URL dedup, keyless DuckDuckGo IA, Hacker News Algolia, StackExchange, GitHub, arXiv, and OpenAlex backends, a 64-entry 10-minute LRU cache, `Accept: text/markdown`, binary/PDF refusal, pure-Rust HTML-to-Markdown main-content extraction, and a 24 KiB head+tail output cap.

### Linux system tray (`ksni`) and security maintenance

- Added a pure-Rust Linux StatusNotifierItem system tray (`ksni 0.3.8`) inside `bistre-daemon` (`tray_linux.rs`, `tray_config.rs`, `main.rs`) with live `settings.ui_prefs` and localized `settings.tray_labels` sync, an embedded 24x24 ARGB32 fallback icon, Wayland XDG activation token forwarding through `EngineEvent::WindowActionRequested`, GTK `presentWindow` and `quitWindow` handlers (`my_application.cc`, `desktop_host.dart`), sibling `bistre_app` relaunch when closed to tray, and idle-exit preservation while the tray is active.
- Updated `serde_json` to 1.0.157 in `Cargo.lock` to resolve `RUSTSEC-2026-0649` and `RUSTSEC-2026-0650`.

## v1.6.2

### Gemini Interactions native step_list and reliable title generation

- Switched `build_gemini_interactions_input_with_ctx` (`wire_history_gemini.rs`) to emit Google Gemini Interactions API's steps-based `step_list` format (`user_input`, `thought`, `function_call`, `function_result`, `model_output`) natively, stripped any leading `models/` prefix in `gemini_interactions_body`, added legacy `content.delta` and `/interaction/outputs` parsing, and added reverse `ConvertGeminiStepsToTurns` compatibility healing only for gateways that explicitly ask for `turn_list`.
- Scoped Gemini Interactions fallback (`error_policy::should_fallback_gemini_to_generate_content`) so `step_list`/`turn_list` schema mismatches, auth/quota/overflow errors, and explicit effort rejections never silently downgrade to `streamGenerateContent`; fallback now runs only on HTTP 404, 405, 501, or unsupported-Interactions 400/422 responses, records `fallback_gemini_generate_content` in `applied_heals`, and exits `streamGenerateContent` immediately on `finishReason` plus `usageMetadata` without stalling on keep-alive sockets.
- Fixed stuck auto-title and manual Regenerate title flows (`utility.rs`, `folio_controller.dart`, `folio_controller_session.dart`): background utility calls now share the 24 h `capability_cache` and `model_supports_reasoning`, `UtilitySlot::Title` disables multi-hop continuations, raises its output budget from 256 to 1,024 tokens so always-thinking models emit visible title text, enforces a 30 s hard timeout (`title_timeout`), and preserves `;reason=...` payloads in `FolioController._fail` so `ComposerNotice` shows the provider's actual reason instead of only a generic network message.

### Minimap 5-second scroll cooldown and compact voice pill redesign

- Added a 5-second scroll cooldown (`_kNavRailScrollCooldown`) for `MessageNavRail` in `while_scrolling` mode (`folio_message_feed.dart`, `message_nav_rail.dart`): the rail starts hidden, appears immediately on user or wheel scroll (ignoring programmatic scroll-to-bottom and streaming auto-follow), pauses its cooldown while hovered or while the `Message Map` popover is open, resets on rail navigation taps, and keeps pointer hit-testing inside `IgnorePointer` so the hidden rail never blocks margin wheel scrolling or message actions.
- Redesigned `FloatingVoicePill` (`floating_voice_pill.dart`) from a wrapping two-row button bar into a centered single-row capsule (`borderRadius: 22`) with a pulsing wax status dot (`StreamingPulseDot`), flexible single-line status text, a 1 px hairline divider, a quiet borderless Pause/Resume toggle, an icon-only `Start Live` button, and a circular tonal `Stop` button, verified across desktop, 360 dp phone, 200% text scale, and Arabic RTL.

## v1.6.1

### Termux background execution, mobile selection, and blockquote Markdown

- Fixed Android Termux `RUN_COMMAND` result bundle parsing (`TermuxBridge.kt`) to treat `Activity.RESULT_OK` (-1) as the no-error sentinel for `"err"` instead of 0, and switched `RunCommandService` dispatch to `ContextCompat.startForegroundService` on API 26+ (with `RUN_COMMAND_BACKGROUND = true` and `RUN_COMMAND_SESSION_ACTION = "0"`) so agent shell commands run even when Termux is closed.
- Fixed mobile text selection handles and toolbar overlap (`bistre_selection_controls.dart`): enlarged drag handles to a 32x32 opaque touch target and positioned the Copy / Select all toolbar 16 px above the selection by default, flipping below the lower handle with 36 px clearance near the top safe area or pinning to the top safe inset on viewport-spanning selections.
- Added recursive Markdown parsing inside `>` blockquotes (`markdown_folio_view.dart`, bounded at 6 levels) so bullet lists (`-`, `*`, `+`), numbered lists, headings, code fences, tables, horizontal rules, and nested quotes render as structured blocks instead of raw text.

### Desktop smoothness, Windows tray restore, caching, and README badge

- Switched the Windows runner default renderer back to `flutter::ImpellerSwitch::Default` (Skia on Windows, keeping `BISTRE_IMPELLER=on|off`), removed the resizing full-viewport `RepaintBoundary` on `SidebarDock`'s main pane, fixed the dropped first frame in `SmoothScrollController`, added `scrollCacheExtent: ScrollCacheExtent.pixels(640)` to `FolioMessageFeed`, and simplified light-mode `cardShadow` to one blur pass for smoother desktop scrolling and sidebar transitions on integrated GPUs.
- Fixed Windows system tray restore (`flutter_window.cpp`): Bistre now opens maximized by default when no saved window bounds exist and preserves its exact maximized state or restored `WINDOWPLACEMENT` when hiding to and restoring from the system tray or global hotkey.
- Upgraded `just prune` (`storage_qc.dart`) to tiered budget-aware pruning that keeps `target/release/` while under the 4 GiB cap (clearing `target/debug/incremental/` first when over budget), added `.github/scripts/sync-crate-mtime.py` across CI and release Rust jobs so unchanged workspace crates skip recompilation after checkout, and added an inline Windows 11 4-pane SVG icon to the `Download for Windows` badge in `README.md`.

## v1.6.0

### Keyless OSS web search and immediate chat auto-title

- Replaced the DuckDuckGo-only default web search backend (`web_search`) with a keyless `Free (OSS)` (`auto`) engine (`crates/bistre-core/src/web_search.rs`) that rotates healthy public SearXNG instances from `https://searx.space/data/instances.json` (2 MiB cap, 6 h cache, 15 m per-host failure cooldown), falls back to Marginalia Search API v2 and Wikipedia Action API, and falls back to serialized 1.2 s paced DuckDuckGo HTML with bot-CAPTCHA (`error-lite`, HTTP 202/403/429) detection.
- Added keyless `SearXNG` (supporting both loopback `http://127.0.0.1` and public HTTPS endpoints) and `Custom` JSON URL options in `WebSearchSettingsCard` (`Off | Free (OSS) | SearXNG | Custom`), replacing `DuckDuckGo` across Settings, Assistant overrides, and the composer Tools popover.
- Triggered automatic chat title generation immediately after the first user message is submitted in parallel with the assistant reply instead of waiting for the reply to finish or requiring manual regeneration, while respecting manual renames and all bundled default titles (`New chat`, `Cuộc trò chuyện mới`, `محادثة جديدة`).

### Android dictation, Termux and Accessibility setup, and background survival

- Replaced the foreground `RecognizerIntent` Activity launch on Android with a background `SpeechRecognizer` + `RecognitionListener` controller (`AndroidSpeechDictation.kt`), keeping Google Speech Synthesis off-screen while dictating, requesting `RECORD_AUDIO` at runtime, preserving partial transcripts on manual stop, and falling back to on-device recognition on Android 12+.
- Added guided Termux `RUN_COMMAND` permission onboarding on Android: in-app runtime `ActivityCompat.requestPermissions`, Play Store vs F-Droid `getPermissionInfo` detection, silent OS denial detection (under 250 ms) for apps installed before Termux, and a guided setup modal with App Info, in-place APK reinstall guidance, copyable `allow-external-apps = true` + `termux-reload-settings` command, and Open Termux.
- Added live Accessibility status detection (`getAccessibilityStatus`), AOSP highlighted Accessibility Settings deep-link (`openAccessibilitySettings`), and an automatic guided Phone use setup modal (including Android 13+ sideloaded APK restricted-settings guidance) when enabling Phone use on Android.
- Upgraded Android background execution (`ADR-0012`) using universal AOSP APIs without OEM hardcoding: eager foreground service start on send and active background tasks, Android 13+ `POST_NOTIFICATIONS` permission check, an opt-in quiet `Keep app ready in background` foreground service mode (zero `WakeLock`/`WifiLock`, stops on `onTaskRemoved`), and live AOSP power diagnostics (`isIgnoringBatteryOptimizations`, `isBackgroundRestricted`, `areNotificationsEnabled`, `appStandbyBucket`) refreshed on app resume.

## v1.5.0

### Thinking controls, empty chat layout, and inline live status

- Unified `Auto` and `Adaptive` into `Adaptive` across Rust core, settings, and Flutter UI (legacy `"default"` and `"auto"` parse cleanly to `Adaptive`), and updated `Off` to omit all thinking fields on OpenAI Responses, OpenAI-compatible Chat, Anthropic Messages, Gemini Interactions, and Gemini `streamGenerateContent` so always-thinking models never return HTTP 400.
- Removed catalog slider filtering, silent effort clamping, hardcoded `Max` downgrades, and silent HTTP 400 `StepDownReasoningEffort` so explicit effort values reach the provider verbatim and unsupported-effort errors surface directly.
- Added an IME-safe custom thinking input inside `ThinkingEffortPicker` supporting arbitrary effort names and positive integer token budgets (`budget_tokens` with `max_tokens >= N + 1024` on Anthropic, `thinking_budget` on Gemini Interactions, `thinkingBudget` on Gemini `streamGenerateContent`), fixed the `More thorough` slider caption to align to the trailing edge in LTR and RTL, and added `Thinking levels` toggle chips in Settings > Default Models (`settings.disabled_thinking_levels`) to hide unused slider stops.
- Moved the empty chat welcome line near the top of the reading pane (`BistreSpacing.s32` desktop, `BistreSpacing.s24` phone) and relocated live run status (`InlineLiveRunStatus`) inline beside the assistant title inside the streaming reply card instead of floating above the composer.

### Image, video, and audio model controls and wire parity

- Split `settings.media_options` into modality-scoped `image`, `video`, and `audio` buckets (migrating legacy flat JSON cleanly) and exposed `writes_images`, `writes_video`, `writes_audio`, and `default_voice` on `ModelCatalogInfo` so every image, video, and audio model shows composer `Format` controls even without catalog extras.
- Added an optional per-model `Output kind` override (`Auto`, `Text`, `Image`, `Video`, `Audio`, `Text + Image`, `Text + Audio`) in Provider Settings > Per-Model Settings so uncataloged custom media models route accurately while keeping Wallet Shield fail-closed when unpriced.
- Applied full `ImagePick` options (`size`, `aspect_ratio`, `quality`, `output_format`, `background`, `n`, `seed`, `negative_prompt`, `watermark`, `moderation`, plus transparent-background + JPEG coercion to PNG) across official OpenAI (`/images/generations` and multipart `/images/edits` for attached references), OpenAI-compatible/ModelArk, OpenRouter, and Gemini; scaled Wallet Shield image reservations by requested `count`.
- Wired multi-frame video inputs (`first_frame` + optional `last_frame`) and full `VideoPick` options (`aspect_ratio`/`ratio`, `resolution`, `duration`, `generate_audio`, `camera_fixed`, `fps`, `seed`, `negative_prompt`, `watermark`) across `/videos`, `/contents/generations/tasks`, and Gemini Interactions, plus `AudioPick` (`voice`, fixed-point `speed_milli`, `output_format`, `instructions`, `duration_s`) and `audio/flac`, `audio/aac`, `audio/opus` handling in TTS and chat audio output.
- Upgraded `MediaOptionsControl` and `MediaOptionsPopoverBody` with preset chips, IME-safe custom inputs (aspect ratio, size/resolution, duration, count, FPS, seed, negative prompt, voice, speed, style notes), progressive disclosure (`More options`), one-click `Reset`, and RTL-safe `l10n.joinMeta` summaries.

## v1.4.0

### Reactive background tasks, first-class goals, and Studio Overview

- Added SQLite schema v14 (`background_tasks`) and event-driven `BackgroundTaskManager` (`ADR-0021`): shell commands exceeding `wait_ms` (default 15 s) or explicitly started with `background: true` promote to background tasks with live output tails and off-worker overflow logs, manageable via the new `task_control` tool (`list`, `status`, `send_input`, `kill`).
- Persisted `agent_delegate` helper subagents as child `agent_runs` rows (`parent_run_id`) with `background: true` async delegation. When non-daemon tasks remain active at turn end, runs pause into `RunStatus::WaitingForTasks` with zero polling timers and resume automatically on completion; persistent daemons (`is_daemon: true`) never trigger auto-wakeup.
- Upgraded `/goal` into a first-class state machine (`GoalStatus`, `verification`, `check_count`, configurable `--checks N` up to 10) strictly separate from `todo_write` checklists, emitting live `GoalUpdated` events and refusing premature checks on abnormal stops, active background tasks, or missing `goal_complete` access.
- Upgraded Studio Runs into an overview panel showing live grouped Goals, Background Tasks (top 3 with See all, expandable output tail, and Stop), and Subagents alongside Todos, Steering, Runs, and Power Guard.
- Fixed active model resolution after deleting or creating a chat so `Settings > Default Models` is honored with the same precedence as Rust core instead of falling back to the provider name.

### Unified turn drawer, protocol resilience, media fallbacks, and UI polish

- Merged per-turn thinking and tool rows into a single `UnifiedThinkingToolDrawer` (`ADR-0020`) with a 72 dp live collapsed peek, automatic expansion on approval, a leaf-isolated `LiveRunStatusBar` above the composer, inline `N Sources` drawers populated from both built-in search tools and native provider grounding, and a unified non-overlapping bottom-center stack for `JumpToLatestPill` and `FloatingVoicePill`.
- Fixed vertical optical alignment in `ModelPickerPopover` (`TextLeadingDistribution.even` across all `BistreTypography` styles), fixed narrow-screen `BistreSegmentedControl` overflow/truncation with intrinsic measurement, centered the Windows/Linux/Android app icon artwork, and removed all hardcoded example placeholder strings from settings inputs.
- Added protocol resilience and provider features: client-side long-decode continuation (`stop_reason == max_tokens`), interactive `ServiceTier` selection, asynchronous provider Batch API submission and polling, structured `first_visible_ms` and net decode `tok/s` telemetry, media input fallbacks (automatic audio transcription and video frame extraction when a model lacks native modality support), and hands-free voice turn loops for non-realtime dialects.

### Low-end runtime performance and CI pipeline speed

- Eliminated per-icon `canvas.saveLayer` offscreen passes on Impeller/Skia by caching exact-DPR pre-rasterized icon masks (`toImageSync`, 192-entry LRU cleared on memory pressure), and replaced `Opacity` in `BistreIconButton` with direct alpha tinting.
- Added incremental trailing-block prose Markdown parsing (`_proseStreamMemos`), zero-substring memoized `_InlineRichTextState`, `StringBuffer`-backed `LiveTurnNotifier`, cached `visibleBranchNodes` and `groupVisibleNodes`, lazy `SidebarDock.sidebarBuilder` skipping closed Studio and Inspector panes, parallel post-boot hydration, non-blocking FIFO SQLite streaming checkpoints (`append_agent_run_partial_text_queued`), and immediate burst-draining FFI event delivery.
- Added `BISTRE_SKIP_NATIVE_HOOK=1` and `BISTRE_PREBUILT_FFI_LIB` support in `apps/bistre_app/hook/build.dart`, split CI Flutter tests into pure-Dart unit/widget, Linux gallery goldens (with cached Arabic fallback font), and a single native FFI round-trip job, eliminated duplicate release Rust builds in desktop CI and release workflows, cached test l10n catalogs per isolate, and sped up `bistre_guard` dead-code scanning to O(N).

## v1.3.1

### Tool-turn reliability, chat title generation, mobile message map, and in-app debug log

- Fixed runs stalling after `web_search` and other tool calls on Gemini Interactions endpoints: stopped placing `thought_signature` inside Interactions `function_call` items (sending verified same-origin signatures on a preceding `thought` item instead), added an HTTP 400/422 `turn_list` to `step_list` self-heal (`heal_gemini_step_list`), narrowed transient HTTP 400 markers so schema errors ending with "then try again" heal or fail fast instead of entering a backoff retry loop, accepted `interaction.complete` alongside `interaction.completed` and `steps` JSON payloads, and ended SSE streams immediately on hard terminal frames instead of waiting on keep-alive sockets.
- Fixed chat title generation on reasoning models and per-chat model overrides: disabled reasoning (`ReasoningEffort::Off`) with a 256-token budget for title requests, resolved the chat's own provider/model override before the global default, surfaced empty-title failures instead of silently succeeding, and eliminated the auto-title race during streaming.
- Added inline Regenerate title buttons beside Pin in the chat header (for non-empty chats) and inside sidebar chat row actions so desktop and touch users can regenerate titles directly.
- Fixed the `MessageNavRail` Message Map popover overflowing past the leading viewport edge on phones by clamping width, horizontal offset, and vertical offset to viewport safe areas and keyboard insets in LTR and RTL, and filtered internal tool-call and tool-result nodes out of the map entries.
- Added a secret-redacted, in-memory `App log` (`diag_log.rs` + `DiagnosticLogCard`) in Settings > Updates & Storage with one-tap `Copy log`, collapsible selectable preview (`Show log` / `Hide log`), `Refresh`, and `Clear` for faster bug reporting.

## v1.3.0

### Read aloud, tool access, settings portability, and clean uninstall

- Fixed Read aloud on Android (`TTS_SERVICE` manifest query, `TextToSpeech` async initialization queue, locale fallback, utterance completion filtering, and `playWavBytes` completion tracking), fixed rapid-restart SAPI stream filtering on Windows, added contained Linux read aloud (`spd-say`, `espeak-ng`, `espeak`), and stripped Markdown before speaking with an unavailable notice when no voice engine exists.
- Renamed tool presets to `Tool access` (`No tools`, `Ask`, `Balanced`, `Allow all`) with live descriptions; updated `Allow all` to auto-approve Tier 0, Tier 1, and Tier 2 calls while keeping `computer_use`, blocked calls, and explicit per-tool `Ask`/`Off` overrides enforced; added per-assistant tool overrides (`trust_preset`, web search, workspace folder, per-tool permissions) and auto-lifted `No tools` to `Balanced` when enabling Web search.
- Decoupled provider native and paid tools from `tools_wire` onto `trust_preset != TrustPreset::Off`, added Gemini `google_search` grounding (`generateContent` and Interactions) with `webSearchQueries` counting and `StripBuiltinTools` healing, and allowed explicit paid-tool toggles on unpriced models when no spending limit is set.
- Upgraded settings export/import to a version 2 non-provider bundle covering settings, UI prefs, shortcuts, default models, history limit, media options, assistants with greetings and tool overrides, prompt presets, projects, agent web search/permissions/non-secret MCP definitions, memories, installed skills, schedules, and world book/cards while excluding providers, URLs, API keys, vault secrets, local paths, and chats; added two-press `Reset user settings` (preserving chats and providers).
- Added interactive user-data purge confirmation (defaulting to No, plus `/PURGEDATA`) during Windows uninstall (skipped on silent OTA updates) and cleared Android `cacheDir` and `externalCacheDir` on device erase.

### UI polish, icons, and touch hints

- Added 12 editorial `.vec` assistant preset icons (`AssistantPresetIcon`) alongside system emoji support, plus a dedicated `user.vec` avatar icon.
- Replaced text Send/Stop buttons with a circular icon-only action (`ComposerCircleAction`), switched Mic and Live to icon-only buttons, moved Tools and Thinking to borderless ghost chips, optically centered the phone composer bar with a single-row scrollable `+` tray, and used `Message Bistre...` for the default assistant.
- Added 500 ms touch long-press tooltips above controls without triggering tap (`HoverHint`), optically centered empty chats, removed duplicate footer model icons, flattened tool timelines with auto-expanded approval diffs, dimmed the Thinking slider when Auto/Adaptive is chosen, added phone backdrop scrims and single-row provider chip scrolling to the model picker, and aligned Studio and Inspector headers.

## v1.2.1

### Token speed, OTA download UX, thinking rendering, and daily QoL

- Fixed token speed (`tok/s`) and elapsed duration accounting by replacing `RunActivity` (which discarded TTFT and thinking pauses over 5 s as sleep) with monotonic stream timing (`elapsed_ms`, `first_token_ms`, `decode_ms`, `output_chunks`, and dialect-aware `decode_tokens`). Multi-chunk replies now report standard decode speed `(decode_tokens - 1) / (decode_ms / 1000.0)` while accounting for Gemini additive `reasoning_tokens` and hidden server-side reasoning; single-chunk and non-streaming replies fall back to end-to-end throughput over wall `elapsed_ms`.
- Added live OTA download and verification progress (`EngineEvent::UpdateDownloadProgress`) rendered via a GPU-composited `FolioProgressBar` in both the top banner and Settings > Updates & Storage, plus package size on the available update card and direct Install update actions in the top banner (persisting across restarts when staged) and completion toast.
- Rendered compact Markdown and LaTeX inside `ReasoningBlock` and `ToolTimelineView` thinking rows, and added standard LaTeX `\(...\)` inline and `\[...\]` display delimiters across all chat messages and thinking blocks.
- Added thinking-drawer auto-scroll while streaming (pausing when scrolled up), live elapsed thinking seconds, a Copy thinking button with check confirmation, inline check-icon feedback on message Copy buttons, and Markdown rendering for horizontal rules (`---`), `~~strikethrough~~`, and safe clickable `http(s)` links.

## v1.2.0

### Engine, storage, and wire protocol

- Added schema migration v13 (`wallet_ledger.purpose` repair) with atomic `VACUUM INTO` pre-migration backups so databases upgraded past v5 no longer fail paid requests with a spending-check error.
- Fixed the daemon power-event feedback loop, exited the daemon cleanly on unrecoverable IPC errors so `daemon.lock` is never orphaned, and added `ResilientDesktopEngine` transient retry and automatic in-process failover.
- Hardened Live Voice with cancel-safe WebSocket framing, fragmented frame reassembly, and connect/handshake timeouts, and fixed `SseFramer` data-line capping, path/UNC/redirect/zip guards, history-exclusion recall, and billable token accounting.
- Expanded Gemini Interactions downgrade to HTTP 400, 404, 405, 422, and 501, added OpenAI Responses `/chat/completions` fallback on non-official hosts for HTTP 404, 405, and 501, clamped Gemini `generateContent` `ExtraHigh`/`Max` to `HIGH`, and taught `StepDownReasoningEffort` camelCase Gemini fields.
- Wired `computer_use` transient screenshots with physical-pixel coordinate rescaling on Windows and Android, wired `RunFinished` and `RunFailed` workspace hooks, connected Android `TermuxBridge` shell execution, replaced `StderrRing` with a 4 KiB drain loop, and shipped `.charx` character card export plus active thread to-dos in Studio Runs.

### Desktop, Android, and UI ergonomics

- Fixed Windows Clipboard History (`Win+V`) click-to-paste, tray icon cleanup on exit (`WM_DESTROY`), and dictation restart generation tracking; hardened Android Keystore unwrap error handling, background service stop, TTS utterance completion, and Accessibility gesture/bitmap guards.
- Replaced stepped desktop mouse-wheel scrolling with continuous vsync-driven `SmoothScrollController` integration, switched `SidebarDock` to smooth monotonic width interpolation (`size.width - shown`) on an isolated `sidebarOpenNotifier` with debounced persistence, and fixed pre-boot settings/bounds races that left `Starting local engine...` visible.
- Fixed `ModelPickerField` dropdown clicks, added custom `emoji:` assistant icons (`AssistantIcon`) and aligned the assistant icon picker row, added Regenerate under user messages and immediate Stop visibility on send, surfaced `Import share code` with one-tap Paste, wired automatic model fetching on key save/create/import, persisted fetched models across restarts with permanent model deletion and direct per-model settings access, and merged stray pin SVGs into the main compiled icon set.
- Hardened LaTeX recursion depth and symbol-boundary substitution, fixed closed empty code fences and plain currency handling in Markdown, preserved all Lorebook V3 fields when toggling World Book switches, and removed dead FFI, Rust, Dart, and localization code.

### QA and tooling

- Expanded `bistre_guard` and `bistre_lints` with strict dead-code scanning (`just dead-code --strict`), empty-catch enforcement, `#[expect]`/`#![allow]` guardrails, and fail-closed CI checks.

## v1.1.0

### Android

- Fixed startup failure on Android where unmodifiable platform-channel vault key buffers threw `UnsupportedError`, and initialized `rustls-platform-verifier` over JNI before the first network request.
- Fixed the black adaptive launcher icon background with an opaque warm parchment plate, added a themed monochrome icon layer and notification icon, matched launch backgrounds and system bar icon brightness to light and dark themes, and hardened Keystore StrongBox fallback and next-start device erase.
- Reduced Android cold-start latency, memory, thread count, and APK size by bounding the Tokio runtime (2 workers and 4 blocking threads on Android), pre-warming the native library and vault key off the UI thread, minifying bundled locale assets, stripping non-arm64 JNI libraries, and clearing image and Markdown parse caches on memory pressure.

### UI and ergonomics

- Aligned the phone composer input vertically with its action controls and fixed the context ring seam on Vulkan.
- Aligned all Tool permissions rows uniformly so `Ask`, `Allow`, and `Off` controls never zig-zag on narrow screens or at 200% text.
- Unified `Reset` and `Save` actions below Title prompt, removed nested card-in-card boxes in Memory & Skills, and enforced one primary action per settings screen.
- Fixed the invisible stacked context breakdown bar, pinned the phone tab switcher close button to the top-end corner, prevented `Made by AI` from clipping in Studio Files, top-aligned empty Studio panels, stacked narrow World Book fields, and mirrored directional back and disclosure icons in RTL.

### CI and tooling

- Sharded Flutter CI tests 3 ways in parallel with desktop builds, cached Android SDK and NDK provisioning, combined desktop Rust builds, and added parallel lock-free static checks to local `just check-all`.

## v1.0.0

### Updating from v0.2.2

v0.2.2 downloads and verifies updates but cannot install them, so install v1.0.0 once from GitHub Releases. From v1.0.0 on, Settings > Updates & Storage installs a verified update for you. Your chats and settings stay on the device.

### Updates

- Install update: on Windows the setup runs silently and Bistre restarts, the AppImage replaces itself, Bistre's `.deb` or `.rpm` installs after your system asks for your password, and Android opens its installer.

### Media and voice

- Sounds and videos play in the app on Windows, Linux, and Android; a video opens in its own window. A file the player cannot play opens in its default app. On Linux this uses GStreamer, which the packages recommend.
- Live voice shows only on Windows, the one platform where Bistre streams the microphone. Dictation and Read aloud stay on every platform.

### Agents and tools

- A tool call that an MCP server answers with a task is followed until the task finishes, fails, or is cancelled.
- An approval request missed while the app was busy or reconnecting is asked again.
- Each model offers only the thinking levels its catalog lists.
- A web source opens in the browser from Studio Sources and Turn details.

## v0.2.2

### Updating from v0.1.2

v0.1.2 reads only the old update format, so install v0.2.2 once from GitHub Releases. Later versions update in the app. Your chats and settings stay on the device.

### Projects and agents

- Projects: group chats under a name, a folder, and instructions. A chat in a project works in that folder and sends the project's instructions, shown on their own row of the context gauge. The sidebar lists each project with its chats, Settings > Projects edits them and reviews the folder's hooks, and the chat settings move a chat between projects.
- Any number of chats can reply at once. Each keeps its own Stop, live text, tool steps, and approvals; the sidebar marks a chat that is replying, waiting for you, finished while you were elsewhere, or stopped with a problem.
- Replies keep going after you close the window on desktop: a background engine serves the app, runs scheduled jobs, and stops when it has nothing to do. On Android a foreground service follows live replies.
- Scheduled runs start a real chat with the job's assistant, mode, and project, and each job chooses what happens when a tool needs approval and nobody is watching: skip it and go on, run file tools and the shell without asking in a separate worktree copy (at most 8 kept for review), or wait in the chat.
- Chat goal (`/goal`), side questions (`/btw`), Summarize into a new chat, Branch into a new chat, messages left out of the context, and a limit on how many messages are sent as history.
- Finished replies show their tool steps as one folded checklist, with the thinking between them.
- Computer use on desktop and phone use on Android: one tool for screenshots, clicks, typing, keys, and scrolling. Off by default, and every call asks first.

### Writing

- Manuscript tools: Plan scene adds a writing brief after the beats; Write summary fills the chapter summary from its scenes and lists contradictions with earlier chapters; Rewrite, Expand, Shorten, and Polish replace the selection or the whole scene in place, unsaved.
- Draft my reply writes your next message as the chat's persona into the composer, after what you already typed.
- Translate a message as a new version of it; new chats name themselves after the first reply.

### Files and media

- A file viewer for pictures, text, and documents, with Copy, Save a copy, and Open on the platforms that allow them.
- Paste and drop files and pictures into the composer; text longer than 8,000 characters joins the message as a `.txt` file.
- Studio > Files lists every file of a chat: sent, made by the AI, and edited workspace files with Rewind.
- Replies can carry pictures and speech; picture, speech, and video models can answer a chat turn, and a cut-off video job is fetched again by Try again.
- Attachments: the file type comes from the extension or the file's first bytes; a file that cannot be sent becomes a note to the model and a notice, never a silent drop.
- Chats export with their files as a zip and import back, and Erase everything on this device runs at the next start.

### Providers and models

- OpenRouter is a starter provider, with its reasoning details replayed and data collection denied on every request.
- The model catalog refreshes daily from OpenRouter and LiteLLM with prices, limits, and what each model can take in and put out.
- Provider share codes copy a provider's settings; the API key is left out unless you include it.
- Web sources a reply used are listed in Studio > Sources and Turn details.
- Turn details shows the raw request and response.
- Settings > Default models shows what paid requests were for over the last 30 days, and sets how full a chat gets before it is shortened.
- The MCP Registry can be searched from Settings > Agent; added servers start turned off.
- Skills install from a GitHub link, a folder, or a zip, and a reply can be saved as a skill.

### Appearance and settings

- Display settings: show or hide your name, the files you sent, thinking and tool cards, the model and provider, chat list dates, and the model icon; fold code blocks; set the code text size. Every display setting now changes the chat and the chat list.
- Assistants: duplicate an assistant, keep saved prompts, and set an opening message.
- Windows: a shortcut that works from any app (`Ctrl+Alt+Shift+B` by default) brings Bistre to the front on a new chat. Change it or turn it off in Settings > Shortcuts.
- Settings search finds every page by its labels.
- New app icon with no background plate.

### Changed

- Provider replies follow each provider's protocol more closely: a cut-off reply offers Continue, refusals and errors name their reason, and retries share one budget per provider.
- Each MCP server keeps one session instead of starting again for each call.
- Search keeps working when its index is damaged and finds Chinese, Japanese, and Korean text and parts of words.
- Shortening a conversation is reversible: summaries can be edited, the model can recall what was shortened, and `/compact` takes what to keep.
- Streaming, search, and long chats do less work per update. The retry notice says which try failed and counts down to the next.
- The context gauge names Workspace instructions (from `AGENTS.md`) apart from Project instructions.

### Fixed

- An update is offered only when it is newer than the installed build: the release tool refuses a tag that differs from the version built into the app, so an installed update is never offered again.
- Pasting text works when copied files or pictures cannot be read (for example on Linux without `wl-paste` or `xclip`).
- The retry notice names its reason in words instead of a raw code.
- Folder paths keep their order in right-to-left languages.

### Not yet

- Audio and video in replies have no in-app player; a web source can be copied but not opened from the app.
- The background engine has not had a live run on Linux, and Android and Linux paste and drop have not had live runs.

## v0.1.2

- Provider protocol hardening, live agent tools, the Files API, MCP 2026-07-28 support, and voice and UI upgrades.

## v0.1.1

- Windows installer, and Linux `.deb`, `.rpm`, and AppImage packages.

## v0.1.0

- First public release.
