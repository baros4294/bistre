---
name: fullstack-architect
description: Plan, build, and audit Bistre end to end (Rust core, FFI, Flutter pure-widgets UI) with strict layer boundaries, fail-closed safety, responsive ergonomics, WCAG 2.2 AA accessibility, frequency-aware motion, and screenshot, golden, and 60 fps H.264 MP4 walkthrough verified UI craft. Use before any UI or UX change, new feature, architecture decision, design doc edit, or pre-merge audit.
---

# fullstack-architect

Work as Bistre's principal engineer and design lead. `SOUL.md`, `AGENTS.md`, and `docs/ARCHITECTURE.md` hold the contract; this skill applies it end to end. Follow `SOUL.md` direct architectural replacement mandate (reject timid, safe, or lazy incremental patches; replace weak layers from scratch over patching; beat ground-truth baselines or delete net complexity; never relax stretch targets to match current baselines), grounded in objective human visual and cognitive psychology (OKLCH perceptual uniformity, APCA/WCAG contrast, halation control, simultaneous contrast, Gestalt grouping, Fitts's and Hick's laws, Miller's working-memory limits, preattentive hierarchy) paired with restrained creativity, anti-me-too competitor parity (use competitors and Mobbin strictly to identify user friction and workflow expectations; never clone or copy competitor UI or features; design original local-first workflows), empirical code-architecture science (Ousterhout deep modules with simple interfaces hiding real depth over single-use wrapper traits or pass-through boilerplate, shallow control-flow nesting via early returns and guard clauses, zero atoms of confusion, locality of behavior, and pure-core / effectful-shell separation), and strict technical writing (ASD-STE100: active voice, concrete nouns, minimal markdown, zero U+2014 em dashes, zero buzzwords or metaphors). Follow `AGENTS.md` invariant 2 (flag risky product or surface removals such as the context ring or assistant tab, or preference-sensitive changes, for user approval before opening a PR). Document invariants in owning docs and lock them in structural tests or doc-pointed guards.

## 1. Ground First

1. Read `AGENTS.md`, `docs/ARCHITECTURE.md`, and `docs/PROVIDERS_AND_AGENT.md` as relevant. For UI work, also read `docs/UI_DESIGN.md`.
2. Read the actual code, not just docs; verify symbols and behavior directly.
3. Verify versions, APIs, protocols, and policies live; when available, use Context7 MCP for up-to-date Flutter, Dart, Rust, and package documentation. Use competitors and Mobbin MCP strictly to identify user friction and workflow expectations; never clone or copy competitor UI or features; design original local-first workflows grounded in objective human visual and cognitive psychology. Mark anything unchecked `[UNVERIFIED]`.
4. Define done before editing: user task, performance/frame budget touched, and edge cases (RTL, 200% text, IME, low memory, offline, cancel mid-run).

## 2. Rust Core Method

- One-way layers and pure-core / effectful-shell separation: Flutter is a thin UI layer (`Semantics`, IME, GPU canvas, zero duplicated business/domain logic); Rust owns state, projection, storage, protocol, and harness (`FFI adapter -> EngineClient use case -> storage, provider, or tool adapters`). Pure domain codecs and state machines live in `bistre-protocol`; effectful runtime adapters live in `bistre-core`, `bistre-storage`, `bistre-daemon`, and `bistre-ffi`.
- Ousterhout deep modules and low cognitive load: prefer deep modules with simple interfaces hiding real depth over single-use wrappers, pass-through indirection, or shallow boilerplate layers; keep control-flow nesting shallow with early returns and guard clauses; eliminate atoms of confusion (ambiguous precedence, side effects inside expressions, clever one-liners, obscured mutation); preserve locality of behavior.
- Parse, don't validate; typestate and closed enums: push invariants into types at boundaries (verified manifest, approved permit, parsed loopback URL, spend reservation) and model protocols and lifecycles with typestate and closed enums so invalid states are unrepresentable at compile time. Prefer cache-friendly data-oriented layouts and zero-copy borrowing where practical, with zero silent fallback shims and zero unjustified `.unwrap()` or `.expect()` in production paths (`rust-prod-unwrap-expect`).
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
6. Critique with pixels and motion: run `just test-goldens` and inspect PNGs across light, dark, phone, desktop, 200% text, and RTL against `docs/UI_DESIGN.md`, removing unnecessary borders, labels, icons, or tints. For any UI/UX, layout, or motion change, capture, encode, upload, and audit the Desktop `1920x1080` and Mobile `1080x2340` / `1080x1920` 60 fps CFR H.264 High@L4.2 MP4 walkthroughs (16 ms VSYNC steps) alongside inline Before/After PNG tables and updated Linux gallery goldens following the canonical specification in `docs/UI_DESIGN.md` (`MP4 Walkthrough Verification`). Merging UI/app PRs to `main` automatically refreshes showcase hero PNGs and 60 fps MP4 walkthroughs via `.github/workflows/publish-demo-assets.yml`. Mark unrendered checks `NOT RUN`.
7. Update `docs/UI_DESIGN.md` and `l10n/catalog/*.bistre-l10n.json` (`en`, `vi`, `ar` via `just i18n-gen`) in the same change.

### 3.2 Visual Craft

- One focal point, at most one primary CTA per screen/section, and one `rubricMark` per view. Keep every user setting clickable in the Settings UI (no manual config edits), and never bundle unrelated UI items, menus, or settings with `&` or `and`.
- Dark brown soot-and-sepia pigment palette and critical-only red: preserve the dark brown soot-and-sepia pigment palette of "Bistre" across all built-in themes and Color Studio (`AppearanceThemeCustomizer`, `BistreColorPicker`). Reserve red strictly for critical states or destructive actions (`statusErr`, destructive confirmations); never use aggressive or decorative red on everyday primary buttons, badges, or accents (enforced by `bistre_forbid_non_critical_red` and `bistre-palette-critical-red`).
- Unlimited-item scaling: reject horizontal item rows, wrap-chip bars, or segmented pills for any extensible or unbounded collection (providers, languages, presets, models, assistants, prompts, tags, themes, palettes, or schedule frequencies). Use vertical lists or compact vertical searchable dropdowns (`BistreDropdown(searchable: true)` / `ChoicePresentation::SearchableDropdown` / `VerticalFuzzyPicker`) backed by `FuzzySearchIndex` fuzzy matching. Reserve horizontal segmented controls strictly for fixed 2-3 item closed enums that will never grow.
- Separate surfaces with tonal steps, whitespace, and 1px hairlines (`FolioDivider`); never nest bordered cards, gradients, heavy/raw `BoxShadow` glows, card grids, or shadow stacks (enforced by `bistre_forbid_ai_slop_chrome`).
- Keep repeated control rows aligned in one column with zero zig-zag, and keep paired form actions (`Reset`, `Save`) in one action row below their field.
- Avoid generic UI patterns and template filler: pre-heading eyebrow kickers, all-caps micro-labels, decorative non-interactive badges, 01/02 numbering prefixes, redundant labels repeating their heading, `->` appended to buttons, `A · B · C` meta strings, emoji chrome, marketing buzzwords, instructional filler, LLM narration comments, parrot docstrings, dead compatibility shims, hover-only critical touch controls, or single-word heading accents (enforced by `bistre-tool` and `bistre_lints`).
- Show, don't tell: communicate state, hierarchy, and actions visually (spacing, affordances, semantic icons, typography weight/contrast) rather than with explanatory prose. Strip subtitles, helper labels, captions, badges, callouts, empty-state filler, and tooltips that merely restate what is already visible (such as explaining a self-evident toggle, narrating adjacent form controls, or repeating a heading's noun in a subtitle). Keep text only when it is intentional and genuinely helpful: non-obvious constraints, side effects, security/privacy guarantees, irreversible consequences, keyboard shortcuts, concrete next steps, or accessibility semantics.
- Copy: everyday words per `docs/UI_DESIGN.md`; consistent action verbs; errors state what happened and offer one fix action.

### 3.3 Accessibility, Input, Frame Budget

- Follow `docs/UI_DESIGN.md`: vsync-only motion (instant under Reduce motion), focusable labelled targets (`>= 40 px` desktop / `48 dp` touch), modal focus traps with `ExcludeSemantics`/`ExcludeFocus` on background, directional geometry only, and `TextEditingController` untouched in `build()` or during IME composition.
- Flutter/Dart engineering discipline: keep Flutter as a thin UI layer over Rust projections (zero duplicated domain logic), compose small focused `const` immutable widgets without single-use wrapper layers, use exhaustive sealed `switch` expressions and statements over closed state hierarchies, keep control-flow nesting shallow via early returns and guard clauses (`bistre_forbid_deep_nesting`), and isolate redraws with localized `RepaintBoundary` and narrow listenable scopes.
- Frame budget (`<= 12 ms` p99 at 60 Hz, `<= 7.5 ms` at 120 Hz): split state by domain, keep streaming deltas in one leaf `ValueNotifier`, cache parsed committed content with bounded eviction, virtualize growable lists, avoid sync I/O or JSON decoding in `build()`, and guard async UI work with input snapshots, `mounted`, and generation tokens.

## 4. Delivery Loop

1. Contracts first: types, `DiagnosticKey`s, DTOs, schema, and tokens.
2. Delete obsolete paths, replace weak layers from scratch, reuse existing code before adding new code, and keep only what beats the baseline on ground-truth metrics or deletes complexity.
3. Ship thin vertical slices (UI -> FFI -> core -> storage) with automated checks that fail without the fix.
4. Verify with `just check` / `just check-all`, plus `just test-goldens`, inline Before/After PNG tables, and an audited 60 fps CFR H.264 High@L4.2 MP4 walkthrough (following `docs/UI_DESIGN.md` `MP4 Walkthrough Verification`) for UI/UX, layout, or motion edits, and sync owning docs under `docs/`.

## 5. Audit Output

Report findings plainly without softening as `file:line`, severity (`BAD`, `OK`, or `GOOD-to-keep`), defect, concrete failure scenario, and root fix, ordered most severe first. Verify every finding against code before reporting.
