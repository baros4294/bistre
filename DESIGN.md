# DESIGN.md

Framework-agnostic UI/UX specification for mobile and desktop interfaces.
Load on demand via `skills/ui-design/SKILL.md` alongside `.agents/skills/fullstack-architect/SKILL.md`.
Product visual tokens, typography, 10 Ink Primitives, motion rules, and screen anatomy live in `docs/design/design.md` (indexed in `docs/DESIGN_TOKENS.md`).

## 1. Visual Hierarchy, Spec Parity, and Information Density

- Establish 3 explicit typographic tiers maximum per view (page/section heading, body/control label, metadata/caption) using clear size and weight steps rather than decorative dividers.
- Match density to the task: operational tools, timelines, and settings favor scannable rows, aligned numeric columns (tabular numerals), and concise labels over oversized marketing cards.
- Preserve established app surfaces: match Bistre's Sepia Book layout tokens, spacing density, and pure-widgets idioms instead of reskinning untouched views into generic card grids.
- Enforce spec parity: match `docs/design/design.md` and `docs/specs/08-sepia-book-ui.md` component hierarchy and states rather than substituting generic templates.
- Prohibit repetitive card grids where a list, split pane, or grouped definition layout communicates structure with higher scan speed and less chrome.
- Eliminate decorative filler: no stock rainbow/purple-blue gradients, unrequested glassmorphism, floating drop shadows on flat controls, pulsing badges, or hero banners on workspace screens.
- Keep copy literal and concise: buttons state the action verb and object ("Save filter", not "Submit"); labels avoid placeholder prose and internal jargon.

## 2. Color, Surfaces, and Contrast (WCAG 2.2 AA Floor)

- Build from Bistre's restrained surface ladder (`bgCanvas`, `bgSurface`, `bgElevated`, `borderHairline`, `inkPrimary`, `inkSecondary`, `inkMuted`, `accentWax`, `accentBrass`, and semantic status colors never conveyed by color alone).
- Enforce WCAG 2.2 luminance contrast: >= 4.5:1 for normal text, >= 3:1 for large text, and >= 3:1 for UI component boundaries, icons conveying state, and focus indicators.
- Support light and dark presets exclusively through `BistreThemeData` semantic tokens (never hardcoded hex inversions or raw `Color` literals outside `bistre_theme.dart`).

## 3. Responsive Layout and Viewport Ergonomics

- Design mobile-first (360-430 dp width) and scale progressively to tablet and desktop (>= 720 dp / >= 1024 dp) without horizontal overflow at 320 dp or 200% text zoom.
- Mobile layouts: single-column primary flow, primary actions reachable in the lower thumb zone or calm top bar, no floating overlays obscuring reading prose, and readable line lengths without cramped side-by-side forms.
- Desktop layouts: use horizontal space purposefully (docked sidebar, split inspector/Studio, centered reading measure) rather than stretching a narrow mobile column across 1440 px.
- Keep spacing on Bistre's 8 pt modular scale (4, 8, 12, 16, 24, 32, 48 dp) using strictly directional geometry (`EdgeInsetsDirectional`, `AlignmentDirectional`, `PositionedDirectional`).

## 4. Touch, Pointer, and Keyboard Ergonomics

- Touch targets: minimum 40x40 px desktop / 48x48 dp Android hit areas (`TapTargetExpander`) with clean spacing so adjacent targets never collide.
- Pointer affordances: differentiate hover, active, selected, and disabled states inside shared primitives; never hide essential actions exclusively behind hover on touch views.
- Keyboard and focus: preserve logical Tab order, provide a keyboard-only 2 px `accentBrass` focus ring (>= 3:1 contrast) never obscured by headers/footers, trap focus inside modals, and honor Reduce motion.

## 5. Required Interaction States, Semantics, and Rendered Verification

- Every async view or form defines 5 states: default, loading (inline shimmer/progress without layout shift), empty (concise next-step guidance), error (recoverable message + single fix action), and success/confirmation.
- Use Bistre's focusable semantic primitives (`PressableArea`, `EngravedButton`, `BistreIconButton`, `FocusableActionDetector`), never bare `GestureDetector` taps; every icon-only control carries an accessible label and hover/long-press hint.
- Reuse existing design-system primitives before adding widgets; edit one semantic block at a time.
- Verify rendered output via `just ui-gallery` and direct inspection of generated PNGs across phone, desktop, light, dark, 200% text, and RTL; report any unrendered check as `NOT RUN`.
