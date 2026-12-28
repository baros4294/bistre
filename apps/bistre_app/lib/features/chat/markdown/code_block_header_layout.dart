import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_text_style.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'code_block_controller.dart';
import 'streaming_code_block_paint.dart';

typedef _ActionSpec = ({
  CodeActionKind kind,
  BistreUiIcon icon,
  String label,
  bool active,
  bool? expanded,
  bool? toggled,
  String? text,
});

/// Owns header label, SVG toggle, line-number gutter painters, action slots,
/// and child semantics nodes for [RenderCodeBlockSurface].
final class CodeSurfaceChromeState {
  final CodeLangLabelCache _langLabelCache = CodeLangLabelCache();
  final List<CodeActionSlot> actionSlots = <CodeActionSlot>[];
  SemanticsNode? _headerSemNode;
  SemanticsNode? _bodySemNode;

  TextPainter? labelPainter;
  TextPainter? gutterPainter;
  TextPainter? svgTogglePainter;

  int _gutterLineCount = -1;
  String headerLabel = '';
  double headerHeight = 38.0;
  double gutterWidth = 0.0;
  bool labelDirty = true;

  double layoutHeaderActions({
    required CodeSurfaceEnv env,
    required bool isOpen,
    required bool isSvg,
    required bool previewSvg,
    required bool wrap,
    required bool folded,
    required bool hasSaveAction,
    required bool copied,
    required double outerMaxW,
    required bool hasBoundedWidth,
  }) {
    actionSlots.clear();
    if (isOpen) return 0.0;
    final specs = _buildActionSpecs(
      env: env,
      isSvg: isSvg,
      previewSvg: previewSvg,
      wrap: wrap,
      folded: folded,
      hasSaveAction: hasSaveAction,
      copied: copied,
    );
    final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
    var totalW = 0.0;
    final widths = <double>[];
    for (final s in specs) {
      var w = actionDim;
      if (s.kind == CodeActionKind.svgToggle && s.text != null) {
        _layoutSvgTogglePainter(env, s.text!);
        w = 12.0 * env.iconScale + svgTogglePainter!.width + 16.0;
      }
      widths.add(w);
      totalW += w;
    }
    if (specs.length > 1) {
      totalW += StreamingCodeMetrics.actionGap * (specs.length - 1);
    }
    if (!hasBoundedWidth) return totalW;

    final isRtl = env.textDirection == TextDirection.rtl;
    final top = (headerHeight - actionDim) / 2.0;
    var cursor = isRtl
        ? StreamingCodeMetrics.padEnd
        : outerMaxW - StreamingCodeMetrics.padEnd - totalW;
    for (var i = 0; i < specs.length; i++) {
      final idx = isRtl ? specs.length - 1 - i : i;
      final s = specs[idx];
      final w = widths[idx];
      actionSlots.add(
        CodeActionSlot(
          kind: s.kind,
          icon: s.icon,
          label: s.label,
          rect: Rect.fromLTWH(cursor, top, w, actionDim),
          active: s.active,
          expanded: s.expanded,
          toggled: s.toggled,
          textLabel: s.text,
        ),
      );
      cursor += w + StreamingCodeMetrics.actionGap;
    }
    return totalW;
  }

  static Color _headerSurfaceOf(BistreThemeData theme) => theme.reducedEffects
      ? theme.bgSurface
      : theme.recessedSurfaceOn(
          theme.codeCardSurface,
          lightDepth: 0.045,
          darkDepth: 0.28,
        );

  static Object? _cachedHeaderKey;
  static double _cachedHeaderHeight = 38.0;

  /// Computes the exact header strip height shared between [layoutHeaderLabel]
  /// and the semantics/hit-test overlay so action centers stay aligned across
  /// every text scale and font family.
  static double measureHeaderHeight(CodeSurfaceEnv env) {
    final key = (
      env.theme.typography,
      env.textScaler,
      env.boldText,
      env.iconScale,
      env.textDirection,
    );
    if (_cachedHeaderKey == key) return _cachedHeaderHeight;
    final p = TextPainter(
      textDirection: env.textDirection,
      maxLines: 1,
      text: TextSpan(
        text: 'Ag',
        style: resolveInkTextStyle(
          InkTextRole.sectionEyebrow,
          env.theme,
          color: env.theme.inkPrimary,
          boldText: env.boldText,
          tabularFigures: true,
          isRtl: env.textDirection == TextDirection.rtl,
        ),
      ),
      textScaler: env.textScaler,
    );
    final double labelH;
    try {
      p.layout();
      labelH = p.height;
    } finally {
      p.dispose();
    }
    final iconSize = StreamingCodeMetrics.iconBase * env.iconScale;
    final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
    final h =
        StreamingCodeMetrics.padV * 2.0 +
        math.max(actionDim, math.max(iconSize, labelH));
    _cachedHeaderKey = key;
    _cachedHeaderHeight = h;
    return h;
  }

  static Object? _cachedSvgKey;
  static double _cachedSvgWidth = 64.0;

  /// Computes the exact SVG preview toggle button width shared between
  /// [layoutHeaderActions] and the semantics/hit-test overlay.
  static double measureSvgToggleWidth(CodeSurfaceEnv env, String text) {
    final key = (
      text,
      env.theme.typography,
      env.textScaler,
      env.boldText,
      env.iconScale,
      env.textDirection,
    );
    if (_cachedSvgKey == key) return _cachedSvgWidth;
    final tp = TextPainter(
      textDirection: env.textDirection,
      maxLines: 1,
      text: TextSpan(
        text: text,
        style: resolveInkTextStyle(
          InkTextRole.captionMeta,
          env.theme,
          color: env.theme.inkPrimary,
          boldText: env.boldText,
        ),
      ),
      textScaler: env.textScaler,
    );
    try {
      tp.layout();
      final w = 12.0 * env.iconScale + tp.width + 16.0;
      _cachedSvgKey = key;
      _cachedSvgWidth = w;
      return w;
    } finally {
      tp.dispose();
    }
  }

  void _layoutSvgTogglePainter(CodeSurfaceEnv env, String text) {
    final tp = svgTogglePainter ??= TextPainter(
      textDirection: env.textDirection,
      maxLines: 1,
    );
    final labelColor = BistreAccentOption.readableInk(
      env.theme.reducedEffects ? env.theme.inkPrimary : env.theme.inkSecondary,
      <Color>[_headerSurfaceOf(env.theme)],
      env.theme.inkPrimary,
    );
    tp
      ..textDirection = env.textDirection
      ..text = TextSpan(
        text: text,
        style: resolveInkTextStyle(
          InkTextRole.captionMeta,
          env.theme,
          color: labelColor,
          boldText: env.boldText,
        ),
      )
      ..textScaler = env.textScaler
      ..layout();
  }

  void layoutHeaderLabel({
    required CodeSurfaceEnv env,
    required String language,
    required int totalLineCount,
    required bool isOpen,
    required double maxLabelWidth,
  }) {
    headerLabel = _langLabelCache.resolve(
      env.l10n,
      language: language,
      lineCount: totalLineCount,
      isOpen: isOpen,
      isRtl: env.textDirection == TextDirection.rtl,
    );
    final p = labelPainter ??= TextPainter(
      textDirection: env.textDirection,
      maxLines: 1,
      ellipsis: '\u2026',
    );
    final labelColor = BistreAccentOption.readableInk(
      env.theme.reducedEffects ? env.theme.inkPrimary : env.theme.inkSecondary,
      <Color>[_headerSurfaceOf(env.theme)],
      env.theme.inkPrimary,
    );
    p
      ..textDirection = env.textDirection
      ..text = TextSpan(
        text: headerLabel,
        style: resolveInkTextStyle(
          InkTextRole.sectionEyebrow,
          env.theme,
          color: labelColor,
          boldText: env.boldText,
          tabularFigures: true,
          isRtl: env.textDirection == TextDirection.rtl,
        ),
      )
      ..textScaler = env.textScaler
      ..layout(maxWidth: math.max(0.0, maxLabelWidth));
    labelDirty = false;
    final iconSize = StreamingCodeMetrics.iconBase * env.iconScale;
    final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
    headerHeight =
        StreamingCodeMetrics.padV * 2.0 +
        math.max(actionDim, math.max(iconSize, p.height));
  }

  void layoutGutter({
    required CodeSurfaceEnv env,
    required int lineCount,
    required bool visible,
    required bool dirty,
  }) {
    if (!visible) {
      gutterWidth = 0.0;
      return;
    }
    if (!dirty && _gutterLineCount == lineCount && gutterPainter != null) {
      return;
    }
    _gutterLineCount = lineCount;
    final digits = lineCount.toString().length;
    final minW = digits <= 2 ? 22.0 : (digits * 9.0 + 4.0);
    final baseStyle = BistreTypography.codeBlock(
      env.theme.inkMuted,
      config: env.theme.typography,
    );
    final codeSurface = env.theme.codeCardSurface;
    final effectiveBg = env.theme.reducedEffects
        ? codeSurface
        : env.theme.recessedSurfaceOn(
            codeSurface,
            lightDepth: 0.035,
            darkDepth: 0.24,
          );
    final gutterInk = Color(
      BistreContrast.solveSyntaxToken(
        effectiveBg.toARGB32(),
        (env.theme.reducedEffects ? env.theme.inkSecondary : env.theme.inkMuted)
            .toARGB32(),
        minRatio: env.theme.reducedEffects ? 7.0 : 4.5,
      ),
    );
    final gutterStyle = baseStyle.copyWith(
      color: gutterInk,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    final buf = StringBuffer();
    for (var i = 1; i <= lineCount; i++) {
      if (i > 1) buf.write('\n');
      buf.write(i);
    }
    final p = gutterPainter ??= TextPainter(
      textAlign: TextAlign.end,
      textDirection: TextDirection.ltr,
    );
    p
      ..text = TextSpan(text: buf.toString(), style: gutterStyle)
      ..textScaler = env.textScaler
      ..layout(minWidth: minW);
    gutterWidth =
        StreamingCodeMetrics.gutterPadL +
        p.width +
        StreamingCodeMetrics.gutterPadR;
  }

  CodeActionSlot? hitAction(Offset localPosition) {
    for (final slot in actionSlots) {
      if (slot.rect.contains(localPosition)) return slot;
    }
    return null;
  }

  void assembleSemantics({
    required SemanticsNode parentNode,
    required SemanticsConfiguration parentConfig,
    required Iterable<SemanticsNode> existingChildren,
    required CodeSurfaceEnv env,
    required Size surfaceSize,
    required bool showBody,
    required ValueChanged<CodeActionKind> onAction,
  }) {
    final out = <SemanticsNode>[];
    final hNode = _headerSemNode ??= SemanticsNode();
    hNode
      ..rect = Rect.fromLTWH(0.0, 0.0, surfaceSize.width, headerHeight)
      ..updateWith(
        config: SemanticsConfiguration()
          ..label = headerLabel
          ..textDirection = env.textDirection,
      );
    out.add(hNode);

    if (showBody && surfaceSize.height > headerHeight) {
      final bNode = _bodySemNode ??= SemanticsNode();
      bNode
        ..rect = Rect.fromLTWH(
          0.0,
          headerHeight,
          surfaceSize.width,
          math.max(0.0, surfaceSize.height - headerHeight),
        )
        ..updateWith(
          config: SemanticsConfiguration()
            ..textDirection = TextDirection.ltr
            ..isReadOnly = true,
        );
      out.add(bNode);
    }

    parentNode.updateWith(
      config: parentConfig,
      childrenInInversePaintOrder: <SemanticsNode>[...out, ...existingChildren],
    );
  }

  void dispose() {
    labelPainter?.dispose();
    labelPainter = null;
    gutterPainter?.dispose();
    gutterPainter = null;
    svgTogglePainter?.dispose();
    svgTogglePainter = null;
  }
}

List<_ActionSpec> _buildActionSpecs({
  required CodeSurfaceEnv env,
  required bool isSvg,
  required bool previewSvg,
  required bool wrap,
  required bool folded,
  required bool hasSaveAction,
  required bool copied,
}) {
  final l10n = env.l10n;
  return <_ActionSpec>[
    if (isSvg)
      (
        kind: CodeActionKind.svgToggle,
        icon: previewSvg ? BistreUiIcon.code : BistreUiIcon.diagram,
        label: previewSvg
            ? (l10n?.t(L10nKey.chatSvgSourceHint) ?? 'Source')
            : (l10n?.t(L10nKey.chatSvgPreviewHint) ?? 'Preview'),
        active: previewSvg,
        expanded: null,
        toggled: previewSvg,
        text: previewSvg
            ? (l10n?.t(L10nKey.chatSvgSource) ?? 'Source')
            : (l10n?.t(L10nKey.chatSvgPreview) ?? 'Preview'),
      ),
    if (env.wrapOverrides != null)
      (
        kind: CodeActionKind.wrap,
        icon: BistreUiIcon.wrap,
        label: wrap
            ? (l10n?.t(L10nKey.chatCodeNoWrap) ?? 'Disable wrap')
            : (l10n?.t(L10nKey.chatCodeWrap) ?? 'Wrap lines'),
        active: wrap,
        expanded: null,
        toggled: wrap,
        text: null,
      ),
    (
      kind: CodeActionKind.fold,
      icon: BistreUiIcon.chevronUp,
      label: folded
          ? (l10n?.t(L10nKey.chatCodeUnfold) ?? 'Unfold')
          : (l10n?.t(L10nKey.chatCodeFold) ?? 'Fold'),
      active: false,
      expanded: !folded,
      toggled: null,
      text: null,
    ),
    if (hasSaveAction)
      (
        kind: CodeActionKind.save,
        icon: BistreUiIcon.download,
        label: l10n?.t(L10nKey.chatCodeSave) ?? 'Save',
        active: false,
        expanded: null,
        toggled: null,
        text: null,
      ),
    (
      kind: CodeActionKind.copy,
      icon: copied ? BistreUiIcon.check : BistreUiIcon.copy,
      label: copied
          ? (l10n?.t(L10nKey.chatActionCopied) ?? 'Copied')
          : (l10n?.t(L10nKey.chatCodeCopy) ?? 'Copy'),
      active: false,
      expanded: null,
      toggled: null,
      text: null,
    ),
  ];
}
