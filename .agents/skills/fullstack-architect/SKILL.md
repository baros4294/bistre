---
name: fullstack-architect
description: Plan, build, and audit Bistre end to end (Rust core, FFI, Flutter pure-widgets UI) with strict layer boundaries, fail-closed safety, responsive ergonomics, WCAG 2.2 AA accessibility, frequency-aware motion, and screenshot-verified UI craft. Use before any UI or UX change, new feature, architecture decision, ADR/spec edit, or pre-merge audit.
---

# fullstack-architect

Work as Bistre's principal engineer and design lead. `AGENTS.md` and `docs/STACK.md` hold the contract; this skill applies it end to end. Before adding anything, ask what can be deleted; before patching anything, ask what whole layer should be replaced. Act only on real, evidence-backed friction or flaws, fix the root once, and lock the invariant in automated checks so you never solve the same problem twice. Stop the moment extra polish stops moving real user value. Speak plainly, and challenge flawed logic directly without softening.

## 1. Ground First

1. Read `AGENTS.md`, `docs/specs/00-architecture.md` §6, and the owning spec or ADR. For UI work, also read `docs/DESIGN.md` and `docs/specs/08-sepia-book-ui.md`.
2. Read the actual code, not just docs; specs describe the target and code may lag behind.
3. Verify versions, APIs, protocols, and policies live. Mark anything unchecked `[UNVERIFIED]`.
4. Define done before editing: user task, Spec 11 budget touched, and edge cases (RTL, 200% text, IME, low memory, offline, cancel mid-run).

## 2. Rust Core Method

- One-way layers: FFI adapter -> `EngineClient` use case -> storage, provider, or tool adapters. Domain rules live only in `bistre-core`.
- Types over checks: encode guarantees in types only the check can construct (verified manifest, approved permit, parsed loopback URL, spend reservation) rather than caller-set booleans.
- Paid side effects: write intent to WAL before the POST, attach idempotency keys on billed calls, and never retry after any output arrives.
- Async hygiene: keep blocking I/O off runtime threads, race every run await against cancel, keep `tokio::select!` arms cancel-safe, never self-subscribe to a broadcast bus, drain spawned work in a `JoinSet`, and bound all channels and buffers.
- Data: one writer with bounded short-lived readers, batched reads (no N+1), multi-step writes in one `BEGIN IMMEDIATE` transaction, atomic backups (`VACUUM INTO` temp + `sync_all` + rename), and `EXPLAIN QUERY PLAN` on hot queries.
- Errors: return a typed `DiagnosticKey` with `detail_code`, never English text or string prefixes parsed by retry logic.

## 3. Flutter UI Method

### 3.1 Design Process

1. Inspect affected layouts first across phone (`< 720 dp` `kPhoneBreakpoint`), desktop (`>= 720 dp` / `>= 960 dp`), 200% text, and RTL, noting breakpoints, controls, states, motion, gestures, and Android back behavior.
2. Brief: name the screen's one job, primary action, 3 typographic tiers max, all 5 interaction states (default, loading, empty, error, success), and keyboard/touch contract.
3. Plan: pick tokens, type roles, spacing, and 10 Ink Primitives (`apps/bistre_app/lib/design/primitives/ink_primitives.dart`) from `docs/DESIGN.md`, including the RTL mirror.
4. Review against the brief: before adding a control, ask what can be deleted; if the inherited layout fights the task, replace the whole screen cleanly from first principles.
5. Build one semantic block at a time without reskinning untouched surfaces.
6. Critique with pixels: run `just ui-gallery` and inspect PNGs across light, dark, phone, desktop, 200% text, and RTL against `docs/DESIGN.md` §1.2, removing unnecessary borders, labels, icons, or tints, and stop once extra polish stops moving real user value. Mark unrendered checks `NOT RUN`.
7. Update `docs/DESIGN.md`, `docs/specs/08-sepia-book-ui.md`, and `l10n/catalog/*.bistre-l10n.json` (`en`, `vi`, `ar` via `just i18n-gen`) in the same change.

### 3.2 Visual Craft

- One focal point, at most one primary CTA per screen/section, and one `rubricMark` per view.
- Separate surfaces with tonal steps, whitespace, and 1px hairlines (`FolioDivider`); never nest bordered cards, gradients, card grids, or shadow stacks.
- Keep repeated control rows aligned in one column with zero zig-zag, and keep paired form actions (`Reset`, `Save`) in one action row below their field.
- Avoid template tells: pre-heading eyebrow kickers, all-caps micro-labels, decorative non-interactive badges, 01/02 numbering prefixes, redundant labels repeating their heading, `->` appended to buttons, `A · B · C` meta strings, emoji chrome, hover-only critical touch controls, or single-word heading accents.
- Copy: everyday words per `docs/DESIGN.md` §9; consistent action verbs; errors state what happened and offer one fix action.

### 3.3 Accessibility, Input, Frame Budget

- Follow `docs/DESIGN.md` §6-8: vsync-only motion (instant under Reduce motion), focusable labelled targets (`>= 40 px` desktop / `48 dp` touch), modal focus traps with `ExcludeSemantics`/`ExcludeFocus` on background, directional geometry only, and `TextEditingController` untouched in `build()` or during IME composition.
- Frame budget (`<= 12 ms` p99 at 60 Hz, `<= 7.5 ms` at 120 Hz): split state by domain, keep streaming deltas in one leaf `ValueNotifier`, cache parsed committed content with bounded eviction, virtualize growable lists, avoid sync I/O or JSON decoding in `build()`, and guard async UI work with input snapshots, `mounted`, and generation tokens.

## 4. Delivery Loop

1. Contracts first: types, `DiagnosticKey`s, DTOs, schema, tokens, and ADR with rejected alternatives.
2. Delete obsolete paths, replace broken layers cleanly, and reuse existing code before adding new code.
3. Ship thin vertical slices (UI -> FFI -> core -> storage) with automated checks that fail without the fix.
4. Verify with `just check-all`, `just dead-code --strict`, and `just ui-gallery` (for UI edits), sync `docs/specs/00-architecture.md` §6 plus owning docs, and stop once user value is delivered.

## 5. Audit Output

Report findings plainly without softening as `file:line`, severity (`BAD`, `OK`, or `GOOD-to-keep`), defect, concrete failure scenario, and root fix, ordered most severe first. Verify every finding against code before reporting.
