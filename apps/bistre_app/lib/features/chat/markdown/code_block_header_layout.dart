import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_text_style.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'code_block_bands.dart' show CodeLineBand;
import 'code_block_controller.dart';
import 'streaming_code_block_paint.dart';

/// A single laid-out line-number gutter band aligned to a [CodeLineBand].
final class GutterBand {
  GutterBand({required this.startLine, required this.lineCount});

  int startLine;
  int lineCount;
  TextPainter? painter;
  double width = 0.0;
  double height = 0.0;
  bool dirty = true;

  void layout(TextStyle style, TextScaler scaler, double minWidth) {
    final buf = StringBuffer();
    final endLine = startLine + lineCount - 1;
    for (var i = startLine; i <= endLine; i++) {
      if (i > startLine) buf.write('\n');
      buf.write(i);
    }
    final p = painter ??= TextPainter(
      textAlign: TextAlign.end,
      textDirection: TextDirection.ltr,
    );
    p
      ..text = TextSpan(text: buf.toString(), style: style)
      ..textScaler = scaler
      ..layout(minWidth: minWidth);
    width = p.width;
    height = p.height;
    dirty = false;
  }

  void dispose() {
    painter?.dispose();
    painter = null;
    dirty = true;
  }
}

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
  final List<GutterBand> gutterBands = <GutterBand>[];
  TextPainter? activeGutterPainter;
  TextPainter? _digitMeasurePainter;
  TextPainter? svgTogglePainter;

  BistreThemeData? _colorsTheme;
  bool? _colorsReducedEffects;
  CodeChromeColors? _chromeColors;

  int _gutterDigits = -1;
  BistreThemeData? _gutterTheme;
  TextScaler? _gutterTextScaler;
  double _gutterMinW = 0.0;
  int _activeGutterStart = -1;
  int _activeGutterLines = 0;
  double activeGutterHeight = 0.0;
  double _activeGutterWidth = 0.0;

  String headerLabel = '';
  double headerHeight = 38.0;
  double gutterWidth = 0.0;
  bool labelDirty = true;

  int headerLabelLayoutCount = 0;
  int gutterBandLayoutCount = 0;

  bool get hasActiveGutter => _activeGutterLines > 0;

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
    final langIconColor = BistreAccentOption.readableInk(
      theme.accentBrass,
      headerBg,
      theme.inkPrimary,
    );
    final prominentInk = BistreAccentOption.readableInk(
      theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary,
      headerBg,
      theme.inkPrimary,
    );
    final restInk = BistreAccentOption.readableInk(
      theme.inkMuted,
      headerBg,
      theme.inkPrimary,
    );
    final copiedInk = BistreAccentOption.readableInk(
      theme.statusOk,
      headerBg,
      theme.inkPrimary,
    );
    final svgToggleActiveIconColor = BistreAccentOption.readableInk(
      theme.accentWax,
      headerBg,
      theme.inkPrimary,
    );
    final resolved = (
      headerSurface: headerSurface,
      gutterBg: gutterBg,
      gutterInk: gutterInk,
      langIconColor: langIconColor,
      labelColor: prominentInk,
      restInk: restInk,
      prominentInk: prominentInk,
      copiedInk: copiedInk,
      svgToggleIconColor: langIconColor,
      svgToggleActiveIconColor: svgToggleActiveIconColor,
    );
    _colorsTheme = theme;
    _colorsReducedEffects = theme.reducedEffects;
    _chromeColors = resolved;
    return resolved;
  }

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
    final colors = resolveColors(env.theme);
    tp
      ..textDirection = env.textDirection
      ..text = TextSpan(
        text: text,
        style: resolveInkTextStyle(
          InkTextRole.captionMeta,
          env.theme,
          color: colors.labelColor,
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
    final colors = resolveColors(env.theme);
    p
      ..textDirection = env.textDirection
      ..text = TextSpan(
        text: headerLabel,
        style: resolveInkTextStyle(
          InkTextRole.sectionEyebrow,
          env.theme,
          color: colors.labelColor,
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

  double _measureGutterMinWidth(
    int digits,
    TextStyle gutterStyle,
    TextScaler scaler,
  ) {
    final baseMinW = digits <= 2 ? 22.0 : (digits * 9.0 + 4.0);
    final probe = _digitMeasurePainter ??= TextPainter(
      textDirection: TextDirection.ltr,
    );
    probe
      ..text = TextSpan(text: '0' * digits, style: gutterStyle)
      ..textScaler = scaler
      ..layout();
    return math.max(baseMinW, probe.width);
  }

  void layoutGutter({
    required CodeSurfaceEnv env,
    required List<CodeLineBand> codeBands,
    required int totalLineCount,
    required bool visible,
    required bool forceRelayout,
  }) {
    if (!visible) {
      gutterWidth = 0.0;
      return;
    }
    final digits = totalLineCount.toString().length;
    final globalDirty =
        forceRelayout ||
        _gutterDigits != digits ||
        _gutterTheme != env.theme ||
        _gutterTextScaler != env.textScaler;
    final colors = resolveColors(env.theme);
    final gutterStyle = BistreTypography.codeBlock(
      colors.gutterInk,
      config: env.theme.typography,
    ).copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]);
    if (globalDirty || _gutterMinW <= 0.0) {
      _gutterMinW = _measureGutterMinWidth(digits, gutterStyle, env.textScaler);
      _gutterDigits = digits;
      _gutterTheme = env.theme;
      _gutterTextScaler = env.textScaler;
    }
    final minW = _gutterMinW;

    while (gutterBands.length > codeBands.length) {
      gutterBands.removeLast().dispose();
    }
    var maxW = minW;
    for (var i = 0; i < codeBands.length; i++) {
      final cb = codeBands[i];
      if (i < gutterBands.length) {
        final gb = gutterBands[i];
        if (gb.startLine != cb.startLine || gb.lineCount != cb.lineCount) {
          gb.startLine = cb.startLine;
          gb.lineCount = cb.lineCount;
          gb.dirty = true;
        }
        if (globalDirty || gb.dirty || gb.painter == null) {
          gb.layout(gutterStyle, env.textScaler, minW);
          gutterBandLayoutCount++;
        }
        if (gb.width > maxW) maxW = gb.width;
      } else {
        final gb = GutterBand(startLine: cb.startLine, lineCount: cb.lineCount)
          ..layout(gutterStyle, env.textScaler, minW);
        gutterBandLayoutCount++;
        gutterBands.add(gb);
        if (gb.width > maxW) maxW = gb.width;
      }
    }

    final activeW = _layoutActiveGutter(
      codeBands: codeBands,
      totalLineCount: totalLineCount,
      gutterStyle: gutterStyle,
      scaler: env.textScaler,
      minW: minW,
      globalDirty: globalDirty,
    );
    if (activeW > maxW) maxW = activeW;

    gutterWidth =
        StreamingCodeMetrics.gutterPadL +
        maxW +
        StreamingCodeMetrics.gutterPadR;
  }

  double _layoutActiveGutter({
    required List<CodeLineBand> codeBands,
    required int totalLineCount,
    required TextStyle gutterStyle,
    required TextScaler scaler,
    required double minW,
    required bool globalDirty,
  }) {
    final completedLines = codeBands.isEmpty
        ? 0
        : codeBands.last.startLine + codeBands.last.lineCount - 1;
    final tailLines = math.max(0, totalLineCount - completedLines);
    if (tailLines <= 0) {
      _activeGutterStart = -1;
      _activeGutterLines = 0;
      activeGutterHeight = 0.0;
      _activeGutterWidth = 0.0;
      return 0.0;
    }
    final tailStart = completedLines + 1;
    if (globalDirty ||
        activeGutterPainter == null ||
        _activeGutterStart != tailStart ||
        _activeGutterLines != tailLines) {
      final buf = StringBuffer();
      for (var i = 0; i < tailLines; i++) {
        if (i > 0) buf.write('\n');
        buf.write(tailStart + i);
      }
      final p = activeGutterPainter ??= TextPainter(
        textAlign: TextAlign.end,
        textDirection: TextDirection.ltr,
      );
      p
        ..text = TextSpan(text: buf.toString(), style: gutterStyle)
        ..textScaler = scaler
        ..layout(minWidth: minW);
      _activeGutterStart = tailStart;
      _activeGutterLines = tailLines;
      activeGutterHeight = p.height;
      _activeGutterWidth = p.width;
      gutterBandLayoutCount++;
    }
    return _activeGutterWidth;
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
    for (final gb in gutterBands) {
      gb.dispose();
    }
    gutterBands.clear();
    activeGutterPainter?.dispose();
    activeGutterPainter = null;
    _digitMeasurePainter?.dispose();
    _digitMeasurePainter = null;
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
