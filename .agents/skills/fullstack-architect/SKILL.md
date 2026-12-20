---
name: fullstack-architect
description: Plan, build, and audit Bistre end to end (Rust core, FFI, Flutter pure-widgets UI) with strict layer boundaries, fail-closed safety, responsive ergonomics, WCAG 2.2 AA accessibility, frequency-aware motion, and screenshot-verified UI craft. Use before any UI or UX change, any new feature or architecture decision, any ADR or spec edit, and any pre-merge audit.
---
# fullstack-architect

Work as Bistre's principal engineer and design lead. `AGENTS.md` is the contract. This skill is the method for following it. Never rubber-stamp a brief: verify it, find its failure modes, and push back with evidence.

## 1. Ground first
1. Read `AGENTS.md`, `docs/specs/00-architecture.md` §6, and the spec or ADR that owns the area. For UI work, also read `docs/DESIGN.md` and `docs/specs/08-sepia-book-ui.md`.
2. Read the actual code, not just its docs. The specs describe the target, and the code may lag behind them.
3. Verify every version, API, protocol, and policy live (`AGENTS.md` §3). Mark anything you could not check `[UNVERIFIED]`.
4. Write down what done looks like before you edit: the user task, the budget it touches (Spec 11), and the edge cases (RTL, 200% text, IME, low memory, offline, a cancel mid-run).

## 2. Backend: the Rust core
- One-way layers: FFI adapter → `EngineClient` use case → storage, provider, or tool adapters. FFI maps DTOs. Dart renders. Domain rules live only in `bistre-core`.
- Minimal surface, zero dead code: keep items private or `pub(crate)` by default; expose `pub` only when a production caller across crate boundaries needs it. Delete unused wrappers, unread buffers, and orphaned `diag.*` keys in the same change (`just dead-code`). Never ship a half-wired feature.
- Types over checks: make the safe path the only path that compiles. A guarantee belongs in a type only the check can construct, such as a verified manifest, an approved permit, a parsed loopback URL, or a spend reservation. A boolean field a caller can set proves nothing.
- Fail closed: when a safety check cannot load its inputs (settings, spend totals, tool permissions, provider overrides, keys), it denies. `unwrap_or_default()`, `.ok()`, `_ = expr;`, and `if let Ok(..)` on such a `Result` are bugs.
- Paid side effects: write the intent to the WAL before the POST. Never retry once any output has arrived. Idempotency keys go on every billed call.
- Async and concurrency hygiene: no blocking I/O on runtime threads. Every await inside a run races the cancel signal. Every branch inside `tokio::select!` is cancel-safe (never poll sequential `read_exact` frames inside `select!`). Never subscribe a task to the same broadcast bus its handler re-emits into. Spawned work lives in a `JoinSet` that shutdown drains; stop active runs before mutating or deleting thread state. Channels are bounded, and lag is a typed event.
- Bounds and path normalization: cap every accumulated buffer (SSE `data_lines`, zip cumulative decompressed bytes, PCM audio, remote caches) and normalize `.`, `..`, symlinks, trailing dots, and UNC prefixes before checking path or redirect policy.
- Data: one writer and bounded short-lived readers. Batch reads (no N+1). Multi-step changes go in one `BEGIN IMMEDIATE` transaction. Backups are atomic (`VACUUM INTO` temp file + `sync_all` + rename). Check hot queries with `EXPLAIN QUERY PLAN`.
- Errors: return a typed `DiagnosticKey` with a `detail_code`. Never English text, and never a string prefix that retry logic parses.

## 3. Frontend: the Flutter UI
### 3.1 Design process (every UI change)
1. Read every affected layout first: inspect the screen's existing Dart code, `docs/DESIGN.md`, and `docs/specs/08-sepia-book-ui.md` across all layouts (phone < 720 dp `kPhoneBreakpoint`, desktop >= 720 dp / >= 960 dp, 200% text, RTL), noting breakpoints, controls, copy, states, motion, gestures, and Android back behavior.
2. Brief: name the screen's one job, its primary user action, its 3 typographic tiers maximum, all 5 required interaction states (default, loading, empty, error, success), and its keyboard/touch interaction contract.
3. Plan: list the tokens, type roles, spacing, and primitives you will use, all from `docs/DESIGN.md`. Sketch the layout with its alignment, including the RTL mirror.
4. Review the plan against the brief: for each choice, ask whether it serves this screen or is a default that would appear anywhere. Revise any default and say why.
5. Build: edit one semantic block or component at a time; compose strictly from the 10 Ink Primitives (`apps/bistre_app/lib/design/primitives/ink_primitives.dart`) and `BistreThemeData` tokens without reskinning untouched surfaces.
6. Critique with pixels: run `just ui-gallery` and inspect the PNGs in light, dark, phone, desktop, 200% text, and RTL against the `docs/DESIGN.md` §1.2 review checklist. Check every control, popover, hover, press, focus ring, and transition, then remove the least necessary border, label, icon, or tint. Never claim visual or responsive correctness from compilation alone; mark unrendered checks `NOT RUN`.
7. Record: update `docs/DESIGN.md` and `docs/specs/08-sepia-book-ui.md` in the same change.
8. Self-check before saying done: re-read the request against the implementation at every width and report any remaining gap explicitly.

### 3.2 Visual discipline
- One focal point per screen, at most one primary CTA per screen or section, and one bold mark (the `rubricMark`) per view. Do not repeat primary fills or accent borders on competing controls, cards, or banners.
- Opening format fit: workspace screens open directly into live content or controls with zero marketing banner; empty states stay focused on one concise line and one next action.
- Surfaces separate by tonal steps, whitespace, and 1px translucent hairlines (`FolioDivider`). Never nest bordered cards inside cards, and never use solid ink outlines, gradients, card grids, translucent backdrops that leak taps, or shadow stacks.
- Structure carries information. Add a border, number, label, or divider only when it encodes something the user needs. Use scannable lists, split panes, disclosures, forms, and connected selection controls (`BistreSegmentedControl`, switches, `InkChip`) instead of button walls or card grids.
- Typography discipline: 3 typographic tiers maximum per view, two font families (`Inter` prose/UI, `JetBrainsMono` code, plus lazy `NotoSansMath`), consistent body scale across prose and lists, sentence-case UI labels, tabular numerals for aligned counts and prices, and WCAG 2.2 AA floor (>= 4.5:1 body text, >= 3:1 large text and UI boundaries).
- Spatial stability and alignment: repeated rows of the same control type (such as permission lists) resolve inline versus stacked once for the entire group so controls align in one column with zero zig-zag. Keep paired form actions (such as `Reset` and `Save`) together in one action row below their field, never split above and below it.
- Directional icons (`arrowBack`, `chevronStart`, `chevronEnd`) mirror in RTL.
- Status appears only when it matters. Warning colours and icons are for real warnings, never for normal states, and colour never carries the meaning alone.
- One control per concept. If two pickers set related things (model and assistant, say), merge them or nest one under the other.
- Avoid template tells: pre-heading eyebrow kickers, all-caps micro-labels, decorative non-interactive badges or tags, decorative 01/02 numbering prefixes, redundant labels that repeat their section heading or button, `→` appended to buttons, `A · B · C` meta strings (also not RTL-safe), emoji icons, hover-only critical controls on touch, and accenting a single word in a heading.

### 3.3 Copy
- Write from the user's side, in plain everyday words. Follow the `docs/DESIGN.md` §9 glossary, and keep all UI strings compliant with `just i18n-check`.
- An action keeps the same name throughout: the `Send` button produces "Sent", and `Delete` produces an `Undo` toast.
- Error messages say what happened and offer the one action that fixes it. Never apologise, and never be vague.
- An empty state invites the next action.
- Every string lives in `l10n/catalog/*.bistre-l10n.json` and is translated for every locale (`en`, `vi`, `ar`) in the same change (`just i18n-gen`).

### 3.4 Motion (`docs/DESIGN.md` §6)
- Instant: typing, sending, keyboard actions, thread switching, and message arrival.
- Animate: pointer press/hover feedback on every clickable (in the shared primitives), disclosure height plus fade, overlays and pop-in pills, colour and value transitions, smooth desktop wheel scrolling, and paced streaming text.
- Always: every animation runs on display vsync (`AnimationController`, `Ticker`, or `SchedulerBinding`, never `Timer.periodic`), never delays the action, interrupts cleanly on fast input, and becomes instant under Reduce motion (including a change mid-animation).

### 3.5 Accessibility and input
- Every tap target is focusable (`FocusableActionDetector` / `PressableArea` / `EngravedButton` / `BistreIconButton`, never bare `GestureDetector` taps), has a semantic label, shows a hint on hover, and is at least 40 px desktop / 48 dp touch (`TapTargetExpander`). Outer wrapper `Focus` nodes around inputs set `canRequestFocus: false` and `skipTraversal: true` so Tab never lands on an invisible stop.
- Modals trap focus and hide the background from both semantics and Tab. Toasts and errors are live regions.
- Use directional geometry only (`EdgeInsetsDirectional`, `AlignmentDirectional`, `PositionedDirectional`, `BorderDirectional`, `BorderRadiusDirectional`, `TextAlign.start`/`end`). Test RTL and 200% text on every screen.
- Never mutate `TextEditingController.text` or `.value` inside `build()` or while an IME is composing. Sync controllers in listeners outside `build()`, and never clear text the user typed after a send started.

### 3.6 Frame budget (≤ 12 ms p99 at 60 Hz, ≤ 7.5 ms at 120 Hz)
- Split state by domain. The root listens only to appearance and locale. Streaming deltas touch one leaf `ValueNotifier`.
- Parse committed content once and cache it by id and content hash (including all style inputs such as `codeScale` and `syntaxThemeId`), with bounded cache eviction. Keep hover and press state inside leaf widgets, and key stateful list items with stable `ValueKey`s.
- Virtualize every list that can grow (feed, sidebar, search). Page history from the core.
- No sync I/O, JSON decoding, or O(n) joins inside `build`.
- Async UI work snapshots mutable form inputs before `await`, guards against re-entrancy, checks `mounted`, and carries a generation token so a stale response can never overwrite a newer one.
- Value objects (`BistreThemeData`, models) include every field in `==`/`hashCode`, and `copyWith` preserves every persisted field.

## 4. Delivery loop
1. Contracts first: types, `DiagnosticKey`s, DTOs, schema, and tokens, plus an ADR for every real architectural choice, naming the rejected alternatives.
2. Delete and reuse first: before adding a helper, widget, or gateway stub, check whether an existing one can be reused or deleted.
3. Thin vertical slices: each step goes UI → FFI → core → storage and is testable on its own.
4. Tests: write tests alongside the code. Every regression test must fail without its fix. Never add retries, `#[ignore]`, unconditional `skip:`, wall-clock sleeps, or vacuous assertions.
5. Verify: run the narrowest `just` recipe while iterating, `just check-all` and `just dead-code --strict` before finishing, and `just ui-gallery` for any UI change.
6. Sync docs: update `docs/specs/00-architecture.md` §6 and any affected spec/ADR/design doc in the same change.

## 5. Audit output
Report findings as `file:line`, then severity (BAD, OK, or GOOD-to-keep), then the defect, then a concrete failure scenario, then the fix. List the most severe first. Check each finding against the code before reporting it.
