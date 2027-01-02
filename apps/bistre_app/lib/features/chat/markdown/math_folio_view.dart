import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart'
    show RestAccessibleActions;
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_code_card.dart'
    show
        buildArtifactCopyButton,
        buildHoverFocusRegion,
        resolveArtifactActionInk;
import 'math_fraction_layout.dart';
import 'math_spoken_semantics.dart';
import 'math_tex_parser.dart';

/// Pure-Dart TeX math formula renderer backed by Bistre's bundled offline
/// `NotoSansMath` font. Supports display `$$...$$` and inline `$...$` formulas.
class MathFolioView extends StatelessWidget {
  const MathFolioView({
    super.key,
    required this.latex,
    required this.onCopyLatex,
    this.displayMode = true,
    this.reduceMotionOverride = false,
  });

  final String latex;
  final ValueChanged<String> onCopyLatex;
  final bool displayMode;
  final bool reduceMotionOverride;

  /// Hard caps guarding against exponential/pathological TeX AST blowups (`3D D2-04`).
  static const int maxAstNodes = kMaxMathAstNodes,
      maxMatrixCells = kMaxMathMatrixCells;

  /// Converts TeX commands, fractions, roots, superscripts, and subscripts into
  /// clean copyable Unicode glyphs rendered in `NotoSansMath`.
  static String renderInlineUnicode(String tex) => renderInlineMathUnicode(tex);

  /// Serializes inline TeX into a localized spoken phrase for screen readers.
  static String renderInlineSpoken(
    String tex,
    BistreLocalizationController l10n,
  ) => serializeMathAstToSpoken(parseMathNodes(tex.trim()), l10n);

  @override
  Widget build(BuildContext context) {
    unawaited(LazyFontGate.math.ensureLoaded());
    return ListenableBuilder(
      listenable: LazyFontGate.math.ready,
      builder: (context, _) {
        final theme = BistreTheme.of(context);
        final l10n = BistreLocalizations.of(context);
        final baseSize = theme.typography.baseFontSizePx;
        final plateBg = theme.reducedEffects
            ? theme.bgSurface
            : theme.recessedSurfaceOn(
                theme.bgCanvas,
                lightDepth: 0.038,
                darkDepth: 0.28,
              );
        final mathStyle = TextStyle(
          fontFamily: LazyFontGate.math.isLoaded
              ? LazyFontGate.math.family
              : null,
          fontSize: displayMode ? baseSize * 1.18 : baseSize * 1.02,
          height: 1.35,
          color: theme.inkPrimary,
        );
        final barColor = theme.reducedEffects
            ? theme.inkPrimary
            : BistreAccentOption.readableInk(theme.inkSecondary, [
                displayMode ? plateBg : theme.bgCanvas,
              ], theme.inkPrimary);

        final trimmed = latex.trim();
        final nodes = parseMathNodes(trimmed);
        final scale = MediaQuery.textScalerOf(context)
            .scale(1.0)
            .clamp(1.0, 2.0);
        final formula = nodes.isEmpty
            ? Text(trimmed, style: mathStyle)
            : _buildMathExpr(nodes, mathStyle, barColor, scale);
        final rendered = Semantics(
          container: true,
          label: serializeMathAstToSpoken(nodes, l10n),
          excludeSemantics: true,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: formula,
          ),
        );

        if (!displayMode) return rendered;
        return _MathDisplayPlate(
          plateBg: plateBg,
          latex: latex,
          onCopyLatex: onCopyLatex,
          reduceMotionOverride: reduceMotionOverride,
          formula: rendered,
        );
      },
    );
  }
}

class _MathDisplayPlate extends StatefulWidget {
  const _MathDisplayPlate({
    required this.plateBg,
    required this.latex,
    required this.onCopyLatex,
    required this.reduceMotionOverride,
    required this.formula,
  });

  final Color plateBg;
  final String latex;
  final ValueChanged<String> onCopyLatex;
  final bool reduceMotionOverride;
  final Widget formula;

  @override
  State<_MathDisplayPlate> createState() => _MathDisplayPlateState();
}

class _MathDisplayPlateState extends State<_MathDisplayPlate> {
  bool _hovered = false, _hasFocusWithin = false, _copied = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final phone = isPhoneWidth(context);
    final hairline = folioBorderColor(theme);
    final showCopy =
        phone || theme.reducedEffects || _hovered || _hasFocusWithin || _copied;
    final actionInk = resolveArtifactActionInk(
      theme,
      widget.plateBg,
      prominent: showCopy,
    );

    return buildHoverFocusRegion(
      onHoverChanged: (v) {
        if (_hovered != v) setState(() => _hovered = v);
      },
      onFocusChanged: (v) {
        if (_hasFocusWithin != v) setState(() => _hasFocusWithin = v);
      },
      child: DecoratedBox(
        key: const Key('math_display_plate'),
        decoration: BoxDecoration(
          color: theme.reducedEffects ? widget.plateBg : null,
          gradient: theme.reducedEffects
              ? null
              : LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: theme.isDark
                      ? const <Color>[
                          Color(0xFF332920),
                          Color(0xFF251E18),
                          Color(0xFF1D1712),
                        ]
                      : const <Color>[
                          Color(0xFFFFFCF5),
                          Color(0xFFF7EFE0),
                          Color(0xFFEDE0C9),
                        ],
                  stops: const <double>[0.0, 0.45, 1.0],
                ),
          borderRadius: BistreRadius.card,
          border: Border.all(color: hairline),
          boxShadow: folioCardShadows(theme),
        ),
        child: Padding(
          padding: const EdgeInsets.all(1),
          child: ClipRRect(
            borderRadius: const BorderRadius.all(
              Radius.circular(BistreRadius.r10 - 1),
            ),
            child: Folio3DBevelOverlay(
              radius: const BorderRadius.all(
                Radius.circular(BistreRadius.r10 - 1),
              ),
              child: Stack(
                children: [
                  PositionedDirectional(
                    start: 0,
                    top: 0,
                    bottom: 0,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.reducedEffects ? theme.accentWax : null,
                          gradient: theme.reducedEffects
                              ? null
                              : satinBronzeGradient(theme),
                        ),
                        child: const SizedBox(width: 3.5),
                      ),
                    ),
                  ),
                  LayoutBuilder(
                    builder: (_, constraints) {
                      final minInnerWidth = constraints.maxWidth.isFinite
                          ? math.max(0.0, constraints.maxWidth - 48.0)
                          : 0.0;
                      return Directionality(
                        textDirection: TextDirection.ltr,
                        child: FocusableHorizontalScroller(
                          fadeColor: widget.plateBg,
                          padding: const EdgeInsetsDirectional.symmetric(
                            horizontal: 24,
                            vertical: 18,
                          ),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              minWidth: minInnerWidth,
                            ),
                            child: Center(child: widget.formula),
                          ),
                        ),
                      );
                    },
                  ),
                  PositionedDirectional(
                    top: 6,
                    end: 6,
                    child: SelectionContainer.disabled(
                      child: RestAccessibleActions(
                        visible: showCopy,
                        collapseWhenHidden: false,
                        reduceMotionOverride: widget.reduceMotionOverride,
                        child: buildArtifactCopyButton(
                          key: const Key('math_copy_latex'),
                          theme: theme,
                          ink: actionInk,
                          phone: phone,
                          semanticsLabel: l10n.t(L10nKey.chatMathCopyLatex),
                          copiedSemanticsLabel: l10n.t(
                            L10nKey.chatActionCopied,
                          ),
                          onCopiedChanged: (v) {
                            if (_copied != v && mounted) {
                              setState(() => _copied = v);
                            }
                          },
                          onCopy: () => widget.onCopyLatex(widget.latex),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const String _kRelOps = '=<>≤≥≠≈≡∼→←↔⇒⇐⇔';
const String _kBinOps = '+-−±∓×÷·⋅';
const String _kOpChars =
    r'=<>+\-\u2212\u00B1\u2213\u00D7\u00F7\u00B7\u22C5\u2264\u2265\u2260\u2248\u2261\u223C\u2192\u2190\u2194\u21D2\u21D0\u21D4';

final RegExp _kMathInnerOpRe = RegExp(
  '(?<=[^\\s(\\[{])\\s*([$_kOpChars])\\s*(?=[^\\s)\\]},;:])',
);
final RegExp _kMathLeadingOpRe = RegExp('^\\s*([$_kOpChars])\\s*(?=\\S)');
final RegExp _kMathTrailingOpRe = RegExp('(?<=\\S)\\s*([$_kOpChars])\\s*\$');

String _normalizeOpGlyph(String op) => op == '-' ? '\u2212' : op;

String _formatMathOperators(
  String text, {
  required bool hasPrev,
  required bool hasNext,
}) {
  var out = text.replaceAllMapped(
    _kMathInnerOpRe,
    (m) => '\u2005${_normalizeOpGlyph(m[1]!)}\u2005',
  );
  if (hasPrev) {
    out = out.replaceFirstMapped(
      _kMathLeadingOpRe,
      (m) => '\u2005${_normalizeOpGlyph(m[1]!)}\u2005',
    );
  }
  if (hasNext) {
    out = out.replaceFirstMapped(
      _kMathTrailingOpRe,
      (m) => '\u2005${_normalizeOpGlyph(m[1]!)}\u2005',
    );
  }
  return out;
}

Widget _buildMathExpr(
  List<MathNode> nodes,
  TextStyle style,
  Color hairlineColor,
  double textScale,
) => bistreRow([
  for (var i = 0; i < nodes.length; i++)
    _buildMathNode(
      nodes[i],
      style,
      hairlineColor,
      textScale,
      hasPrev: i > 0,
      hasNext: i + 1 < nodes.length,
    ),
]);

Widget _buildMathNode(
  MathNode node,
  TextStyle style,
  Color hairlineColor,
  double textScale, {
  bool hasPrev = false,
  bool hasNext = false,
}) {
  final rawFontSize =
      style.fontSize ?? BistreTypographyConfig.defaults.baseFontSizePx;
  final fontSize = rawFontSize.isFinite
      ? rawFontSize.clamp(6.0, 72.0)
      : BistreTypographyConfig.defaults.baseFontSizePx;
  double scaled(double factor) => (fontSize * factor).clamp(6.0, 72.0);
  Widget child(List<MathNode> list, double factor) => _buildMathExpr(
    list,
    style.copyWith(fontSize: scaled(factor)),
    hairlineColor,
    textScale,
  );
  Widget glyph(String text, double factor) => Text.rich(
    TextSpan(
      text: text,
      style: style.copyWith(fontSize: scaled(factor)),
    ),
  );
  return switch (node) {
    MathTextNode(:final text) => _buildMathTextNode(
      text,
      style,
      fontSize,
      textScale,
      hasPrev: hasPrev,
      hasNext: hasNext,
    ),
    MathFracNode(:final num, :final den) => BistreSpacing.sym(6).pad(
      MathFractionBox(
        barColor: hairlineColor,
        barHeight: 1.15,
        gap: 4.5,
        numerator: child(num, 0.84),
        denominator: child(den, 0.84),
      ),
    ),
    MathSqrtNode(:final body) => MathRadicalBox(
      color: hairlineColor,
      fontSize: fontSize,
      textScale: textScale,
      child: child(body, 0.94),
    ),
    MathScriptNode(:final base, :final sup, :final sub) => Padding(
      padding: EdgeInsetsDirectional.symmetric(vertical: fontSize * 0.16),
      child: bistreRow([
        _buildMathNode(base, style, hairlineColor, textScale),
        bistreColumn([
          if (sup != null)
            Transform.translate(
              offset: Offset(0, -fontSize * 0.18),
              child: child(sup, 0.68),
            ),
          if (sub != null)
            Transform.translate(
              offset: Offset(0, fontSize * 0.14),
              child: child(sub, 0.68),
            ),
        ], start: true),
      ]),
    ),
    MathMatrixNode(:final rows) => bistreRow([
      glyph('[', 1.45),
      BistreSpacing.sym(4).pad(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final row in rows)
              BistreSpacing.symV(2).pad(
                bistreRow([
                  for (var c = 0; c < row.length; c++) ...[
                    if (c > 0) const SizedBox(width: 12),
                    child(row[c], 0.92),
                  ],
                ]),
              ),
          ],
        ),
      ),
      glyph(']', 1.45),
    ]),
  };
}

Widget _buildMathTextNode(
  String text,
  TextStyle style,
  double fontSize,
  double textScale, {
  required bool hasPrev,
  required bool hasNext,
}) {
  final trimmed = text.trim();
  if (trimmed.length == 1 &&
      (_kRelOps.contains(trimmed) || _kBinOps.contains(trimmed))) {
    final op = _normalizeOpGlyph(trimmed);
    final isRel = _kRelOps.contains(trimmed);
    final pad = (hasPrev && hasNext)
        ? fontSize * textScale * (isRel ? 0.24 : 0.18)
        : 0.0;
    final widget = Text.rich(TextSpan(text: op, style: style));
    return pad > 0
        ? Padding(
            padding: EdgeInsetsDirectional.symmetric(horizontal: pad),
            child: widget,
          )
        : widget;
  }
  return Text.rich(
    TextSpan(
      text: _formatMathOperators(text, hasPrev: hasPrev, hasNext: hasNext),
      style: style,
    ),
  );
}
