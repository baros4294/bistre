import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_text_style.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'code_block_bands.dart' show CodeLineBand;
import 'code_block_controller.dart';
import 'code_block_gutter.dart';
import 'streaming_code_block_paint.dart';

export 'code_block_gutter.dart' show GutterBand;

/// Single source of truth for code block header actions, semantics overlay, and
/// context menu entries.
List<CodeActionSpec> resolveCodeActionSpecs({
  required CodeSurfaceEnv env,
  required bool isSvg,
  required bool previewSvg,
  required bool wrap,
  required bool folded,
  required bool hasSaveAction,
  required bool copied,
}) {
  final l10n = env.l10n;
  return <CodeActionSpec>[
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

TextStyle _headerLabelStyle(CodeSurfaceEnv env, Color color) =>
    resolveInkTextStyle(
      InkTextRole.sectionEyebrow,
      env.theme,
      color: color,
      boldText: env.boldText,
      tabularFigures: true,
      isRtl: env.textDirection == TextDirection.rtl,
    );

TextStyle _svgToggleStyle(CodeSurfaceEnv env, Color color) =>
    resolveInkTextStyle(
      InkTextRole.captionMeta,
      env.theme,
      color: color,
      boldText: env.boldText,
    );

double _computeHeaderHeight(CodeSurfaceEnv env, double labelH) {
  final iconSize = StreamingCodeMetrics.iconBase * env.iconScale;
  final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
  return StreamingCodeMetrics.padV * 2.0 +
      math.max(actionDim, math.max(iconSize, labelH));
}

/// Owns header label, SVG toggle, line-number gutter layout, action slots,
/// and child semantics nodes for [RenderCodeBlockSurface].
final class CodeSurfaceChromeState {
  final CodeLangLabelCache _langLabelCache = CodeLangLabelCache();
  final CodeGutterLayout gutter = CodeGutterLayout();
  final List<CodeActionSlot> actionSlots = <CodeActionSlot>[];
  SemanticsNode? _headerSemNode;
  SemanticsNode? _bodySemNode;

  TextPainter? labelPainter;
  TextPainter? svgTogglePainter;

  BistreThemeData? _colorsTheme;
  bool? _colorsReducedEffects;
  CodeChromeColors? _chromeColors;

  String headerLabel = '';
  double headerHeight = 38.0;
  bool labelDirty = true;
  int headerLabelLayoutCount = 0;

  List<GutterBand> get gutterBands => gutter.bands;
  TextPainter? get activeGutterPainter => gutter.activePainter;
  bool get hasActiveGutter => gutter.hasActive;
  double get activeGutterHeight => gutter.activeHeight;
  double get gutterWidth => gutter.width;
  int get gutterBandLayoutCount => gutter.layoutCount;

  CodeChromeColors resolveColors(BistreThemeData theme) {
    final cached = _chromeColors;
    if (cached != null &&
        _colorsTheme == theme &&
        _colorsReducedEffects == theme.reducedEffects) {
      return cached;
    }
    final codeSurface = theme.codeCardSurface;
    final headerSurface = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            codeSurface,
            lightDepth: 0.045,
            darkDepth: 0.28,
          );
    final gutterBg = theme.reducedEffects
        ? codeSurface
        : theme.recessedSurfaceOn(
            codeSurface,
            lightDepth: 0.035,
            darkDepth: 0.24,
          );
    final gutterInk = Color(
      BistreContrast.solveSyntaxToken(
        gutterBg.toARGB32(),
        (theme.reducedEffects ? theme.inkSecondary : theme.inkMuted).toARGB32(),
        minRatio: theme.reducedEffects ? 7.0 : 4.5,
      ),
    );
    final headerBg = <Color>[headerSurface];
    Color headerInk(Color fg) =>
        BistreAccentOption.readableInk(fg, headerBg, theme.inkPrimary);
    final langIconColor = headerInk(theme.accentBrass);
    final prominentInk = headerInk(
      theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary,
    );
    final resolved = (
      headerSurface: headerSurface,
      gutterBg: gutterBg,
      gutterInk: gutterInk,
      langIconColor: langIconColor,
      labelColor: prominentInk,
      restInk: headerInk(theme.inkMuted),
      prominentInk: prominentInk,
      copiedInk: headerInk(theme.statusOk),
      svgToggleIconColor: langIconColor,
      svgToggleActiveIconColor: headerInk(theme.accentWax),
    );
    _colorsTheme = theme;
    _colorsReducedEffects = theme.reducedEffects;
    return _chromeColors = resolved;
  }

  double layoutHeaderActions({
    required CodeSurfaceEnv env,
    required CodeSurfaceConfig config,
    required bool isOpen,
    required double outerMaxW,
    required bool hasBoundedWidth,
  }) {
    actionSlots.clear();
    if (isOpen) return 0.0;
    final specs = resolveCodeActionSpecs(
      env: env,
      isSvg: config.isSvg,
      previewSvg: config.previewSvg,
      wrap: config.wrap,
      folded: config.folded,
      hasSaveAction: config.hasSaveAction,
      copied: config.copied,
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
        style: _headerLabelStyle(env, env.theme.inkPrimary),
      ),
      textScaler: env.textScaler,
    );
    try {
      p.layout();
      _cachedHeaderKey = key;
      return _cachedHeaderHeight = _computeHeaderHeight(env, p.height);
    } finally {
      p.dispose();
    }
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
        style: _svgToggleStyle(env, env.theme.inkPrimary),
      ),
      textScaler: env.textScaler,
    );
    try {
      tp.layout();
      _cachedSvgKey = key;
      return _cachedSvgWidth = 12.0 * env.iconScale + tp.width + 16.0;
    } finally {
      tp.dispose();
    }
  }

  void _layoutSvgTogglePainter(CodeSurfaceEnv env, String text) {
    final tp = svgTogglePainter ??= TextPainter(
      textDirection: env.textDirection,
      maxLines: 1,
    );
    tp
      ..textDirection = env.textDirection
      ..text = TextSpan(
        text: text,
        style: _svgToggleStyle(env, resolveColors(env.theme).labelColor),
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
    headerLabelLayoutCount++;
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
    p
      ..textDirection = env.textDirection
      ..text = TextSpan(
        text: headerLabel,
        style: _headerLabelStyle(env, resolveColors(env.theme).labelColor),
      )
      ..textScaler = env.textScaler
      ..layout(maxWidth: math.max(0.0, maxLabelWidth));
    labelDirty = false;
    headerHeight = _computeHeaderHeight(env, p.height);
  }

  void layoutGutter({
    required CodeSurfaceEnv env,
    required List<CodeLineBand> codeBands,
    required int totalLineCount,
    required bool visible,
    required bool forceRelayout,
  }) => gutter.layout(
    env: env,
    gutterInk: resolveColors(env.theme).gutterInk,
    codeBands: codeBands,
    totalLineCount: totalLineCount,
    visible: visible,
    forceRelayout: forceRelayout,
  );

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
    gutter.dispose();
    svgTogglePainter?.dispose();
    svgTogglePainter = null;
  }
}
