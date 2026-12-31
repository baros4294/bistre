---
name: fullstack-architect
description: Plan, build, and audit Bistre end to end (Rust core, FFI, Flutter pure-widgets UI) with strict layer boundaries, fail-closed safety, responsive ergonomics, WCAG 2.2 AA accessibility, frequency-aware motion, and screenshot, golden, and 60 fps H.264 MP4 walkthrough verified UI craft. Use before any UI or UX change, new feature, architecture decision, design doc edit, or pre-merge audit.
---

# fullstack-architect

Work as Bistre's principal engineer and design lead. `SOUL.md`, `AGENTS.md`, `docs/ARCHITECTURE.md`, and `docs/UI_DESIGN.md` hold the contracts; this skill applies them end to end. Replace weak layers from scratch over timid patches, document invariants in their single owning doc, and lock them in structural tests or doc-pointed guards. Flag risky surface removals (context ring, assistant tab) or preference-sensitive changes for user approval before opening a PR (`AGENTS.md` invariant 2).

## 1. Ground First

1. Read `AGENTS.md`, `docs/ARCHITECTURE.md`, and `docs/PROVIDERS_AGENT.md` as relevant. For UI work, read `docs/UI_DESIGN.md`.
2. Read the actual code, not just docs; verify symbols and behavior directly.
3. Verify versions, APIs, protocols, and policies from official docs or source code directly. Analyze user friction directly and design original local-first workflows grounded in objective human psychology (never clone competitor UI). Mark anything unchecked `[UNVERIFIED]`.
4. Define done before editing: user task, frame or latency budget touched, and edge cases (RTL, 200% text, IME, low memory, offline, cancel mid-run).

## 2. Rust Core Method

- One-way layers and pure-core / effectful-shell separation: Flutter stays a thin UI layer (`Semantics`, IME, GPU canvas, zero duplicated domain logic); Rust owns state, projection, storage, protocol, and harness (`FFI adapter -> EngineClient use case -> storage, provider, or tool adapters`). Pure domain codecs and state machines live in `bistre-protocol`; effectful runtime adapters live in `bistre-core`, `bistre-storage`, `bistre-daemon`, and `bistre-ffi`.
- Deep modules and low cognitive load: build Ousterhout deep modules with simple interfaces hiding real depth; avoid single-use wrapper traits or pass-through boilerplate; keep nesting shallow via early returns and guard clauses; eliminate atoms of confusion and preserve locality of behavior.
- Parse, don't validate: push invariants into types at boundaries (verified manifest, approved permit, parsed loopback URL, spend reservation) and model protocols with typestate and closed enums. Prefer cache-friendly zero-copy layouts, zero silent fallbacks, and zero unjustified `.unwrap()`/`.expect()` (`rust-prod-unwrap-expect`).
- Paid side effects: write intent to SQLite WAL before the HTTP POST, attach idempotency keys on billed calls, and never auto-retry after any output arrives.
- Async hygiene: keep blocking I/O off runtime threads (`tokio::task::block_in_place` banned in `clippy.toml`), race every run await against cancel, keep `tokio::select!` arms cancel-safe, never self-subscribe to a broadcast bus, drain spawned work in `ErasedJoinSet`, and bound all channels and buffers.
- Data: single writer with bounded short-lived readers, batched reads (no N+1), multi-step writes in one `BEGIN IMMEDIATE` transaction, atomic online backups (`rusqlite::backup::Backup` to temp + `sync_all` + rename), and `EXPLAIN QUERY PLAN` on hot queries.
- Errors: return a typed `DiagnosticKey` with `detail_code`, never English text or string prefixes parsed by retry logic.

## 3. Flutter UI Method

### 3.1 Design Process

1. Inspect affected layouts first across Material Design 3 breakpoints (`docs/UI_DESIGN.md`), 200% text scale, Arabic RTL, gestures, and Android back behavior.
2. Brief: name the screen's one job, primary action, 3 typographic tiers max, all 5 interaction states (default, loading, empty, error, success), and keyboard/touch contract.
3. Plan: choose OKLCH/APCA tokens, `4/8 dp` grid spacing, rounded-rectangle radii, 2 font families max, and 10 Ink Primitives (`apps/bistre_app/lib/design/primitives/ink_primitives.dart`) from `docs/UI_DESIGN.md`, including RTL mirroring.
4. Review against `SOUL.md` (delete before adding; replace a layout that fights the task instead of patching around it) and `AGENTS.md` invariant 2.
5. Build one semantic block at a time without reskinning untouched surfaces.
6. Critique with pixels and motion: run `just test-goldens` and `apps/bistre_app/test/ui_guards/`, inspect PNGs across light, sepia, dark, phone (`390x844`), desktop (`1440x900`), 200% text, and RTL, and remove unnecessary borders, labels, icons, or tints. For any UI/UX, layout, or motion PR, attach inline Before/After PNG tables, updated Linux gallery goldens, and audited Desktop + Mobile 60 fps MP4 walkthroughs per `docs/UI_DESIGN.md` (`MP4 Walkthrough Verification`). Mark unrendered checks `NOT RUN`.
7. Update `docs/UI_DESIGN.md` and `l10n/catalog/*.bistre-l10n.json` (`en`, `vi`, `ar` via `just i18n-gen`) in the same change.

### 3.2 Visual Craft Checklist

Follow `docs/UI_DESIGN.md` for all color, contrast, grid, radius, navigation, typography, motion, smooth-scroll, and KISS 4-provider rules, plus these per-screen checks:

- Focal clarity: one focal point, at most one primary CTA per screen or section, and one `rubricMark` per view. Every user setting must be clickable in Settings UI; never bundle unrelated items, menus, or settings with `&` or `and`.
- Surface restraint: separate surfaces with tonal steps, whitespace, rounded rectangles, and 1 px hairlines (`FolioDivider`); reject nested bordered boxes, gratuitous gradients, heavy/raw `BoxShadow` glows, card grids, and standalone colorized left-border blockquote/callout bars without a rounded-rectangle container (`bistre_forbid_ai_slop_chrome`).
- Clean UI copy: reject pre-heading eyebrow kickers that duplicate titles, all-caps micro-labels, decorative non-interactive badges, `01/02` numbering prefixes, redundant labels repeating their heading, `->` appended to buttons, `A · B · C` meta strings, decorative emoji chrome, hover-only critical touch controls, and single-word heading accents.
- Show, don't tell: communicate state, hierarchy, and actions visually rather than with redundant explanatory prose. Strip filler subtitles, captions, and tooltips that merely restate visible UI, while keeping helpful UX context (non-obvious constraints, side effects, privacy guarantees, irreversible consequences, shortcuts, concrete next steps, and `Semantics`).
- Unlimited-item scaling: use vertical lists or compact vertical searchable dropdowns (`BistreDropdown(searchable: true)` / `ChoicePresentation::SearchableDropdown` / `VerticalFuzzyPicker` backed by `FuzzySearchIndex`) for every growable collection; reserve horizontal segmented controls strictly for fixed 2-3 item closed enums.

### 3.3 Accessibility, Input, and Frame Budget

- Follow `docs/UI_DESIGN.md` for critically damped zero-bounce vsync transitions (`0 ms` under reduced motion), smooth scrolling (`BistreScrollBehavior`), `< 1.0 s` skeleton suppression, directional geometry, compile-time `required bool technical` LTR technical inputs, modal focus traps (`ExcludeSemantics`/`ExcludeFocus`), and `TextEditingController` safety during `build()` and IME composition.
- Compose small `const` immutable widgets without single-use wrapper layers, use exhaustive sealed `switch` over closed state hierarchies, keep nesting shallow (`bistre_forbid_deep_nesting`), ban `IntrinsicHeight`/`IntrinsicWidth` in scroll lists (`bistre_forbid_perf_slop_widgets`), and coalesce SSE streaming via `scheduleFrameCallback` without word-burst chunking or token fade-ins.
- Frame budget (`<= 12 ms` p99 at 60 Hz, `<= 7.5 ms` at 120 Hz): split state by domain, keep streaming deltas in one leaf `ValueNotifier`, cache parsed committed content with bounded eviction, virtualize growable lists, isolate composer/sidebar/active tile redraws with `RepaintBoundary`, avoid sync I/O or JSON decoding in `build()`, and guard async UI work with input snapshots, `mounted`, and generation tokens.

## 4. Delivery Loop

1. Contracts first: types, `DiagnosticKey`s, DTOs, schema, and tokens.
2. Delete obsolete paths, replace weak layers from scratch, reuse existing code before adding new code, and keep only what beats ground-truth baselines or removes net complexity.
3. Ship thin vertical slices (UI -> FFI -> core -> storage) with automated checks that fail without the fix.
4. Verify with `just check` / `just check-all` (plus `just test-goldens`, Before/After PNG tables, and audited 60 fps MP4 walkthroughs for UI/UX, layout, or motion edits), and sync owning docs under `docs/`.

## 5. Audit Output

Report findings plainly without softening as `file:line`, severity (`BAD`, `OK`, or `GOOD-to-keep`), defect, concrete failure scenario, and root fix, ordered most severe first. Verify every finding against code before reporting.
