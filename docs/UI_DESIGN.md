# UI Design System (Sepia Book)

`apps/bistre_app` is thin Flutter glass (`Semantics`, IME, GPU canvas) built strictly on `package:flutter/widgets.dart` with `uses-material-design: false`, while Rust owns state, projection, and storage. Zero Material or Cupertino widgets, themes, or icons are imported, preventing framework theme leakage, binary bloat, and platform-divergent chrome. Every surface uses offline-bundled fonts, pre-compiled `.vec` icons, and warm Sepia Book color tokens.

## Masterpiece Craft Mandate

Go all out for extraordinary, masterpiece-level craft across UI/UX, motion, architecture, and performance. Explicitly reject timid, safe, or lazy incremental tweaks: when a screen, interaction, or motion curve feels cramped, noisy, or compromised, replace the weak layer from scratch rather than patching around it (see `SOUL.md`). Every UI change must uphold show-don't-tell communication, unlimited-item scaling, vsync-native motion, and WCAG 2.2 AA accessibility.

## Palette Tokens

Canonical presets live in `docs/tokens/sepia_palettes.json` and mirror `BistreThemePreset.presets` (`Warm Sepia`, `Deep Sepia`, `Warm Dark`, `Pure Black`). Surface separation uses 1px translucent hairline borders and stepped warm tonal layers (`bgCanvas` -> `bgSurface` -> `bgElevated`).

- `bgCanvas`: Warm Sepia `#F6EFE2`, Warm Dark `#19120D` - Primary reading sheet / app backdrop
- `bgSurface`: Warm Sepia `#EFE3CF`, Warm Dark `#231912` - Sidebar, message container, code frame
- `bgElevated`: Warm Sepia `#FFFDF8`, Warm Dark `#2E2118` - Composer sheet (`QuillInput`), popovers, overlays
- `inkPrimary`: Warm Sepia `#24160E`, Warm Dark `#F2E6D3` - Primary reading prose and headings
- `inkSecondary`: Warm Sepia `#594030`, Warm Dark `#C9B69E` - Secondary labels, speaker names, subtle prose
- `inkMuted`: Warm Sepia `#674D3C`, Warm Dark `#B5A087` - Timestamps, token counts, hints
- `accentWax`: Warm Sepia `#7C4300`, Warm Dark `#E5A44D` - Default primary CTA and emphasis
- `onAccentWax`: Warm Sepia `#FFFDF8`, Warm Dark `#19120D` - High-contrast ink atop `accentWax` fills
- `accentBrass`: Warm Sepia `#7E4B10`, Warm Dark `#F0BE73` - Focus rings, active tabs, interactive highlights
- `statusOk`: Warm Sepia `#235739`, Warm Dark `#74B88E` - Verified status (paired with icon + text)
- `statusWarn`: Warm Sepia `#7A4809`, Warm Dark `#E6A856` - Budget warning, degraded fallback
- `statusErr`: Warm Sepia `#942316`, Warm Dark `#F07D6D` - Hard block, signature failure, storage error
- `borderHairline`: Warm Sepia `#6B4B32` @ 18%, Warm Dark `#E8D7BC` @ 16% - 1px translucent ink dividers and outlines
- `borderControl`: Warm Sepia `#836F5B`, Warm Dark `#887663` - Interactive control outlines (>= 3.0:1)
- `selectionFill`: Warm Sepia `#DA8F3D` @ 26%, Warm Dark `#E8A955` @ 28% - Text selection highlight
- `hoverTint`: Warm Sepia `#6B4B32` @ 8%, Warm Dark `#E8D7BC` @ 8% - Subtle hover highlight on rows and buttons
- `scrim`: Warm Sepia `#24160E` @ 32%, Warm Dark `#0D0906` @ 56% - Modal backdrop and mobile drawer scrim

`readableInk` enforces `>= 4.5:1` WCAG AA contrast for muted, accent, and status inks across all four reading surfaces (`bgCanvas`, `bgSurface`, `bgElevated`, and `hoverTint`).

## Typography and Vector Icons

- Bundled OFL fonts (offline, zero network fetches, total <= 2.0 MiB): `Inter` (variable 400-700) for prose/UI, `BistreArabicFallback` (`Noto Sans Arabic`) for RTL prose, `JetBrainsMono` (400/500) for code/diffs, and lazy-loaded `NotoSansMath` for math blocks.
- User controls: Local OS or `.ttf`/`.otf` font loading, base font size (`12-28 px`, default `14 px`), line height (`1.30-2.00`), reading column width (`600-1120 px`), and accent customization.
- Icons: Pre-compiled `.vec` assets (`vector_graphics`) under `assets/icons/ui/` and `assets/icons/labs/`.

## Spacing, Radii, Breakpoints, and Shell

- Spacing (`BistreSpacing`): 4, 8, 12, 16, 24, 32, 48 logical px (`EdgeInsetsDirectional` only for RTL).
- Radii (`BistreRadius`): 4 (tiny), 6 (chips), 8 (controls/inputs), 10 (cards), 12 (surfaces), 14 (modals), 16 (sheets/composer), 999 (status pills).
- Breakpoints (`BistreBreakpoints`): `phone` (`720 dp`, single-column layout vs desktop >= 720 dp docked sidebar), `compactPane` (`520 dp` for single-column form rows and auto-soft-wrap code blocks), `splitDiffMin` (`620 dp` minimum effective width for Split/Unified diff mode), and `inspectorDock` (`960 dp` for docked Studio/Inspector).
- Code, artifacts, and diffs: rich reading-stream artifacts (fenced code blocks, Markdown tables, Mermaid diagrams, and display LaTeX math) share one unified shadow-free Editorial Folio Sheet frame (`BistreRadius.surface`, `borderHairline` / `borderControl` high-contrast outline, and a blended tonal header strip with tabular metadata and quiet hover-revealed `deferChrome` actions). Fenced code cards pair semantic language glyphs with VSYNC-rotating fold chevrons and GPU-composited checkmark copy morphs; tables use book-grade horizontal hairlines, whisper-light alternating row washes, and tabular figures; blockquotes use directional end-rounded tonal washes anchored by a 3px accent rail; wide layouts (≥ 620 px effective width, `BistreBreakpoints.splitDiffMin`) offer a `Split` / `Unified` diff toggle; code fences soft-wrap by default on phone widths. Rust (`bistre-protocol::display_frame`) projects Markdown blocks, flat inline runs, streaming deltas, and unified/split diff rows over FFI so Flutter renders directly to the 10 Ink primitives without client-side Markdown or diff parsing.
- Thinking, tool, and source disclosures: `UnifiedThinkingToolDrawer` and `ToolTimelineRow` pair VSYNC `AnimatedRotation` chevrons and `DisclosureReveal` choreography with semantic status glyphs (`StreamingPulseDot` while a tool runs, `BistreUiIcon.check` in `statusOk` when settled, `BistreUiIcon.info` in `statusErr` on failure, and `BistreUiIcon.think` for thought-only turns) plus a 1.5px start-edge editorial rail. `InlineSourcesDrawer` renders as a calm tonal pill (`EngravedButton(tonal: true, pill: true)`) that opens a rail-framed citation list.
- Settings: every user setting is clickable in the Settings UI (no manual config edits) so options stay discoverable on desktop and mobile, with 2-step List → Detail on phone (< 720 dp), vertical drill-down rows without nested bordered cards, flat editorial hairline panels (`bgSurface`/`bgElevated`, 1 dp `borderHairline` or `borderControl` in High Contrast, zero `cardShadow`), quiet 6 dp status dot + semantic ink indicators (and flat hairline keycaps for keyboard shortcuts), and at most one primary CTA per section. Never bundle unrelated UI items, menus, or settings with `&` or `and` so every control keeps one unambiguous purpose for users and screen readers.
- Chat layout: Living Folio single-pane reading stream in a centered reading column with configurable reading width and chat density, a quiet borderless shell header, and a centered pill-shaped floating `FolioTopBanner` (`BistreRadius.full`) for transient notices. The floating composer (`FolioComposer`) renders as one unified sculpted floating dock (`BistreRadius.sheet`, focus-reactive elevation via `folioFloatingShadows`, no internal horizontal divider or detached model pill row): quiet borderless resting controls sitting directly on the dock surface (leading `attach` and `folder` icons, inline `ComposerModelPill`, iconic `ComposerToolsControl` with terminal glyph and subtle brass active dot or Plan accent bar, iconic `ThinkingControl` with bulb glyph and VSYNC-animated 4-bar depth meter, and `ContextGaugeRing`) that reveal soft tonal fill/border feedback strictly on hover, press, keyboard focus, or open-popover interaction, leaving the circular Send/Stop/Queue CTA as the sole highlighted focal point. First-run setup (`ProviderQuickSetupCard`) uses a crisp two-tier editorial hairline layout (a single hairline hero emblem on `bgElevated` and `InkTextRole.displayHero` headline with an inline privacy caption directly on `bgCanvas`, above a single shadow-free `bgElevated` hairline setup surface) and the centered welcome canvas (`_FolioWelcomeCanvas`) uses sculpted starter prompt cards with staggered `FolioFadeSlide` entrances. Chat workflow asides (`PlanApprovalCard`, `AskUserCard`, `buildComposerSteeringBanner`, `_SideAnswerCard`, `SharedTodoLedgerBar`), the Studio Workbench, and subagent views (`ChatInlineHelperStrip`, `SubagentLiveDrawer`, `SubagentConflictSheet`) share this unified editorial hairline surface language: 1px `borderHairline` (`borderControl` in High Contrast) containers on `bgElevated` or `bgSurface`, zero drop shadows, and inline engraved status typography paired with geometric `BistreStatusMark` indicators instead of bordered status pills. User bubbles use asymmetric directional radii (`20/20/20/6`) with subtle tonal elevation, while assistant headers frame the provider `LabIcon` in a tonal squircle medallion. Forked turns support inline DAG time-travel directly inside the Living Folio: sibling branch switching (`< 1 / 2 >`) and a full-bleed branch comparison diff canvas (`BranchCompareCanvas`, projected by `bistre-protocol::branch_compare`) with vertical fuzzy-searchable Branch A/B pickers (`BistreDropdown(searchable: true)`), a GPU-composited swap control, ordered `+`/`-` line-diff markers synced 1-to-1 with the `+N / -M` summary badge, and a fixed 3-mode `BistreSegmentedControl` (`Diff-Highlight` default, `Side-by-Side` with synchronized scrolling at `>= 620 dp` / `< 1.6` text scale, and `Stacked` fallback on narrow viewports or 200% text scale). `@` mentions, `/` slash commands, and the Command Palette share one Rust-indexed action stream (`bistre-protocol::action_stream`) with unified trigger-prefix routing, fuzzy ranking, and keyboard listbox navigation. Every UI/UX PR must include actual screenshots and updated Linux gallery goldens (`just test-goldens`) because visual layout, contrast, RTL, and 200% text regressions cannot be verified by unit tests alone.

## Show, Don't Tell

Communicate state, hierarchy, and actions visually rather than with explanatory prose:

- Prefer layout, whitespace, typography weight/contrast, semantic icons, and live visual state over subtitles, captions, or callouts.
- Strip subtitles, helper labels, captions, badges, callouts, empty-state filler, and tooltips that merely restate what is already visible on screen (for example, explaining a toggle whose label and state are already clear, describing an empty list whose creation controls sit directly above it, narrating form fields right below a heading, or repeating a heading's noun in its subtitle).
- Keep text only when it is intentional and genuinely helpful: non-obvious constraints or syntax, side effects, security or privacy guarantees, irreversible or destructive consequences, keyboard shortcuts, concrete next steps, and accessibility semantics (`Semantics` labels and hints).

## Unlimited-Item UI Scaling and Fuzzy Search

Every UI selector in Bistre must be built for unlimited items:

- Reject horizontal item rows, wrap-chip bars, or segmented pills for any extensible or unbounded collection (providers, languages, presets, models, assistants, tags, themes, palettes, accent presets, syntax themes, media options, or schedule frequencies). Horizontal collections clutter, wrap awkwardly, or clip as more entries are added.
- Use clean vertical lists or compact vertical searchable dropdowns (`BistreDropdown(searchable: true)`, `ChoicePresentation::SearchableDropdown`, or `VerticalFuzzyPicker`) backed by `FuzzySearchIndex` for diacritic-tolerant ordered subsequence and multi-token fuzzy matching, keyboard navigation (Up/Down/Enter/Escape), and a clear empty state (`common.no_matches`). Never rely on naive contiguous substring matching alone in extensible pickers.
- Reserve horizontal rows and segmented controls (`BistreSegmentedControl`, binary `InkChip` pairs) strictly for fixed, tiny, closed enumerations (typically 2-3 immutable states such as Light/Dark, Act/Plan, HTTP/Stdio, Bearer/OAuth, or Work/Files) that will never grow.

## 10 Ink Primitives

All screens compose from 10 primitives implemented in cohesive modules under `apps/bistre_app/lib/design/primitives/` (`folio_surfaces.dart`, `ink_text.dart`, `engraved_button.dart`, `wax_seal_badge.dart`, `quill_input.dart`, `ink_chip.dart`, `folio_overlay.dart`, `engraved_icon.dart`) and re-exported through the `apps/bistre_app/lib/design/primitives/ink_primitives.dart` barrel: `BistreScaffold`, `FolioSurface`, `InkText`, `EngravedButton`, `WaxSealBadge`, `QuillInput`, `FolioDivider`, `InkChip`, `FolioOverlay`, and `EngravedIcon`.

## Motion, Accessibility, and Localization

- Motion: Vsync-only (`TickerProvider` / `AnimationController`), zero fixed-Hz polling, instant under Reduce Motion. Actions fire immediately (`0 ms`); `BistreMotion.micro` is 120 ms, `arriving` 150 ms, `leaving` 110 ms, `travelling` 180 ms. Mobile navigation drawer (`InteractiveSidebarHost`) and desktop sidebar/inspector collapse (`SidebarDock`) use GPU-composited `SlideTransition` + `FadeTransition` scrim choreography with crisp 1 px hairline edges and warm editorial depth (zero `saveLayer`), snapping instantly under `reducedEffects` / `MediaQuery.disableAnimations`. Thread switches (`FolioMessageFeed`), sidebar tab switches (`Assistant | Chat | Pinned`), shell Chat <-> Settings transitions, mobile Settings root <-> detail navigation, and Studio Workbench tab switches use `FolioSwitchTransition` (settled at `1.0` on cold start; crisp GPU-composited fade + micro-offset only on key changes). Loading states (`FolioAsyncPanel`, boot loading) pair `FolioProgressBar` with calm GPU-composited `FolioLoadingShimmer` bars that freeze cleanly under reduced motion.
- Accessibility (WCAG 2.2 AA): Keyboard-focusable controls (`>= 40 px` desktop / `48 dp` touch), keyboard-only focus rings, modal focus traps (`BistreOverlayFocusTrap`) with `ExcludeSemantics`/`ExcludeFocus` on background, `BistreLiveStatus` live regions, full RTL mirroring, and zero overflow at 200% text scale down to 320 dp.
- Localization: ICU-style catalogs under `l10n/catalog/*.bistre-l10n.json` (`en`, `vi`, `ar`) compiled to `apps/bistre_app/lib/l10n/l10n_keys.g.dart` and compile-time `const` `apps/bistre_app/lib/l10n/l10n_catalogs.g.dart` via `just i18n-gen` and validated by `just i18n-check` (including `i18n-unused-key` dead-key enforcement against production Dart, Rust, and Android sources, and `i18n-callsite-placeholders` placeholder-parity checks against production Dart call sites).
