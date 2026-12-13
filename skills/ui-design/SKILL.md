---
name: ui-design
description: Design, implement, or refine Bistre mobile and desktop UI components and layouts following DESIGN.md, docs/design/design.md, and fullstack-architect with high information density, responsive ergonomics, and WCAG 2.2 AA accessibility.
non_triggers:
  - Backend, API, CLI, database, or non-visual state logic
reads:
  - DESIGN.md
  - docs/DESIGN_TOKENS.md
  - docs/design/design.md
  - .agents/skills/fullstack-architect/SKILL.md
  - state/SESSION_STATE.md
writes:
  - UI components, design primitives, localization entries, and UI/accessibility tests
  - state/SESSION_STATE.md
---

# Skill: UI Design

## Procedure

1. Read `DESIGN.md`, `docs/DESIGN_TOKENS.md`, `docs/design/design.md`, and `.agents/skills/fullstack-architect/SKILL.md`. Inspect existing primitives and screens before writing widgets.
2. Define the view structure before editing:
   - Information hierarchy (3 typographic tiers max) and presentation pattern (scannable list, split pane, disclosure, form; avoid card grids).
   - Responsive adaptation using the single canonical `kPhoneBreakpoint` (720 dp) across phone (360-430 dp), desktop (>= 720 dp / >= 960 dp), 200% text scale, and RTL.
   - All 5 required interaction states (default, loading, empty, error, success).
3. Edit one semantic block or component at a time; compose strictly from Bistre's 10 Ink Primitives (`apps/bistre_app/lib/design/ink_primitives.dart`) and `BistreThemeData` tokens without reskinning untouched surfaces.
4. Enforce keyboard focus (`FocusableActionDetector` / `PressableArea` / `EngravedButton` / `BistreIconButton`, never bare `GestureDetector` taps), 40 px desktop / 48 dp touch targets (`TapTargetExpander`), directional geometry only, ambient Reduce motion, and `TextEditingController` IME safety.
5. Run `flutter test`, `./scripts/agent-check.sh`, and `just ui-gallery`, then inspect the generated PNGs across phone, desktop, light, dark, 200% text, and RTL.

## Safety Guardrails

- Reject stock AI visual defaults: gradients, gratuitous card borders/shadows, low-contrast muted text (< 4.5:1 body / < 3:1 UI boundaries), hover-only critical controls on touch, and translucent overlay backdrops that leak taps.
- Never hardcode UI strings (add localized entries to `l10n/catalog/{en,vi,ar}.bistre-l10n.json` and run `just i18n-gen`).
- Never claim visual or responsive correctness from compilation alone; mark unrendered checks as `NOT RUN`.

## Verification Check

- Confirm zero analyzer/lint errors (`flutter analyze apps/bistre_app`) and passing widget/a11y/RTL/200% tests.
- Confirm rendered PNGs from `just ui-gallery` have zero overflow, clipped controls, or overlapping chrome; report any `NOT RUN` check in the end-of-turn summary.
