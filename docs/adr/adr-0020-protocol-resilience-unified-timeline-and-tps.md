# ADR-0020: Protocol Resilience, Unified Thinking and Tool Timeline, and Accurate TPS

- Status: Accepted

## Context
Live usage across desktop and phone surfaces exposed five systemic gaps:
1. Assistant tool turns split reasoning and tool steps into separate cards, lacked a continuous live status strip, and left Studio Sources empty after built-in `web_fetch` and `web_search` runs.
2. HTTP 400 self-healing could downgrade reasoning or tools on unrelated parameter rejections, surfaced a generic red notice without stating what changed, and repeated known endpoint quirks on every turn.
3. Non-Gemini models lacked audio/video fallbacks, long replies lacked Gemini client-side continuation hops, interactive service tiers and async Batch API jobs were not exposed, and TPS calculations could inflate on summarized/redacted reasoning or multi-token initial SSE chunks.
4. Floating voice controls were missing during OS dictation, the Jump to latest control used a wide text button, and `BistreSegmentedControl` truncated 4-option rows on 360 dp phones and at 200% text scale.
5. The app icon shifted the book off-center to compensate for an oversized pen nib whose pale halo leaked on dark surfaces.

## Decisions
1. Surgical self-healing and 24-hour capability cache (`capability_cache.rs`, `error_policy.rs`):
   - Generic HTTP 400 responses run only non-degrading compatibility heals (`SAFE_COMPAT_LADDER`).
   - Quality-affecting heals (dropping reasoning, dropping tools, stripping service tier, stripping ZDR, budget fallback) run only when the error body matches the rejected field, and emit specific amber notices (`notice.heal.*`).
   - Discovered endpoint/model wire quirks persist for 24 hours in `kv_meta` (`provider.cap_cache.v1`, bounded to 256 entries) and apply proactively on subsequent turns.
2. Long decode, service tiers, and Batch API (`long_decode.rs`, `batch_jobs.rs`, `engine_batch.rs`):
   - Gemini client-side continuation loops (`MAX_CONTINUATION_HOPS = 16`) resend the frozen baseline payload with `continuationToken` / `continuation_token` and merge text, thinking, tools, grounding, and usage across hops, including under `store: false`.
   - Server-side `background: true` long decode with bounded SSE resume (`starting_after` / `last_event_id`) is strictly opt-in and disabled whenever `Private requests` (`store: false`) is active.
   - Interactive `ServiceTier` (`Auto`, `Standard`, `Flex`, `Priority`, `Fast`) and single-prompt async Batch API jobs (`/v1/batches`, `/v1/messages/batches`, `:batchGenerateContent`) are implemented in `bistre-core` and exposed over `EngineClient` and FFI.
3. Accurate TPS and TTFT accounting (`tps_metrics.rs`, `engine_usage_models.dart`):
   - Retry attempts reset the stream start clock.
   - `compute_tps_breakdown` excludes prompt prefill TTFT, subtracts server-side tool pauses and first-chunk tokens, guards against summarized/redacted reasoning inflation, and reconciles interrupted or uncounted streams with local BPE counts marked `usage_estimated`.
   - `UsageDetailsPill` separates `First response` from `First word` and switches between `Last request` and `Whole turn` on multi-step tool turns.
4. Media fallbacks and tool grounding (`media_fallback.rs`, `grounding.rs`, `engine_grounding.rs`):
   - Non-native audio attachments transcribe through a cached audio-capable provider fallback; non-native video attachments extract up to 6 bounded JPEG keyframes plus mono audio track via `ffmpeg` (`run_bounded`, 15 s timeout) without mutating canonical SQLite history.
   - Built-in `web_fetch` and `web_search` tool calls populate `thread_grounding` (with legacy backfill) alongside provider-native grounding, feeding both the inline `N Sources` drawer and Studio Sources.
5. Pure-widgets UI craft (`unified_thinking_tool_drawer.dart`, `live_run_status_bar.dart`, `floating_voice_pill.dart`, `bistre_controls.dart`, `bistre-icon.svg`):
   - One `UnifiedThinkingToolDrawer` merges interleaved `Thought #N` blocks, quiet read-only tool groups, approvals, diffs, and rewind into a single drawer per turn, paired with a vsync-driven `LiveRunStatusBar`.
   - Dictation and Live Voice share a bottom-center `FloatingVoicePill` stacked non-overlapping with an icon-only down-arrow `JumpToLatestPill`.
   - `BistreSegmentedControl` measures label widths with `TextPainter`, switching from single-row fit to balanced multi-row wrap (2 to 4 options) or horizontal `ScrollEdgeFade` strip (5+ options) with zero ellipsis truncation, and settings pages use responsive 16 dp phone / 28 dp desktop gutters.
   - Textbox placeholders describe expected input generically without hardcoded vendor, model, or example values.
- `apps/bistre_app/assets/icons/bistre-icon.svg` centers the book at `(256, 256)`, clips the pen halo inside the page, and reproportions the fountain nib across `.vec`, Windows `.ico`, Linux `.png`/`.svg`, and Android adaptive foregrounds.

## Rejected Alternatives
- Keeping separate tool and thinking cards: fragments multi-step turns and causes vertical clutter.
- Enabling server-side `background: true` under `Private requests`: violates zero-retention privacy defaults (`store: false`).
- Scaling down segmented control font sizes on narrow phones: hurts readability at 200% text; measuring widths and wrapping or scrolling preserves full legibility.

## Consequences & Verification
- Rust core tests verify negative capability caching, Gemini client-side continuation hops, background resume URL shapes, Batch API payloads and polling, TPS reconciliation, media fallbacks, surgical self-healing, and built-in tool grounding (`cargo nextest`).
- Flutter widget tests verify responsive `BistreSegmentedControl` at 360 dp and 200% text, `UnifiedThinkingToolDrawer` live peek/interleaving/approval force-open, non-overlapping `FloatingVoicePill` and `JumpToLatestPill`, `UsageDetailsPill` whole-turn switcher, specific amber self-healing notices, and `InlineSourcesDrawer`.
- UI gallery PNGs and rendered app icon previews verify light, dark, phone, desktop, RTL, and 200% text craft.
