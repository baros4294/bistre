import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart'
    show BistreCopyIconButton;
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_code_card.dart'
    show
        buildArtifactHeaderStrip,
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

  @visibleForTesting
  static int debugCountAstNodes(String latex) =>
      countMathAstNodes(parseMathNodes(latex.trim()));

  @visibleForTesting
  static int debugCountMatrixCells(String latex) =>
      countMathMatrixCells(parseMathNodes(latex.trim()));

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
        final formula = nodes.isEmpty
            ? Text(trimmed, style: mathStyle)
            : _buildMathExpr(nodes, mathStyle, barColor);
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

class _MathDisplayPlateState extends State<_MathDisplayPlate>
    with SingleTickerProviderStateMixin {
  bool _hovered = false, _hasFocusWithin = false, _copied = false;
  AnimationController? _fade;
  CurvedAnimation? _curve;

  bool _isReduced(BuildContext context) => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _syncReveal(bool visible) {
    final target = visible ? 1.0 : 0.0;
    if (_isReduced(context)) {
      _fade
        ?..stop()
        ..value = target;
      return;
    }
    var ctrl = _fade;
    if (ctrl == null) {
      ctrl = _fade = AnimationController(
        vsync: this,
        value: visible ? 0.0 : 1.0,
      )..addListener(() => mounted ? setState(() {}) : null);
      _curve = CurvedAnimation(
        parent: ctrl,
        curve: BistreMotion.easeOut,
        reverseCurve: BistreMotion.easeIn,
      );
    }
    ctrl
      ..duration = BistreMotion.micro
      ..reverseDuration = BistreMotion.leaving;
    unawaited(visible ? ctrl.forward() : ctrl.reverse());
  }

  @override
  void dispose() {
    _curve?.dispose();
    _fade?.dispose();
    super.dispose();
  }

  void _updateState(VoidCallback fn, bool phone) {
    final prev = phone || _hovered || _hasFocusWithin || _copied;
    setState(fn);
    final next = phone || _hovered || _hasFocusWithin || _copied;
    if (prev != next) _syncReveal(next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final phone = isPhoneWidth(context);
    final sheetBg = theme.isDark ? theme.bgCanvas : theme.bgElevated;
    final prominent =
        phone || theme.reducedEffects || _hovered || _hasFocusWithin || _copied;
    final activeInk = resolveArtifactActionInk(theme, sheetBg, prominent: true);
    final revealT = _isReduced(context)
        ? (prominent ? 1.0 : 0.0)
        : (_curve?.value ?? (prominent ? 1.0 : 0.0));
    final copyInk = activeInk.withValues(alpha: revealT);
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return buildHoverFocusRegion(
      onHoverChanged: (v) {
        if (_hovered != v) _updateState(() => _hovered = v, phone);
      },
      onFocusChanged: (v) {
        if (_hasFocusWithin != v) {
          _updateState(() => _hasFocusWithin = v, phone);
        }
      },
      child: ClipRRect(
        borderRadius: BistreRadius.card,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: BistreRadius.card,
            border: Border.all(color: borderColor),
          ),
          child: DecoratedBox(
            key: const Key('math_display_plate'),
            decoration: BoxDecoration(
              color: widget.plateBg,
              borderRadius: BistreRadius.card,
            ),
            child: bistreColumn([
              buildArtifactHeaderStrip(
                theme,
                sheetSurface: sheetBg,
                icon: BistreUiIcon.bookOpen,
                label: InkText(
                  'LaTeX',
                  role: InkTextRole.sectionEyebrow,
                  color: theme.reducedEffects
                      ? theme.inkSecondary
                      : theme.inkMuted,
                  singleLine: true,
                  textDirection: TextDirection.ltr,
                ),
                actions: [
                  AdaptiveTapTarget(
                    compact: !phone,
                    child: BistreCopyIconButton(
                      key: const Key('math_copy_latex'),
                      size: phone ? 15 : 13,
                      dimension: phone ? 44 : 28,
                      color: copyInk,
                      semanticsLabel: l10n.t(L10nKey.chatMathCopyLatex),
                      copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                      onCopiedChanged: (v) {
                        if (_copied != v && mounted) {
                          _updateState(() => _copied = v, phone);
                        }
                      },
                      onCopy: () => widget.onCopyLatex(widget.latex),
                    ),
                  ),
                ],
              ),
              const FolioDivider(),
              LayoutBuilder(
                builder: (_, constraints) {
                  final minInnerWidth = constraints.maxWidth.isFinite
                      ? math.max(0.0, constraints.maxWidth - 40.0)
                      : 0.0;
                  return Directionality(
                    textDirection: TextDirection.ltr,
                    child: FocusableHorizontalScroller(
                      fadeColor: widget.plateBg,
                      borderRadius: BistreRadius.tiny,
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 20,
                        vertical: 16,
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(minWidth: minInnerWidth),
                        child: Center(child: widget.formula),
                      ),
                    ),
                  );
                },
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

Widget _buildMathExpr(
  List<MathNode> nodes,
  TextStyle style,
  Color hairlineColor,
) =>
    bistreRow([for (final n in nodes) _buildMathNode(n, style, hairlineColor)]);

Widget _buildMathNode(MathNode node, TextStyle style, Color hairlineColor) {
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
  );
  Widget glyph(String text, double factor) => Text.rich(
    TextSpan(
      text: text,
      style: style.copyWith(fontSize: scaled(factor)),
    ),
  );
  return switch (node) {
    MathTextNode(:final text) => Text.rich(TextSpan(text: text, style: style)),
    MathFracNode(:final num, :final den) => BistreSpacing.sym(4).pad(
      MathFractionBox(
        barColor: hairlineColor,
        barHeight: 1.15,
        gap: 3.0,
        numerator: child(num, 0.84),
        denominator: child(den, 0.84),
      ),
    ),
    MathSqrtNode(:final body) => bistreRow([
      glyph('√', 1.08),
      DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: hairlineColor, width: 1.1)),
        ),
        child: BistreSpacing.steb(2, 1, 3, 0).pad(child(body, 0.94)),
      ),
    ]),
    MathScriptNode(:final base, :final sup, :final sub) => Padding(
      padding: EdgeInsetsDirectional.symmetric(vertical: fontSize * 0.16),
      child: bistreRow([
        _buildMathNode(base, style, hairlineColor),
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
