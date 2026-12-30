# Bistre UI and UX Style Showcase

This document presents four visual, typographic, color, motion, and component directions for Bistre. All images come from compiled Flutter widget renders under `apps/bistre_app/test/style_showcase/` using bundled `Inter` and `JetBrainsMono` fonts, `.vec` icons, and live `BistreOklch` and `BistreContrast` calculations. No production library, Rust crate, or localization file is modified in this review draft.

## Perceptual and Cognitive Foundation

Every direction enforces the same human vision and ergonomics baselines from `docs/UI_DESIGN.md`:

- Perceptual uniformity in OKLCH: all surfaces and primary accents stay inside the soot-and-sepia pigment band (`H = 52 to 68 deg`). Critical red (`H = 26 deg`) appears only on errors and destructive actions so preattentive threat signaling stays unambiguous.
- Polarity-aware APCA contrast: body prose stays at or above `|Lc| 75`, dark mode body ink stays capped below `-Lc 90` to prevent astigmatic halation on dark canvases, secondary labels stay at or above `|Lc| 60`, and hairline dividers sit near `Lc 15 to 22`.
- Gestalt grouping and hierarchy: surfaces separate through stepped OKLCH lightness (`0.02 to 0.04 L`) and 1 px hairlines rather than nested bordered boxes, decorative pills, or thick colorized left bars.
- Fitts and Hick ergonomics: desktop rows use `32 to 36 dp` hit heights with `32x32 dp` icon slots, mobile touch targets enforce `44 to 48 dp` minimum bounds, and growable collections use searchable vertical lists instead of horizontal chip rows.
- Critically damped motion: transitions use zero overshoot and zero bounce (`0 ms` press and `disableAnimations`, `80 ms` hover, `100 ms` close, `140 ms` open, `160 ms` accordion, `200 ms` sidebar and route) paired with smooth VSYNC scrolling.
- Direct architectural replacement and show-don't-tell UI: once a direction is chosen, reject timid incremental patches, replace weak visual layers from scratch against ground-truth baselines, never relax stretch targets, and communicate state through layout, typography, icons, and live metrics rather than redundant explanatory copy.

## Direction Summaries

- Direction 0 (Current Baseline): reproduces the exact `BistreThemeData.warmDark` palette (`#1A1816` canvas, `#24211F` sidebar, `-Lc 88` body ink), `268 dp` sidebar, `36 dp` rows, `760 dp` reading width, `14.0 px / 1.60` prose, and `16 dp` composer radius as a fixed control reference.
- Direction 1 (Umber Precision): focuses on architectural clarity with `Lc 18` hairlines, a distinct `0.026 L` sidebar-to-canvas lightness step, a `720 dp` prose rail, tighter `Inter` `14.5 px / 1.54` hierarchy in weights `400/500/600`, uniform trailing control alignment, a `2 dp` calibrated keyboard focus ring, and flat inline tool disclosures.
- Direction 2 (Sepia Reading Room): targets long-session reading comfort by capping dark body contrast at `-Lc 77` (below the `-Lc 82` halation ceiling), pairing a warm sepia parchment light theme (`+Lc 91`), expanding prose rhythm to `15.5 px / 1.72` with `20 dp` block gaps inside the `720 dp` rail, and separating containers via borderless tonal steps and Gestalt proximity.
- Direction 3 (Drafting Workbench): targets dense desktop workflows with `244 dp` sidebar width, compact `32 dp` desktop sidebar rows, `JetBrainsMono` with `FontFeature.tabularFigures()` on timestamps and token telemetry, `13.5 px / 1.48` prose, and a low-height `10 dp` radius composer.

## Desktop Dark Mode Comparison (1440x900)

### Direction 0: Current Baseline (Dark)

![Direction 0 Current Baseline Desktop Dark](style_showcase/desktop_dark_d0_baseline.png)

### Direction 1: Umber Precision (Dark)

![Direction 1 Umber Precision Desktop Dark](style_showcase/desktop_dark_d1_umber_precision.png)

### Direction 2: Sepia Reading Room (Dark)

![Direction 2 Sepia Reading Room Desktop Dark](style_showcase/desktop_dark_d2_sepia_reading_room.png)

### Direction 3: Drafting Workbench (Dark)

![Direction 3 Drafting Workbench Desktop Dark](style_showcase/desktop_dark_d3_drafting_workbench.png)

## Desktop Light and Sepia Comparison (1440x900)

### Direction 1: Umber Precision (Light)

![Direction 1 Umber Precision Desktop Light](style_showcase/desktop_light_d1_umber_precision.png)

### Direction 2: Sepia Reading Room (Sepia Parchment)

![Direction 2 Sepia Reading Room Desktop Sepia](style_showcase/desktop_light_d2_sepia_reading_room.png)

### Direction 3: Drafting Workbench (Light)

![Direction 3 Drafting Workbench Desktop Light](style_showcase/desktop_light_d3_drafting_workbench.png)

## Mobile Viewport Comparison (390x844)

All mobile layouts enforce `>= 44 dp` touch targets on header navigation, composer add, microphone, and send actions while keeping header chrome minimal.

### Direction 1: Umber Precision (Mobile Dark)

![Direction 1 Umber Precision Mobile](style_showcase/mobile_d1_umber_precision.png)

### Direction 2: Sepia Reading Room (Mobile Sepia)

![Direction 2 Sepia Reading Room Mobile](style_showcase/mobile_d2_sepia_reading_room.png)

### Direction 3: Drafting Workbench (Mobile Dark)

![Direction 3 Drafting Workbench Mobile](style_showcase/mobile_d3_drafting_workbench.png)

## Component, Overlay, Token, and Motion Specimens

### Searchable Vertical Picker and Settings Controls

This specimen pairs an unlimited-item searchable vertical model picker (fuzzy search input with calibrated keyboard focus ring, tabular match count, tabular context windows, inline reasoning effort control, and zero horizontal chip rows) with a single-column settings panel (`BistreSwitch` toggles, uniform `220 dp` trailing dropdowns with `16 dp` chevrons, single-expand disclosure, aligned action bar within `<= 1.5 dp` vertical center delta, and critical-only red on `Delete vault`).

![Component and Overlay Specimen](style_showcase/specimen_overlays_and_controls.png)

### OKLCH Tokens, APCA Contrast, and Critically Damped Motion

All OKLCH coordinates and signed APCA `Lc` values below are computed live during the Flutter test run from `BistreOklch.fromArgb` and `BistreContrast.apcaContrast`. The lower strip plots the critically damped response curves (`0 ms`, `80 ms`, `100 ms`, `140 ms`, `160 ms`, and `200 ms`) with zero overshoot and `16.6 ms` VSYNC pacing.

![OKLCH Tokens and Motion Specimen](style_showcase/specimen_tokens_and_motion.png)

## Regenerating the Showcase

Run the self-contained Flutter widget test suite from `apps/bistre_app`:

```bash
flutter test apps/bistre_app/test/style_showcase/
```
