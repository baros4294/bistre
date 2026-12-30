# Bistre UI Style Showcase

This document presents three clean-sheet UI architectures for Bistre alongside the current baseline shell. Every image below renders from compiled Flutter widgets in `apps/bistre_app/test/style_showcase/` using bundled `Inter` and `JetBrainsMono` fonts.

## Shared Design Constraints

Every proposal applies direct architectural replacement: it rejects timid incremental patches, replaces weak layout layers from scratch against ground-truth baselines, and never relaxes stretch targets. Each concept also applies show-don't-tell UI/UX by communicating state, hierarchy, and actions visually through layout, typography, icons, and live telemetry instead of redundant explanatory copy.

All three concepts keep Bistre's existing visual and ergonomic invariants locked by automated tests in `apps/bistre_app/test/style_showcase/style_showcase_test.dart`:

- Exact baseline font sizes: every text node resolves through `BistreTypography` and `resolveInkTextStyle` at `baseFontSizePx = 14.0` (`26.6`, `21.56`, `15.96`, `14.0`, `13.0`, `12.5`, `11.5`, `11.0`, and `10.08 dp`) with zero deviation.
- Soot-brown pigment palette: all structural chromatic surfaces stay inside OKLCH `H = 52 to 68 deg` in both Dark and Sepia modes.
- Critical-only red: red (`H = 26 deg`) appears only on errors and destructive actions.
- APCA contrast gates: body prose meets `|Lc| >= 75` (capped below `-Lc 90` in Dark mode to prevent halation), and UI labels meet `|Lc| >= 60`.
- Geometry and touch ergonomics: sibling action-bar controls align within `<= 1.5 dp` vertical center delta, Settings dropdowns align within `<= 0.5 dp` width and right-edge delta, and mobile viewports enforce `>= 44 dp` touch targets (`48 dp` on fork nodes).
- Zero nested bordered cards, zero decorative pill stacks, and zero horizontal chip rows.

## Architectural Overview

The 2x2 overview compares the current boxed sidebar and hairline shell against the three structural proposals at `1920x1080`.

![Baseline vs Concepts A, B, and C in Dark mode](style_showcase/hero_comparison_dark.png)

## Concept A: Inkwell Manuscript

Inkwell Manuscript removes the permanent boxed sidebar wall and edge-to-edge bottom divider bar so conversation turns read as a continuous sheet.

- Whisper edge rail: a `44 dp` index rail on the left edge shows session tick marks, an active dot, and a `^B` summon indicator that opens the unified tonal sidebar on demand.
- Margin-anchored metadata: on wide desktop viewports (`1440x900`), timestamps, model attribution, tabular token telemetry (`FontFeature.tabularFigures()`), and tool anchors sit in the outer margins beside the `720 dp` prose column.
- Bubble-free dialogue: user prompts sit in a quiet borderless tonal wash, and assistant turns flow directly onto the canvas with flush inline expandable tool traces.
- Floating command dock: a lifted `radius.lg = 14` composer dock sits above the bottom edge with a single aligned action bar and no outer box border.

### Concept A Dark (`1440x900`)

![Concept A Inkwell Manuscript in Dark mode](style_showcase/desktop_dark_concept_a_inkwell_manuscript.png)

### Concept A Sepia (`1440x900`)

![Concept A Inkwell Manuscript in Sepia mode](style_showcase/desktop_sepia_concept_a_inkwell_manuscript.png)

## Concept B: Branching Loom

Branching Loom turns Bistre's local-first DAG branching engine into a visible spatial instrument instead of hiding forks behind `< 1 / 2 >` arrows.

- Continuous Bezier branch spine: a `1.5 px` soot-ochre line rendered with `CustomPainter` runs down the left gutter and curves smoothly into fork junctions.
- Inline split-branch comparison: fork junctions display two parallel response columns directly inside the conversation flow with tabular latency and token metrics plus a single `Promote branch` action.
- Live DAG topology minimap: the unified sidebar embeds a `CustomPainter` topology graph showing conversation nodes, curved branch edges, and the active path in warm ochre.
- Mobile fork thread: at `390x844`, the branch spine collapses to the left edge with a `48 dp` fork node tap target that opens a vertical branch switcher sheet.

### Concept B Dark (`1440x900`)

![Concept B Branching Loom in Dark mode](style_showcase/desktop_dark_concept_b_branching_loom.png)

### Concept B Sepia (`1440x900`)

![Concept B Branching Loom in Sepia mode](style_showcase/desktop_sepia_concept_b_branching_loom.png)

## Concept C: Kiln and Stone

Kiln and Stone replaces flat `1 px` wireframe container borders with tactile tonal depth calibrated in OKLCH.

- Borderless tonal planes: surfaces separate through OKLCH lightness steps (`0.025` to `0.04 L`), subtle `1 px` directional top catch-lights, and soft ambient contact shadows.
- Carved recessed input well: the bottom composer recesses into the canvas with an inner top shadow, a bottom catch-light, and a warm focus ring on keyboard traversal.
- Flush recessed tool wells: tool executions sit inside recessed horizontal bands embedded in the `720 dp` prose column with monospace output and right-aligned tabular timing.
- Tactile unified sidebar: active session rows render as carved inset depressions with uniform `16 dp` trailing chevrons and aligned timestamps.

### Concept C Dark (`1440x900`)

![Concept C Kiln and Stone in Dark mode](style_showcase/desktop_dark_concept_c_kiln_and_stone.png)

### Concept C Sepia (`1440x900`)

![Concept C Kiln and Stone in Sepia mode](style_showcase/desktop_sepia_concept_c_kiln_and_stone.png)

## Mobile Layouts (`390x844`)

Three `390x844` mobile viewports render side by side at `1:1` logical scale: Concept A in Dark mode, Concept B in Sepia mode with the `48 dp` fork node and vertical branch switcher sheet, and Concept C in Dark mode with the recessed composer well.

![Mobile triptych for Concepts A, B, and C at 390x844](style_showcase/mobile_concepts_triptych.png)

## Interactive Overlays and Settings Specimens

The overlay board pairs an unlimited-item searchable vertical model picker (fuzzy substring highlight, tabular context-window column, and inline reasoning effort slider with `Adaptive effort` switch) beside a single-column Settings drill-down surface (`Settings > Providers > OpenRouter`) with uniform `212 dp` dropdown widths, aligned action controls, and a critical-only red `Delete provider` action.

![Interactive model picker and single-column Settings specimens](style_showcase/specimen_interactions_and_overlays.png)

## Verification

Run these commands from the repository root to reproduce every check and regenerate all nine screenshots:

```bash
dart format --output=none --set-exit-if-changed apps/bistre_app/test/style_showcase
dart analyze --fatal-infos --fatal-warnings apps/bistre_app
flutter test apps/bistre_app/test/style_showcase/
./target/release/bistre-tool check --with-fmt
```
