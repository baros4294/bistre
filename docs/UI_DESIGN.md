# UI Design System (Sepia Book)

`apps/bistre_app` is a thin Flutter UI layer (`Semantics`, IME, GPU canvas) built strictly on `package:flutter/widgets.dart` with `uses-material-design: false`, while Rust owns state, projection, and storage (`docs/ARCHITECTURE.md`). Zero Material or Cupertino widgets, themes, or icons are imported. Follow `SOUL.md` for engineering standards, UX psychology, original local-first design, and minimalist Dart widget discipline (`const` widgets, exhaustive sealed `switch`, shallow nesting, localized `RepaintBoundary`).

## 1. Color System (OKLCH and APCA Lc)

Anchor all built-in palettes (`Light Bistre`, `Sepia`, `Dark Bistre`, `Pure Black`) and Custom Color Studio in warm soot-brown pigment OKLCH (`H = 52-68 deg`). Reserve `statusErr` (`status.critical`, `H = 26 deg`) strictly for fatal errors, danger warnings, and destructive actions; forbid saturated red on everyday primary buttons, badges, or accents (`bistre_forbid_non_critical_red`). Canonical preset hex values live in `docs/tokens/sepia_palettes.json` and mirror `BistreThemePreset.presets` (`apps/bistre_app/lib/design/theme/bistre_theme.dart`).

| Spec Token | Dart Token | Light Bistre (`day`) | Dark Bistre (`night`) | Role and Contrast Gate |
|---|---|---|---|---|
| `bg.canvas` | `bgCanvas` | `#F6F4F0` | `#1A1816` | Primary reading backdrop |
| `bg.sidebar` | `bgSurface` | `#EBE8E5` | `#24211F` | Sidebar, message surface, stepped `delta L ~ 0.02-0.05` (`C <= 0.015`) |
| `bg.surface` | `bgElevated` | `#FDFBFA` | `#2E2B28` | Composer sheet (`QuillInput`), popovers, overlays |
| `bg.code` | `codeBg` | `#EAE7E2` | `#161514` | Default code surface |
| `text.primary` | `inkPrimary` | `#1C1814` | `#E6E1DB` | Body (`14-16 dp`, `400`): `>= Lc 75`; dark capped `-Lc 75` to `-Lc 90` (`L ~ 0.89-0.91`) against halation |
| `text.secondary` | `inkSecondary` | `#4A433E` | `#C0BBB5` | UI labels (`12-14 dp`, `500`): `>= Lc 60`; headings/icons `>= Lc 45` |
| `text.muted` | `inkMuted` | `#605954` | `#A39E98` | Timestamps, counts, hints; placeholders/disabled (`disabledInk`) `>= Lc 30` |
| `accent.primary` | `accentWax` | `#57351C` | `#E5B583` | Primary CTA and emphasis (non-red pigment) |
| `accent.onPrimary` | `onAccentWax` | `#FCFAF7` | `#161411` | High-contrast ink on `accentWax` (`>= 7.0:1` AAA) |
| `accent.focus` | `accentBrass` | `#794B0B` | `#E5BC80` | Active tabs, interactive highlights, focus accent |
| `status.ok` | `statusOk` | `#285E41` | `#8DCBA4` | Verified state (always paired with icon + text) |
| `status.warn` | `statusWarn` | `#7E4E11` | `#DFB173` | Budget warning or degraded fallback |
| `status.critical` | `statusErr` | `#862A2B` | `#FAA29A` | Critical errors and destructive actions only (`H = 26 deg`) |
| `border.subtle` | `borderHairline` | `#1C1814` @ 16% | `#E6E1DB` @ 32% | 1 px translucent hairline dividers (`Lc 15-22`) |
| `border.focus` | `borderControl` | `#6D6660` | `#938E88` | Interactive outlines (`>= 3.0:1`, `>= 4.5:1` / `>= 7.0:1` High Contrast) |
| `state.selection` | `selectionFill` | `#C8923E` @ 21% | `#E5BC80` @ 24% | Text selection highlight |
| `state.hover` | `hoverTint` | `#1C1814` @ 7% | `#E6E1DB` @ 8% | `+6-8%` `text.primary` hover overlay (`+10%` focus + keyboard-only `2 dp` ring, `+10-12%` pressed) |
| `state.active` | `activeSelectionFill` | `surfaceWash` | `surfaceWash` | Tonal active-row wash derived against host surface |
| `overlay.scrim` | `scrim` | `#1C1814` @ 30% | `#0B0A09` @ 65% | Modal backdrop and mobile drawer scrim |

- Perceptual solver: `BistreOklch` (`bistre_oklch.dart`) and `BistreContrast` (`bistre_contrast.dart`) convert OKLCH/sRGB in pure Dart, compute APCA `Lc` and WCAG 2.2 ratios, and solve `readableInk` / `solveThemeTokens` across `bgCanvas`, `bgSurface`, `bgElevated`, and `hoverTint` without hue drift.
- Anti-halation and High Contrast: `Dark Bistre` (`night`) and `Pure Black` (`pure_black`) avoid `#FFFFFF` on `#000000`. High Contrast (`highContrast` / `reducedEffects`) solves `inkPrimary` and `onAccentWax` to `>= 7.0:1` AAA, `inkSecondary`/`inkMuted` to `>= 4.5:1` AA, and enforces `borderControl` (`>= 4.5:1`) > `borderHairline` (`>= 3.0:1`), omitting drop shadows.
- Recessed wells and Color Studio: `theme.recessedSurfaceOn(hostSurface)` shades toward `inkPrimary` in light themes and lifts/steps OKLCH lightness in dark themes so wells stay distinct on OLED black. Custom Color Studio (`AppearanceThemeCustomizer`, `BistreColorPicker`, `BistreColorContrastLedger`) pairs 8 non-red pigment accents (`Aged Bistre`, `Burnished Brass`, `Raw Umber`, `Warm Ochre`, `Verdigris Sage`, `Iron Gall Indigo`, `Slate Ink`, `Mulberry Ink`) with live WCAG 2.2 and APCA `Lc` readouts (flagging `< Lc 60` labels and `> Lc 90` dark halation).

## 2. Spatial Grid, Radii, and Breakpoints

- Spacing (`BistreSpacing`, `apps/bistre_app/lib/design/theme/bistre_layout_tokens.dart`): `4, 8, 12, 16, 24, 32` logical dp (`s4`, `s8`, `s12`, `s16`, `s24`, `s32`), aligning to the `4 dp` micro / `8 dp` structural grid with `EdgeInsetsDirectional` only (`bistre_forbid_non_directional_geometry`).
- Radii (`BistreRadius`): `tiny` (`4`), `chip` (`6`), `control` (`8`), `card` (`10`), `surface` (`12`), `modal` (`14`, also used by `bistreComposerSheet` for the bottom composer), `sheet` (`16`, onboarding and command sheets), and `full` (`999`, status pills). Compute nested radii with `BistreRadius.concentric` (`max(4, outerRadius - inset)`).
- Content rails: `readingWidthDefault` (`720 dp`, user range `600-1120 dp`), `settingsRailMaxWidth` (`720 dp`), `codeRailMaxWidth` (`800 dp`), and `compareRailMaxWidth` (`960 dp`).

| Breakpoint / Class | Width / Metric | Behavior |
|---|---|---|
| `BistreWindowClass.compact` | `< 600 dp` | Modal drawer max `304 dp`, `44-48 dp` `AdaptiveTapTarget` touch targets |
| `BistreWindowClass.medium` | `600-839 dp` | Overlay drawer `260 dp`, touch ergonomics band (`600-900 dp` `tabletMax`) |
| `BistreWindowClass.expanded` | `840-1199 dp` | Persistent unified sidebar `248 dp` default (`220-320 dp` resizable, `Ctrl+B`) |
| `BistreWindowClass.large` | `>= 1200 dp` | Persistent unified sidebar `260 dp` default, centered `720 dp` prose rail, `32x32 dp` desktop hit box |
| `BistreBreakpoints.phone` | `720 dp` | Single-column layout, bottom-sheet pickers, 2-step Settings List -> Detail (`< 720 dp`) vs docked desktop |
| `BistreBreakpoints.compactPane` | `520 dp` | Single-column form rows and auto-soft-wrap code fences |
| `BistreBreakpoints.splitDiffMin` | `620 dp` | Minimum effective width for Split (side-by-side) diff mode |
| `BistreBreakpoints.inspectorDock` | `960 dp` | Minimum width to dock Studio/Inspector (`40 dp` `dockHysteresis`) |
| `shortViewportHeight` / `compactHeight` | `480 dp` / `420 dp` | Landscape/keyboard-open non-docked chrome and compact spacing |

## 3. Typography and Vector Icons

- Bundled OFL fonts (offline, zero network fetches, budget `<= 2.0 MiB`; actual `0.478 MiB` across 5 `.ttf` files verified by `apps/bistre_app/assets/fonts/sha256sums.txt`): at most 2 primary families, `Inter` (variable `400-700`, UI/prose weights `400`/`500`/`600`) with `BistreArabicFallback` (`Noto Sans Arabic`), plus `JetBrainsMono` (`400`/`500`) for code and diffs, and lazy-loaded `NotoSansMath` for math.
- User controls: local OS or `.ttf`/`.otf` fonts, base size `12-28 px` (default `14 px`), line height `1.30-2.00`, reading width `600-1120 px` (default `720 px`), and accent customization.
- Tabular numerals and RTL isolation: apply `FontFeature.tabularFigures()` to all telemetry, counts, costs, timestamps, and sizes (enforced by rendered `RenderParagraph` UI guard). Pin numeric ratios, percentages, diff counters, currency, and timestamps to `TextDirection.ltr` under Arabic RTL; `resolveInkTextStyle` zeroes letter-spacing and disables Latin small-caps in Arabic to preserve cursive ligatures, and `InkTextRole.displayHero` uses `height: 1.28` for Vietnamese diacritics.
- Copy and clock format: use 1-3 word sentence-case labels, zero redundant subtitles, and `<Failure>: <Cause>. <Fix>` error messages. Centralize all clock rendering through `BistreLocalizationController` (`use24HourClock`, synced from `AppSettings.clock_format` `"24h"` default, `"12h"`, `"system"`); never call `MediaQuery.alwaysUse24HourFormatOf` directly in production UI.
- Vector icons: pre-compiled `.vec` assets (`vector_graphics`) under `apps/bistre_app/assets/icons/ui/` and `apps/bistre_app/assets/icons/labs/` painted directly via `EngravedIcon` without `toImageSync` raster stalls.

## 4. Surface Grammar, Show-Don't-Tell, and Unlimited-Item Scaling

### Original Surface Grammar and Left-Border vs Rubric-Rail Rule

Bistre uses a quiet reading and workspace sheet separated by tonal steps, whitespace, rounded rectangles, and `1 px` `FolioDivider` hairlines.

- Banned chrome (`bistre_forbid_ai_slop_chrome`): nested bordered cards, double-bordered icon medallions, decorative emoji in UI strings or l10n catalogs, gratuitous gradients, heavy/raw `BoxShadow` glows outside approved tokens (`bistre_decorations.dart`, `bistre_theme.dart`), and standalone colorized left-border blockquote or callout bars without a rounded-rectangle container (`> 1.5 dp` `Border(left: ...)` / `BorderDirectional(start: ...)` stripes without rounded corners).
- Permitted containers and rubric rails: clean rounded-rectangle containers (`FolioSurface.callout`, `BistreRadius.card`/`chip`, `1 px` `borderHairline` or `borderControl` in High Contrast), colorized blockquote accents enclosed inside a rounded-rectangle container, and `<= 2.5 px` directional start-edge selection, active-row, or risk-severity rubric rails (`PositionedDirectional` / `SlidingRubricSelectionRail` in `accentBrass`, `statusOk`, `statusWarn`, `statusErr`, or `borderControl` in High Contrast) inside list, navigation, and approval rows.
- Resting controls and tooltips: inline secondary actions stay borderless at rest with quiet `hoverTint` washes (`borderControl` in High Contrast), constant-width borders with `dualFocusRingShadows`, and zero invisible hover-only trailing gaps. `HoverHint` renders shadow-free `bgElevated` surfaces with `1 px` hairline borders, optional `BistreKeycapGroup` hints, and viewport-clamped LTR/RTL fade+slide. `BistreSwitch` uses a `44 x 24` recessed hairline track (`5.5 px` radius), `|`/`[]` polarity detents, and an `18 x 18` etched thumb on critically damped springs (`>= 44x44` hit box, `0 ms` reduced-motion snap).

### Show, Don't Tell

- Communicate state, hierarchy, and actions visually through layout, typography, semantic icons, and live state.
- Strip filler subtitles, helper captions, badges, empty-state copy, and tooltips that merely restate visible UI.
- Keep helpful UX affordances and context whenever they improve User Experience: non-obvious constraints or syntax, side effects, privacy/security guarantees, irreversible consequences, shortcuts, concrete next steps, helpful status summaries, and `Semantics`.

### Unlimited-Item UI Scaling and KISS Anti-Hardcode

- Design every growable selector, picker, and collection (threads, providers, models, assistants, tags, themes, palettes, tools, MCP servers, skills, memories, schedules, bookmarks) for unlimited items using vertical lists or compact vertical searchable dropdowns (`BistreDropdown(searchable: true)`, `ChoicePresentation::SearchableDropdown`, `VerticalFuzzyPicker`) backed by diacritic-tolerant `FuzzySearchIndex` matching, keyboard navigation, and `common.no_matches` empty state.
- Ban horizontal item rows or `Chip` picker bars for extensible collections (`bistre_forbid_horizontal_extensible_chips`). Reserve `BistreSegmentedControl` strictly for fixed 2-3 item closed enums (Light/Dark, Act/Plan, HTTP/Stdio, Bearer/OAuth, Work/Files, Diff modes).
- Allow only the 4 built-in providers (`OpenRouter`, `OpenAI`, `Anthropic`, `Google`) as presets; forbid extra hardcoded provider URLs in Flutter `lib/` (`bistre_forbid_hardcoded_presets_and_templates`) and extra presets or canned prompt templates in Rust (`no-extra-provider-presets`).

## 5. 10 Ink Primitives

All screens compose from 10 primitives under `apps/bistre_app/lib/design/primitives/` re-exported by `apps/bistre_app/lib/design/primitives/ink_primitives.dart`: `BistreScaffold`, `FolioSurface`, `InkText`, `EngravedButton`, `WaxSealBadge`, `QuillInput`, `FolioDivider`, `InkChip`, `FolioOverlay`, and `EngravedIcon`.

## 6. Surface Contracts

Global baseline across every surface below: `1 px` `FolioDivider` ledgers, `recessedSurfaceOn` wells, `borderControl` in High Contrast, LTR-isolated `tabularFigures` and `BistreLocalizationController.use24HourClock` timestamps, `<= 1.5 dp` sibling action-bar vertical center delta, `<= 0.5 dp` uniform dropdown widths/right edges with `16 dp` `VSyncDisclosureChevron`, zero invisible hover-only trailing gaps, `>= 48 dp` `AdaptiveTapTarget` on mobile, `0 ms` snap under reduced motion, and zero overflow down to `320 dp` width at `200%` text scale and Arabic RTL.

- Shell, titlebar, and sidebar: Unified `52 px` desktop (`46 px` tight phone) optical titlebar rhythm across Sidebar, Chat (`shell.titlebar_band`), and Settings (`settings.top_bar_band`). One unified `FolioSidebar` (`32 dp` desktop / `44 dp` mobile rows, `ThreadListTile`, `SidebarActiveBranchTree`, `SidebarBulkActionBar`, `FuzzySearchIndex` search, vertical scope dropdown `Active`/`Pinned`/`Archived`/`All`, chronological `Pinned` -> `Today` -> `Yesterday` -> `Previous 7 days` -> `Older` -> `Archived` groups, Shift/Cmd multi-select).
- Split panes and notifications: `ResizeDivider` (`1 px` layout seam inside `10 dp` grab zone, double-click spring reset, LTR/RTL keyboard stepping) governs Sidebar (`220-320 dp`), docked Studio (`260-520 dp`), docked Subagent drawer (`280-520 dp`), and Settings nav (`220-400 dp`). `FolioTopBanner` and `FolioToastBanner`/`FolioToastStack` (up to 3 stacked, swipe-to-dismiss, `1.5 px` undo countdown hairline, `liveRegion`) use rounded-rectangle hairline framing without shadows.
- Bottom composer and attachments: `FolioComposer` (`bistreComposerSheet`, `BistreRadius.modal` = `14 dp`, `folioFloatingShadows(focused: focused)`, zero width-jump focus border, unified default placeholder `Ask anything, @ to mention, / for actions`) keeps `+` (`ComposerAddControl` + single-column `ComposerToolsPanel`, `200-260 dp`), `ComposerModelPill`, `ContextGaugeRing`, voice controls, and Send/Stop/Queue CTA (`_ComposerActionMorph`) aligned on one row down to `320 dp` @ 100% / `390 dp` @ 200% (graceful 2-row fallback on extreme narrow + 200%). `ComposerAttachmentsTray` scales arbitrary batches with `FuzzySearchIndex` filtering at `>= 4` items and flush rest-visible inspect/remove controls.
- Model picker and context gauge: Single-column `ModelPickerPopover` embeds `ThinkingEffortPicker` (`BistreSlider`, `Adaptive`, custom budget) inline without nested popovers. `ContextGaugeRing` opens hairline `ContextBreakdownPanel` (`ContextBudgetMeter`, `ContextMcpPage`, `FuzzySearchIndex` tool/skill filtering).
- Reading stream and artifacts: Rust (`bistre-protocol::display_frame`) projects Markdown blocks, inline runs, streaming deltas, and diff slices directly to `MarkdownFolioView`. `CodeBlockSurface` (unified artifact plate, AA/AAA syntax contrast, LTR line-number gutter, fold/wrap/copy morph), `FencedTerminalBody` (recessed command band + monospace output), `MarkdownTableCard` (booktabs outer/header rules, right-aligned LTR numeric columns, CSV/Markdown copy, `ScrollEdgeFade`), `MathFolioView` (flush hairline archival plate + LTR inline spans), `MermaidCanvasView` + `DiagramLightboxOverlay` (bottom zoom bar `< 480 dp`), blockquotes/GFM callouts (`BistreRadius.card` + `1 px` hairline), `EditorialCitationBadge`, and `InlineSourcesDrawer` share one open hairline grammar.
- Turns and branching: User turns use full-width `BistreRadius.card` hairline containers; `RestAccessibleActions` stays in semantics/Tab order and reveals via GPU fade+micro-slide with zero vertical jump. Forked turns wire `HeaderBranchSwitcher`, `BranchJunctionBar` + `BranchNavigatorPopover` (searchable vertical branch ledger), `MessageNavRail`, and `BranchCompareCanvas` (`bistre-protocol::branch_compare`, widening to `960 dp` in Split mode with `Diff-Highlight` / `Side-by-Side` / `Stacked` `BistreSegmentedControl` and vertical searchable Branch A/B pickers).
- Thinking, tools, approvals, subagents, and Studio: `UnifiedThinkingToolDrawer`, `ToolTimelineRow`, `ToolApprovalControls`, `ApproveSplitButton`, `PlanApprovalCard`, `AskUserCard`, `SharedTodoLedgerBar`, `ChatInlineHelperStrip`, `SubagentLiveDrawer`, `SubagentConflictSheet`, `RunsDockPanel`, `StudioToolInspectorList`, and `studioSectionHeader` share `1 px` hairline framing, risk-tier start rails (`statusErr` destructive, `statusWarn` workspace write, `accentBrass` default), `VSyncDisclosureChevron` + `DisclosureReveal`, and `BistreCopyIconButton` controls.
- Media, attachments, voice, and audio: `SentAttachmentStrip` composes 1/2/3/4+ image plates with `+N more` overflow; `SentAttachmentCard` and `SentPictureThumb` keep rest-visible inspect/open actions; `AttachmentViewerModal` uses `CriticallyDampedSpringSimulation` zoom/pan/reset, keyboard navigation, and `LightboxTextStage`. `FloatingVoicePill` pairs a GPU 9-bar (7-bar compact) live PCM `VoiceAcousticWaveform`, `BistreLiveStatus` transcript, and `VoiceElapsedReadout`. `AudioPlaybackCard` pairs `16 ms` VSYNC `AudioWaveformScrubber` (keyboard seek, zero `saveLayer`), LTR `MM:SS / MM:SS`, vertical speed `BistreDropdown`, and collapsible `BistreSelectableRegion` transcript.
- Onboarding and empty canvas: First-run `ProviderQuickSetupCard` (`apps/bistre_app/lib/features/onboarding/onboarding_setup_view.dart`) renders one centered single-column rounded-rectangle card (`maxWidth: 540`) with searchable provider `BistreDropdown`, `FolioSwitchTransition` credential fields, `FolioProgressBar` verification rule, and Escape-dismissible `FolioBannerMotion` errors. Empty chats show `_FolioWelcomeCanvas` (`feed_welcome_desk.dart`); boot failures show shadow-free `BootFailedPage`.
- Search, palettes, and modals: `@` mentions, `/` commands, and `CommandPalette` share Rust's `bistre-protocol::action_stream`. `GlobalSearchModal` (`maxWidth: 640`, single-column `PaletteModalFrame` with `FuzzySearchIndex` and vertical thread/role/day filters), `InlineFindBar`, and single-column `ShortcutsOverlay` (`Ctrl+/`, `maxWidth: 580`, fuzzy search + section dropdown + `BistreKeycapGroup`) share the elevated command-sheet grammar (`paletteElevatedShadows` `blurRadius <= 16.0`, zero shadows in High Contrast). Phone (`< 720 dp`) and tablet (`600-900 dp`) dialogs adapt into `BistreBottomSheet` with drag-dismiss.
- Settings navigation and structure: Every setting is clickable in UI; never bundle unrelated items with `&` or `and`. Desktop `SettingsWorkspace` pairs one `SearchableSettingsNav` rail (3 groups: `Essentials`, `Models`, `System`, `FuzzySearchIndex` live search, `SlidingRubricSelectionRail`) with one single-column detail pane using `SettingsSubpageHeader` drill-down subpages (for example `Providers > Provider name > Provider settings`) and single-expand `SettingsExpandableSection` disclosures; phone (`< 720 dp`) uses 2-step List -> Detail (`MobileSettingsCard`). Dual sidebars and 2/3-pane master-detail splits are forbidden (`bistre_forbid_settings_multi_column`).
- Settings views and directories: `AppearanceSettingsView` (`AppearancePreviewCard`, unified schema-projected `Color mode` searchable dropdown with swatches), `ProviderModelsList`, `LocalSttSettingsSection` (hidden on Android), `BudgetSafetySettingsView` (`BudgetTodaySpendCard` 75%/90% ticks), `AssistantDirectoryPane` / `AssistantEditorDialog` / `SystemPromptWorkbench`, `SharedMemoryList`, `SharedScheduleList`, `PinnedRepliesModal`, `McpDirectoryWorkspace` / `McpServerRow` / `McpRegistryBrowser` / `McpEnvEditor`, `AgentToolsSettingsView`, `DiagnosticLogCard` / `ProviderDiagnosticsLedger`, and `AboutSpecimenCard` / `UpdatesStorageSettingsView` / `StorageFootprintLedger` all use single-column continuous scrolling and vertical fuzzy pickers.

## 7. Motion, Smooth Scrolling, Accessibility, and Localization

| Token (`BistreMotion`) | Duration | Usage |
|---|---:|---|
| `press` / `instant` | `0 ms` | Immediate press/active feedback and reduced-motion snap |
| `hover` / `micro` | `80 ms` | Hover washes, micro-state ink shifts |
| `close` / `leaving` | `100 ms` | Popover, menu, dialog, and panel exits (`ShellOverlayHost` / `ShellSurfaceTransition`) |
| `open` / `arriving` | `140 ms` | Popover, menu, dialog, and overlay entrances |
| `accordion` / `travelling` | `160 ms` | Inline disclosures (`DisclosureReveal`, `VSyncDisclosureChevron`), tab switches (`FolioSwitchTransition`) |
| `sidebar` / `panelSlide` | `200 ms` | Sidebar dock/drawer slide (`InteractiveSidebarHost`, `SidebarDock`) |
| `loadingRevealDelay` | `1000 ms` | Skeleton (`FolioLoadingShimmer`) and indeterminate progress (`FolioProgressBar`) suppression floor |

- Critically damped zero-bounce motion: All transitions run vsync-only (`TickerProvider` / `AnimationController` / `CriticallyDampedMotionDriver`) with zero bounce, zero overshoot, zero fixed-Hz polling, zero `saveLayer` in custom painters, and `0 ms` snap under `reducedEffects`, `MediaQuery.disableAnimations`, or `reduceMotionOverride`. Instant pop-in/out (`Duration.zero`, `Duration(milliseconds: 0)`, or un-animated dialogs/routes/overlays) is forbidden (`bistre_forbid_instant_transitions`).
- Smooth scrolling and SSE streaming: All desktop and mobile scroll views use `BistreScrollBehavior` (desktop wheel/trackpad smoothing and smooth zero-bounce scroll physics; `bistre_forbid_non_smooth_scroll` forbids `BouncingScrollPhysics` and ad-hoc overrides). `buildStreamingPassageCard` coalesces streamed Rust tokens at VSYNC cadence via `scheduleFrameCallback` without word-burst chunking or token fade-ins, matching settled `PassageItem` geometry with `RepaintBoundary` isolation on composer, sidebar, and active tile.
- Accessibility (WCAG 2.2 AA): Keyboard-focusable controls (`32x32 dp` desktop hit box, `>= 44-48 dp` mobile `AdaptiveTapTarget`), keyboard-only `BistreFocusRing` (`BistreFocusModality`, suppressed on pointer clicks), `BistreOverlayFocusTrap` (`ExcludeSemantics`/`ExcludeFocus` on background), `BistreLiveStatus` announcements, `EdgeInsetsDirectional` geometry (`bistre_forbid_non_directional_geometry`), compile-time `required bool technical` LTR enforcement on `SettingsInputActionBar`, `SettingsLabeledInput`, and `SettingsInputRow`, and `TextEditingController` left untouched in `build()` and during IME composition.
- Localization: ICU-style catalogs under `l10n/catalog/*.bistre-l10n.json` (`en`, `vi`, `ar`) compile to `apps/bistre_app/lib/l10n/l10n_keys.g.dart` and gzipped `BL10` `apps/bistre_app/lib/l10n/l10n_catalogs.g.dart` via `just i18n-gen` and validate via `just i18n-check` (`i18n-unused-key`, `i18n-callsite-placeholders`).

## 8. Automated UI Guards

- Rendered and behavioral guards (`apps/bistre_app/test/ui_guards/`): action-bar vertical center delta `<= 1.5 dp`, uniform dropdown widths and right edges `<= 0.5 dp` with trailing chevrons, zero invisible hover-only trailing gaps, `prose_column <= 720 dp` at `1440x900`, `>= 44x44 dp` touch targets at `390x844`, live rendered `RenderParagraph` `FontFeature.tabularFigures()` telemetry verification, live `MarkdownFolioView` blockquote border verification, live `ShellHarness` `BistreScrollBehavior` verification, critically damped zero-overshoot motion and `0 ms` reduced-motion verification, and OKLCH/APCA static token and critical-red enforcement.
- Token and FFI sync tests: `apps/bistre_app/test/design/design_tokens_docs_test.dart` locks `docs/tokens/sepia_palettes.json` 1:1 against `BistreThemePreset.presets`; `apps/bistre_app/test/ffi_roundtrip_test.dart` verifies big-4 + custom provider preset alignment over live FFI.
- Static AST lints: All 18 active rules in `tools/bistre_lints` (`docs/CI_RELEASE.md`) enforce pure-widgets boundaries, directional geometry, chrome/left-border bans, critical-only red, single-column Settings, smooth transitions, smooth scrolling, and zero hardcoded provider URLs in `apps/bistre_app/lib/**`.

## MP4 Walkthrough Verification

Every UI/UX, layout, or motion PR must attach inline Before/After PNG tables (which render inline on GitHub), updated Linux gallery goldens (`just test-goldens`), and an audited full-range 60 fps CFR H.264 High@L4.2 MP4 walkthrough (never animated WebP or GIF89a):

- Capture (`16 ms` VSYNC steps via `apps/bistre_app/test/demo_capture_desktop_test.dart` and `apps/bistre_app/test/demo_capture_mobile_test.dart`, or a feature capture harness using `apps/bistre_app/test/support/demo_pointer_overlay.dart`): Desktop `1920x1080` at 60 fps CFR with `DemoPointerOverlay` (solid white `#FFFFFF` vector pointer with `~1.5 px` `#0D0D0D` outline, soft shadow, eased motion, press scale, 1 px click ring) and Mobile Full HD portrait `1080x2340` (`devicePixelRatio: 3.0` on `360x780`) or `1080x1920` (`3.0` on `360x640`) at 60 fps CFR (never 1x logical pixels like `390x844`) with `DemoTouchOverlay` (3x Retina translucent `#FFFFFF` disc, `~1.5 px` `#0D0D0D` ring, soft shadow, press state, expanding release ripple, smooth scroll tracking).
- Encode via `just demo-mp4` (direct raw-RGBA `ffmpeg` pipe) and audit via `tools/assemble_demo_mp4.py` (`--preset desktop-1080p --audit-only` / `--preset mobile-1080x2340 --audit-only`, `--audit-only <file.mp4>`, `--keyframes-dir <dir>`) at full visually lossless `-preset veryfast -crf 1` with no 10 MiB cap or CRF stepping:
  ```bash
  ffmpeg -f rawvideo -pix_fmt rgba -s WxH -r 60 -i pipe:0 \
    -c:v libx264 -profile:v high -level:v 4.2 -pix_fmt yuv420p \
    -vf "scale=in_range=full:out_color_matrix=bt709:out_range=full,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=full" \
    -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range pc \
    -fps_mode cfr -r 60 -preset veryfast -crf 1 -maxrate 25M -bufsize 50M \
    -movflags +faststart walkthrough.mp4
  ```
  Never use `-color_range tv`, `-crf 0`, `-profile:v high444`, or `yuv444p` (they break browser and hardware decoding).
- Publish and link: Upload temporary PR PNG and `.mp4` assets under `temp/<slug>/` on the single-commit orphan `pr-previews` branch (never cloning `main` history or leaving local `/tmp/` paths) and link them without `<video>` HTML tags using raw GitHub Markdown links `[Watch Desktop 1080p 60fps MP4](https://...)` and `[Watch Mobile 1080p 60fps MP4](https://...)` alongside inline Before/After PNG tables.
- Audit: Verify every walkthrough via `ffprobe` (`h264`, `High`, `level <= 42`, `yuv420p`/`yuvj420p`, `color_range=pc`, `bt709`, strict CFR `60/1`, `faststart` with `moov` before `mdat`) plus visual inspection of extracted start, mid-transition, and settled keyframes for motion smoothness, spring settlement, continuity, zero layout jank/overflows/clipping, and zero blank or flash frames.
- Automatic showcase freshness on `main`: After `CI` passes on `main`, `.github/workflows/publish-demo-assets.yml` checks UI and demo paths since `source-sha:` on `origin/assets` (and supports manual `workflow_dispatch`), re-captures desktop and mobile walkthroughs, audits hero PNGs (`demos/bistre-demo-desktop.png`, `demos/bistre-demo-mobile.png`) and 60 fps MP4s (`demos/bistre-demo-60fps.mp4`, `demos/bistre-demo-mobile-60fps.mp4`) via `tools/assemble_demo_mp4.py --preset`, and atomically publishes them to the orphan `assets` branch.
