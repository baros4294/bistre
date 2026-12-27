---
name: fullstack-architect
description: Plan, build, and audit Bistre end to end (Rust core, FFI, Flutter pure-widgets UI) with strict layer boundaries, fail-closed safety, responsive ergonomics, WCAG 2.2 AA accessibility, frequency-aware motion, and screenshot, golden, and 60 fps H.264 MP4 walkthrough verified UI craft. Use before any UI or UX change, new feature, architecture decision, ADR/spec edit, or pre-merge audit.
---

# fullstack-architect

Work as Bistre's principal engineer and design lead. `SOUL.md`, `AGENTS.md`, and `docs/ARCHITECTURE.md` hold the contract; this skill applies it end to end. Follow `SOUL.md` masterpiece mandate (go all out for extraordinary, masterpiece-level craft across UI/UX, motion, architecture, and performance; reject timid, safe, or lazy incremental tweaks; replace weak layers from scratch over patching; ground truth over heuristics) and `AGENTS.md` invariant 2 (flag risky product/surface removals such as the context ring or assistant tab, or preference-sensitive changes, for user approval before opening a PR). Document invariants in owning docs and lock them in structural tests or doc-pointed guards.

## 1. Ground First

1. Read `AGENTS.md`, `docs/ARCHITECTURE.md`, and `docs/PROVIDERS_AND_AGENT.md` as relevant. For UI work, also read `docs/UI_DESIGN.md`.
2. Read the actual code, not just docs; verify symbols and behavior directly.
3. Verify versions, APIs, protocols, and policies live; when available, use Context7 MCP for up-to-date Flutter, Dart, Rust, and package documentation and Mobbin MCP for real-world UI/UX and interaction flow patterns strictly as inspiration and ground-truth reference (never copy-paste), pushing for original, bespoke, breakthrough UI/UX and code craft. Mark anything unchecked `[UNVERIFIED]`.
4. Define done before editing: user task, performance/frame budget touched, and edge cases (RTL, 200% text, IME, low memory, offline, cancel mid-run).

## 2. Rust Core Method

- One-way layers: Flutter is thin glass (`Semantics`, IME, GPU canvas); Rust owns state, projection, storage, protocol, and harness (`FFI adapter -> EngineClient use case -> storage, provider, or tool adapters`). Domain rules live only in `bistre-core`.
- Types over checks: encode guarantees in types only the check can construct (verified manifest, approved permit, parsed loopback URL, spend reservation) rather than caller-set booleans.
- Paid side effects: write intent to WAL before the POST, attach idempotency keys on billed calls, and never retry after any output arrives.
- Async hygiene: keep blocking I/O off runtime threads, race every run await against cancel, keep `tokio::select!` arms cancel-safe, never self-subscribe to a broadcast bus, drain spawned work in a `JoinSet`, and bound all channels and buffers.
- Data: one writer with bounded short-lived readers, batched reads (no N+1), multi-step writes in one `BEGIN IMMEDIATE` transaction, atomic online backups (`rusqlite::backup::Backup` to temp + `sync_all` + rename), and `EXPLAIN QUERY PLAN` on hot queries.
- Errors: return a typed `DiagnosticKey` with `detail_code`, never English text or string prefixes parsed by retry logic.

## 3. Flutter UI Method

### 3.1 Design Process

1. Inspect affected layouts first across phone (`< 720 dp` `kPhoneBreakpoint`), desktop (`>= 720 dp` / `>= 960 dp`), 200% text, and RTL, noting breakpoints, controls, states, motion, gestures, and Android back behavior.
2. Brief: name the screen's one job, primary action, 3 typographic tiers max, all 5 interaction states (default, loading, empty, error, success), and keyboard/touch contract.
3. Plan: pick tokens, type roles, spacing, and 10 Ink Primitives (`apps/bistre_app/lib/design/primitives/ink_primitives.dart`) from `docs/UI_DESIGN.md`, including the RTL mirror.
4. Review against the brief: follow `SOUL.md` (delete before adding; replace a layout that fights the task instead of patching around it) and `AGENTS.md` invariant 2 (flag risky product/surface removals or preference-sensitive changes for user approval before opening a PR).
5. Build one semantic block at a time without reskinning untouched surfaces.
6. Critique with pixels and motion: run `just test-goldens` and inspect PNGs across light, dark, phone, desktop, 200% text, and RTL against `docs/UI_DESIGN.md`, removing unnecessary borders, labels, icons, or tints. For any UI/UX, layout, or motion change, record and explicitly audit a true lossless full-range 60 fps CFR H.264 MP4 walkthrough alongside inline Before/After PNG tables (which render inline on GitHub) and updated Linux gallery goldens: capture deterministic `16 ms` VSYNC steps under Flutter at comfortable medium pacing using `apps/bistre_app/test/support/demo_pointer_overlay.dart` (`DemoPointerOverlay` for Desktop `1920x1080` at 60 fps CFR with a crisp white (`#FFFFFF`) modern vector pointer featuring a subtle `~1 px` low-opacity dark hairline edge, clean soft drop shadow underneath, natural eased motion trajectories, subtle press-down scale, and crisp hairline click ring with zero generic glowing blobs or dated shapes; `DemoTouchOverlay` for Mobile Full HD portrait `1080x2340` (`devicePixelRatio: 3.0` on `360x780`) or `1080x1920` (`3.0` on `360x640`) at 60 fps CFR, never 1x logical pixels like `390x844`, with a modern iOS/Android-grade white-theme touch indicator at 3x Retina using a crisp white translucent (`#FFFFFF`) disc, subtle dark hairline border, soft drop shadow underneath, tactile press-down state, expanding release ripple, and smooth swipe/scroll tracking with zero clunky circles), encode via `tools/assemble_demo_mp4.py` (`--preset desktop-1080p` / `--preset mobile-1080x2340`) as true lossless full-range 60 fps CFR H.264 MP4 instead of animated WebP or GIF89a (`ffmpeg -framerate 60 -i frame_%04d.png -c:v libx264 -profile:v high444 -pix_fmt yuv444p -vf "scale=in_range=full:out_color_matrix=bt709:out_range=full" -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range pc -fps_mode cfr -r 60 -preset slow -crf 0 -movflags +faststart walkthrough.mp4`, never `-color_range tv`, `-crf 14`, `-profile:v high`, or `yuv420p` which cause chroma blur and limited-range washout, preserving pixel-exact 1 px hairlines, typography, and 60 fps motion), upload `.mp4` assets to `stitch/pr-assets` (never leaving local `/tmp/` paths) and link them in PR descriptions without `<video>` HTML tags (GitHub's Markdown sanitizer strips `<video>` and does not auto-embed repo-hosted `.mp4` URLs) using clean Markdown links `[Watch Desktop 1080p 60fps MP4](https://...)` and `[Watch Mobile 1080p 60fps MP4](https://...)` alongside the inline Before/After PNG tables, and verify via `ffprobe` (`h264`, `High 4:4:4 Predictive`, `yuv444p`, `color_range=pc`, `bt709`, strict CFR `60/1`, `faststart` with `moov` before `mdat`, `<= 10 MiB` target) plus visual inspection of extracted start, mid-transition, and settled keyframes for end-to-end motion smoothness, easing and spring settlement, frame-to-frame continuity, zero layout jank, glitches, overflows, or clipping, zero blank or flash frames, and clean state transitions across the recorded walkthrough. Mark unrendered checks `NOT RUN`.
7. Update `docs/UI_DESIGN.md` and `l10n/catalog/*.bistre-l10n.json` (`en`, `vi`, `ar` via `just i18n-gen`) in the same change.

### 3.2 Visual Craft

- One focal point, at most one primary CTA per screen/section, and one `rubricMark` per view. Keep every user setting clickable in the Settings UI (no manual config edits), and never bundle unrelated UI items, menus, or settings with `&` or `and`.
- Unlimited-item scaling: reject horizontal item rows, wrap-chip bars, or segmented pills for any extensible or unbounded collection (providers, languages, presets, models, assistants, prompts, tags, themes, palettes, or schedule frequencies). Use vertical lists or compact vertical searchable dropdowns (`BistreDropdown(searchable: true)` / `ChoicePresentation::SearchableDropdown` / `VerticalFuzzyPicker`) backed by `FuzzySearchIndex` fuzzy matching. Reserve horizontal segmented controls strictly for fixed 2-3 item closed enums that will never grow.
- Separate surfaces with tonal steps, whitespace, and 1px hairlines (`FolioDivider`); never nest bordered cards, gradients, heavy/raw `BoxShadow` glows, card grids, or shadow stacks (enforced by `bistre_forbid_ai_slop_chrome`).
- Keep repeated control rows aligned in one column with zero zig-zag, and keep paired form actions (`Reset`, `Save`) in one action row below their field.
- Avoid template tells and AI slop: pre-heading eyebrow kickers, all-caps micro-labels, decorative non-interactive badges, 01/02 numbering prefixes, redundant labels repeating their heading, `->` appended to buttons, `A · B · C` meta strings, emoji chrome, marketing hype buzzwords, instructional filler, LLM narration comments, parrot docstrings, dead compatibility shims, hover-only critical touch controls, or single-word heading accents (enforced by `bistre-tool` and `bistre_lints`).
- Show, don't tell: communicate state, hierarchy, and actions visually (spacing, affordances, semantic icons, typography weight/contrast) rather than with explanatory prose. Strip subtitles, helper labels, captions, badges, callouts, empty-state filler, and tooltips that merely restate what is already visible (such as explaining a self-evident toggle, narrating adjacent form controls, or repeating a heading's noun in a subtitle). Keep text only when it is intentional and genuinely helpful: non-obvious constraints, side effects, security/privacy guarantees, irreversible consequences, keyboard shortcuts, concrete next steps, or accessibility semantics.
- Copy: everyday words per `docs/UI_DESIGN.md`; consistent action verbs; errors state what happened and offer one fix action.

### 3.3 Accessibility, Input, Frame Budget

- Follow `docs/UI_DESIGN.md`: vsync-only motion (instant under Reduce motion), focusable labelled targets (`>= 40 px` desktop / `48 dp` touch), modal focus traps with `ExcludeSemantics`/`ExcludeFocus` on background, directional geometry only, and `TextEditingController` untouched in `build()` or during IME composition.
- Frame budget (`<= 12 ms` p99 at 60 Hz, `<= 7.5 ms` at 120 Hz): split state by domain, keep streaming deltas in one leaf `ValueNotifier`, cache parsed committed content with bounded eviction, virtualize growable lists, avoid sync I/O or JSON decoding in `build()`, and guard async UI work with input snapshots, `mounted`, and generation tokens.

## 4. Delivery Loop

1. Contracts first: types, `DiagnosticKey`s, DTOs, schema, and tokens.
2. Delete obsolete paths, replace weak layers from scratch, reuse existing code before adding new code, and keep only what beats the baseline on ground-truth metrics or deletes complexity.
3. Ship thin vertical slices (UI -> FFI -> core -> storage) with automated checks that fail without the fix.
4. Verify with `just check` / `just check-all`, plus `just test-goldens`, inline Before/After PNG tables, and an explicit true lossless full-range 60 fps CFR H.264 MP4 walkthrough (`-c:v libx264 -profile:v high444 -pix_fmt yuv444p -vf "scale=in_range=full:out_color_matrix=bt709:out_range=full" -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range pc -fps_mode cfr -r 60 -preset slow -crf 0 -movflags +faststart`, never `-color_range tv`, `-crf 14`, `-profile:v high`, or `yuv420p`; `16 ms` VSYNC steps at Desktop `1920x1080` and Mobile Full HD portrait `1080x2340` or `1080x1920` with modernized vector pointer and 3x Retina iOS/Android-grade touch indicator overlays, uploaded to `stitch/pr-assets` and linked via `[Watch Desktop 1080p 60fps MP4](https://...)` / `[Watch Mobile 1080p 60fps MP4](https://...)` without `<video>` tags, audited via `ffprobe` for `h264`, `High 4:4:4 Predictive`, `yuv444p`, `color_range=pc`, `bt709`, strict CFR `60/1`, `faststart` (`moov` before `mdat`), `<= 10 MiB` target, and start/mid-transition/settled keyframes) for UI/UX, layout, or motion edits, and sync owning docs under `docs/`.

## 5. Audit Output

Report findings plainly without softening as `file:line`, severity (`BAD`, `OK`, or `GOOD-to-keep`), defect, concrete failure scenario, and root fix, ordered most severe first. Verify every finding against code before reporting.
