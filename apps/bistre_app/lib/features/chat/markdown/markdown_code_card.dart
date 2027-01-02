import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

export 'code_wrap_scope.dart' show kCodeChunkLines;

/// Uniform header action button dimension (`32 dp` mobile, `26 dp` desktop).
double artifactActionDimension(bool phone) => phone ? 32.0 : 26.0;

/// Derives a calm header strip surface directly from [sheetSurface] in OKLCH so
/// cool syntax themes (`github_light`, `slate_dark`) harmonize with their header.
Color resolveArtifactHeaderSurface(BistreThemeData theme, Color sheetSurface) {
  if (theme.reducedEffects) return theme.bgSurface;
  final ok = BistreHsv.oklchFromColor(sheetSurface);
  final nextL = theme.isDark
      ? (ok.l < 0.22
            ? (ok.l + 0.042).clamp(0.0, 1.0)
            : (ok.l - 0.032).clamp(0.08, 1.0))
      : (ok.l - 0.038).clamp(0.0, 1.0);
  return BistreHsv.oklchToColor(ok.withLightness(nextL));
}

/// Resolves APCA/WCAG-checked ink for artifact header actions at rest or hover.
Color resolveArtifactActionInk(
  BistreThemeData theme,
  Color surface, {
  required bool prominent,
}) => BistreAccentOption.readableInk(
  prominent
      ? (theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary)
      : theme.inkMuted,
  <Color>[surface],
  theme.inkPrimary,
);

/// Builds a standardized artifact header copy button with shared dimensions,
/// contrast-solved ink, and copied feedback handling.
Widget buildArtifactCopyButton({
  Key? key,
  required BistreThemeData theme,
  required Color ink,
  required bool phone,
  required String semanticsLabel,
  required String copiedSemanticsLabel,
  required ValueChanged<bool> onCopiedChanged,
  required VoidCallback onCopy,
  BistreUiIcon icon = BistreUiIcon.copy,
}) => BistreCopyIconButton(
  key: key,
  icon: icon,
  dimension: artifactActionDimension(phone),
  minTapSize: phone ? 44.0 : artifactActionDimension(false),
  color: ink,
  copiedColor: theme.statusOk,
  semanticsLabel: semanticsLabel,
  copiedSemanticsLabel: copiedSemanticsLabel,
  onCopiedChanged: onCopiedChanged,
  onCopy: onCopy,
);

/// Tracks pointer hover and descendant keyboard focus without participating in
/// focus traversal, shared across code, table, math, and diagram artifacts.
Widget buildHoverFocusRegion({
  required ValueChanged<bool> onHoverChanged,
  required ValueChanged<bool> onFocusChanged,
  FocusOnKeyEventCallback? onKeyEvent,
  bool includeFocusSemantics = false,
  required Widget child,
}) => MouseRegion(
  onEnter: (_) => onHoverChanged(true),
  onExit: (_) => onHoverChanged(false),
  child: Focus(
    canRequestFocus: onKeyEvent != null,
    skipTraversal: onKeyEvent == null,
    includeSemantics: includeFocusSemantics,
    onKeyEvent: onKeyEvent,
    onFocusChange: onFocusChanged,
    child: child,
  ),
);

/// LTR-isolated code/transcript body that wraps in place or scrolls horizontally
/// while stretching to at least the available card width.
Widget buildLtrHorizontalScroller({
  Key? key,
  required bool wrap,
  required Color fadeColor,
  EdgeInsetsGeometry? padding,
  required Widget child,
}) => Directionality(
  key: key,
  textDirection: TextDirection.ltr,
  child: wrap
      ? (padding != null ? Padding(padding: padding, child: child) : child)
      : LayoutBuilder(
          builder: (_, constraints) {
            final minW = constraints.maxWidth.isFinite
                ? constraints.maxWidth
                : 0.0;
            return FocusableHorizontalScroller(
              fadeColor: fadeColor,
              padding: padding,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: minW),
                child: child,
              ),
            );
          },
        ),
);

/// Mixin for stateful widgets that briefly show a copied confirmation after copying.
mixin CopiedFeedbackMixin<T extends StatefulWidget> on State<T> {
  String copiedTag = '';
  Timer? _copiedFeedbackTimer;

  bool get copiedFeedback => copiedTag.isNotEmpty;

  void flashCopied([String tag = '1']) {
    setState(() => copiedTag = tag);
    _copiedFeedbackTimer?.cancel();
    _copiedFeedbackTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => copiedTag = '');
    });
  }

  @override
  void dispose() {
    _copiedFeedbackTimer?.cancel();
    super.dispose();
  }
}

/// Machined architectural frame shared by code, Mermaid, and Math artifacts:
/// crisp flush header plate above a subtly recessed 3D carved specimen cavity.
Widget buildMarkdownCardFrame(
  BistreThemeData theme, {
  required Widget header,
  required Widget body,
  Color? surfaceColor,
  Color? borderColor,
}) {
  final bg = surfaceColor ?? theme.codeCardSurface;
  final stroke = borderColor ?? folioBorderColor(theme);
  final innerRadius = BistreRadius.concentric(BistreRadius.r10, 1.0);
  final content = Padding(
    padding: const EdgeInsetsDirectional.all(1.0),
    child: ClipRRect(
      borderRadius: innerRadius,
      child: ColoredBox(
        color: bg,
        child: bistreColumn([header, body], max: true),
      ),
    ),
  );
  return DecoratedBox(
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BistreRadius.card,
      border: Border.all(color: stroke),
    ),
    child: folioTopRimOverlay(theme, inset: 12, child: content),
  );
}

/// Recessed body cavity mounted cleanly beneath [buildArtifactHeaderStrip] so
/// the header plate stays crisp and unsmudged while code/diagrams sit carved in.
Widget buildArtifactCarvedBody(
  BistreThemeData theme, {
  required Color surfaceColor,
  required Widget child,
}) => FolioCarvedWell(
  radius: BorderRadius.zero,
  fill: surfaceColor,
  drawBorder: false,
  depth: 0.72,
  child: child,
);

/// Unified hairline specimen header strip shared across code, table, Mermaid, and Math plates.
Widget buildArtifactHeaderStrip(
  BistreThemeData theme, {
  required Color sheetSurface,
  required BistreUiIcon icon,
  required Widget label,
  required List<Widget> actions,
  bool fullRadius = false,
}) {
  final stripBg = theme.reducedEffects
      ? theme.bgSurface
      : resolveArtifactHeaderSurface(theme, sheetSurface);
  return SelectionContainer.disabled(
    child: Builder(
      builder: (context) => DecoratedBox(
        decoration: BoxDecoration(
          color: theme.reducedEffects ? stripBg : null,
          gradient: theme.reducedEffects
              ? null
              : LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[
                    Color.lerp(
                      stripBg,
                      theme.isDark
                          ? const Color(0xFF3E3328)
                          : const Color(0xFFFFFFFF),
                      theme.isDark ? 0.14 : 0.42,
                    )!,
                    stripBg,
                  ],
                ),
          borderRadius: fullRadius
              ? BistreRadius.concentric(BistreRadius.r10, 1.0)
              : BorderRadius.vertical(
                  top: BistreRadius.concentric(BistreRadius.r10, 1.0).topLeft,
                ),
        ),
        child: const EdgeInsetsDirectional.fromSTEB(12, 4, 6, 4).pad(
          bistreRow([
            BistreIcon.accent(icon, size: 13),
            const SizedBox(width: 7),
            label.exp,
            if (actions.isNotEmpty)
              bistreRow(
                actions,
                spacing: isTouchErgonomicsFor(context) ? 4 : 2,
              ),
          ], max: true),
        ),
      ),
    ),
  );
}

/// True when a fenced code block language tag represents a unified diff or patch.
bool isFencedDiffLanguage(String language) =>
    switch (language.trim().toLowerCase()) {
      'diff' || 'patch' => true,
      _ => false,
    };

/// True when a fenced code block language tag represents a shell or terminal session.
bool isFencedTerminalLanguage(String language) =>
    switch (language.trim().toLowerCase()) {
      'sh' ||
      'bash' ||
      'zsh' ||
      'shell' ||
      'fish' ||
      'console' ||
      'terminal' ||
      'powershell' ||
      'ps1' ||
      'pwsh' ||
      'cmd' ||
      'bat' => true,
      _ => false,
    };

BistreUiIcon codeLanguageIcon(String language) {
  if (isFencedTerminalLanguage(language)) return BistreUiIcon.terminal;
  if (isFencedDiffLanguage(language)) return BistreUiIcon.edit;
  return switch (language.trim().toLowerCase()) {
    'sql' || 'csv' || 'tsv' => BistreUiIcon.tableGrid,
    'md' ||
    'markdown' ||
    'txt' ||
    'text' ||
    'plain' ||
    'yaml' ||
    'yml' ||
    'toml' ||
    'json' ||
    'xml' => BistreUiIcon.document,
    _ => BistreUiIcon.code,
  };
}

/// Interactive zoom-percentage reset chip shared by [DiagramViewerStage].
Widget buildDiagramZoomResetChip({
  required BistreThemeData theme,
  required bool phone,
  required bool zoomed,
  required double scale,
  required String semanticsLabel,
  required VoidCallback onReset,
}) => AdaptiveTapTarget(
  compact: true,
  child: BistreInteractive(
    key: const Key('diagram_zoom_reset'),
    semanticsLabel: semanticsLabel,
    onTap: onReset,
    builder: (_, hovered, focused) => Center(
      widthFactor: 1.0,
      heightFactor: 1.0,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: (hovered || focused) ? theme.hoverTint : null,
          borderRadius: BistreRadius.tiny,
          border: theme.reducedEffects && (hovered || focused)
              ? Border.all(color: theme.borderControl)
              : null,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 6,
            vertical: 3,
          ),
          child: InkText.caption(
            '${(scale * 100).round()}%',
            color: zoomed ? theme.accentBrass : theme.inkSecondary,
            fontWeight: FontWeight.w500,
            tabularFigures: true,
            textDirection: TextDirection.ltr,
          ),
        ),
      ),
    ),
  ),
);

/// Floating top-end zoom bar used by [DiagramViewerStage] when header is hidden.
Widget buildDiagramFloatingBar({
  required BistreThemeData theme,
  required bool visible,
  required bool reduceMotionOverride,
  required List<Widget> actions,
  required Widget body,
}) => Stack(
  children: [
    body,
    PositionedDirectional(
      top: 8,
      end: 8,
      child: RestAccessibleActions(
        visible: visible,
        collapseWhenHidden: false,
        reduceMotionOverride: reduceMotionOverride,
        child: bistrePanel(
          theme.bgElevated,
          radius: BistreRadius.control,
          border: theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline,
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 4,
            vertical: 2,
          ),
          child: bistreRow(actions, spacing: 2),
        ),
      ),
    ),
  ],
);

/// Builds standard code-block header actions (SVG toggle, wrap, fold, save, copy).
List<Widget> buildCodeHeaderActions({
  required BistreThemeData theme,
  required BistreLocalizationController? l10n,
  required Color sheetSurface,
  required bool isPhone,
  required bool reduceMotion,
  required bool prominent,
  required bool isSvg,
  required bool previewSvg,
  required bool canWrap,
  required bool wrap,
  required bool folded,
  required VoidCallback onToggleSvg,
  required VoidCallback onToggleWrap,
  required VoidCallback onToggleFold,
  required VoidCallback? onSave,
  required VoidCallback onCopy,
  required ValueChanged<bool> onCopiedChanged,
}) {
  String label(L10nKey k, String fb) => l10n?.t(k) ?? fb;
  final dim = artifactActionDimension(isPhone);
  final minTap = isPhone ? 44.0 : dim;
  final headerSurface = resolveArtifactHeaderSurface(theme, sheetSurface);
  final ink = resolveArtifactActionInk(
    theme,
    headerSurface,
    prominent: prominent,
  );
  final wrapActiveInk = BistreAccentOption.readableInk(
    theme.accentBrass,
    <Color>[headerSurface],
    theme.inkPrimary,
    minRatio: theme.reducedEffects ? 7.0 : 4.5,
  );
  return <Widget>[
    if (isSvg)
      EngravedButton(
        label: previewSvg
            ? label(L10nKey.chatSvgSource, 'Source')
            : label(L10nKey.chatSvgPreview, 'Preview'),
        icon: previewSvg ? BistreUiIcon.code : BistreUiIcon.diagram,
        iconSize: 12,
        compact: true,
        borderless: true,
        selected: previewSvg,
        onPressed: onToggleSvg,
      ),
    if (canWrap)
      BistreIconButton(
        icon: BistreUiIcon.wrap,
        size: 13,
        dimension: dim,
        minTapSize: minTap,
        active: wrap,
        activeBackgroundColor: theme.reducedEffects
            ? null
            : theme.surfaceWash(
                theme.accentBrass,
                darkAlpha: 0.16,
                lightAlpha: 0.10,
                blendOver: headerSurface,
              ),
        activeBorderColor: theme.reducedEffects
            ? theme.borderControl
            : theme.accentBrass.withValues(alpha: theme.isDark ? 0.36 : 0.28),
        toggled: wrap,
        color: wrap ? wrapActiveInk : ink,
        semanticsLabel: wrap
            ? label(L10nKey.chatCodeNoWrap, 'Disable wrap')
            : label(L10nKey.chatCodeWrap, 'Wrap lines'),
        onPressed: onToggleWrap,
      ),
    BistreIconButton(
      iconBuilder: (c) => VSyncDisclosureChevron(
        open: !folded,
        vertical: true,
        size: 13,
        color: c,
        reduceMotionOverride: reduceMotion,
      ),
      dimension: dim,
      minTapSize: minTap,
      color: ink,
      expanded: !folded,
      semanticsLabel: folded
          ? label(L10nKey.chatCodeUnfold, 'Unfold')
          : label(L10nKey.chatCodeFold, 'Fold'),
      onPressed: onToggleFold,
    ),
    if (onSave != null)
      BistreIconButton(
        icon: BistreUiIcon.download,
        size: 13,
        dimension: dim,
        minTapSize: minTap,
        color: ink,
        semanticsLabel: label(L10nKey.chatCodeSave, 'Save'),
        onPressed: onSave,
      ),
    buildArtifactCopyButton(
      theme: theme,
      ink: ink,
      phone: isPhone,
      semanticsLabel: label(L10nKey.chatCodeCopy, 'Copy'),
      copiedSemanticsLabel: label(L10nKey.chatActionCopied, 'Copied'),
      onCopiedChanged: onCopiedChanged,
      onCopy: onCopy,
    ),
  ];
}
