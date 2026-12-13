# Bistre Design Tokens Index

Single source of truth for exact hex palettes, contrast ratios, typography metrics, motion curves, and screen anatomy is `docs/design/design.md` (implemented in `apps/bistre_app/lib/design/bistre_theme.dart` and `apps/bistre_app/lib/design/bistre_decorations.dart`). Never duplicate raw hex values outside `bistre_theme.dart` and `docs/design/design.md`.

## Surface and Ink Tokens (`BistreThemeData`)

- Surfaces: `bgCanvas`, `bgSurface`, `bgElevated`, `borderHairline`, `hoverTint`, `selectionFill`, `scrim` across 9 curated presets (`Warm Sepia`, `Warm Dark`, and 7 optional presets) with 4-surface WCAG AA auto-contrast (`readableInk`).
- Inks and accents: `inkPrimary` (AAA), `inkSecondary` (AAA), `inkMuted` (AA), `accentWax`, `onAccentWax`, `accentBrass` (focus rings and active highlights).
- Semantic status (always paired with icon + text): `statusOk`, `statusWarn`, `statusErr`.

## Typography and Iconography

- Bundled offline OFL fonts (<= 2.0 MiB total): `Inter` (400/500/600/700), `JetBrainsMono` (400/500), lazy `NotoSansMath` (400), plus user local OS/font-file selection.
- Semantic roles (`BistreTypography`): `titleLarge`, `titleMedium`, `bodyProse`, `bodyCompact`, `labelStrong`, `captionMeta`, `codeBlock`.
- Icons: pre-compiled offline `.vec` graphics (`BistreUiIcon`, `LabIcon`, `AssistantPresetIcon`); zero Material Icons, zero external CDNs, zero chrome emojis.

## Spacing, Radii, Breakpoints, and Primitives

- Spacing scale (`BistreSpacing`): 4, 8, 12, 16, 24, 32, 48 dp (directional `EdgeInsetsDirectional` only).
- Radii: 6 (chips/inputs), 10 (surfaces/bubbles), 14 (composer/modals), 999 (pills).
- Breakpoint: single canonical `kPhoneBreakpoint` (720 dp) for phone vs desktop adaptation; 960 dp for docked Studio/Inspector.
- 10 Ink Primitives (`apps/bistre_app/lib/design/ink_primitives.dart`): `BistreScaffold`, `FolioSurface`, `InkText`, `EngravedButton`, `WaxSealBadge`, `QuillInput`, `FolioDivider`, `InkChip`, `FolioOverlay`, `EngravedIcon`.
