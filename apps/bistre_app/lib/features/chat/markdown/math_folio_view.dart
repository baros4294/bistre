import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'math_fraction_layout.dart';
import 'math_spoken_semantics.dart';

/// Pure-Dart TeX math formula renderer backed by Bistre's bundled offline `NotoSansMath` font.
/// Zero WebView, zero third-party packages, zero Material/Cupertino dependencies.
/// Supports display `$$...$$` and inline `$...$`: fractions (`\frac`), superscripts (`^`),
/// subscripts (`_`), square roots (`\sqrt`), Greek symbols, operators, and matrices.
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

  /// Converts TeX commands, fractions, roots, superscripts, and subscripts into clean
  /// copyable Unicode glyphs rendered in `NotoSansMath`.
  static String renderInlineUnicode(String tex) => _renderInlineMath(tex);

  /// Serializes inline TeX into a localized spoken phrase for screen readers.
  static String renderInlineSpoken(
    String tex,
    BistreLocalizationController l10n,
  ) => serializeMathAstToSpoken(_parseMathNodes(tex.trim()), l10n);

  @visibleForTesting
  static int debugCountAstNodes(String latex) =>
      countMathAstNodes(_parseMathNodes(latex.trim()));

  @visibleForTesting
  static int debugCountMatrixCells(String latex) =>
      countMathMatrixCells(_parseMathNodes(latex.trim()));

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
        final nodes = _parseMathNodes(trimmed);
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
      if (_fade != null) {
        _fade!
          ..stop()
          ..value = target;
      }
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
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final copyInk = theme.reducedEffects
        ? theme.inkPrimary
        : BistreAccentOption.readableInk(theme.inkMuted, [
            widget.plateBg,
          ], theme.inkPrimary);
    final revealCopy = phone || _hovered || _hasFocusWithin || _copied;
    final reduced = _isReduced(context);
    final endInset = phone ? 44.0 : 20.0;
    final revealT = reduced
        ? (revealCopy ? 1.0 : 0.0)
        : (_curve?.value ?? (revealCopy ? 1.0 : 0.0));
    final effectiveCopyInk = copyInk.withValues(alpha: copyInk.a * revealT);
    final copyAction = BistreCopyIconButton(
      key: const Key('math_copy_latex'),
      dimension: phone ? 30 : 26,
      color: effectiveCopyInk,
      copiedColor: theme.statusOk,
      deferChrome: true,
      semanticsLabel: l10n.t(L10nKey.chatMathCopyLatex),
      copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
      onCopiedChanged: (v) {
        if (_copied != v && mounted) {
          _updateState(() => _copied = v, phone);
        }
      },
      onCopy: () => widget.onCopyLatex(widget.latex),
    );

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) _updateState(() => _hovered = true, phone);
      },
      onExit: (_) {
        if (_hovered) _updateState(() => _hovered = false, phone);
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        onFocusChange: (focused) {
          if (_hasFocusWithin != focused) {
            _updateState(() => _hasFocusWithin = focused, phone);
          }
        },
        child: DecoratedBox(
          key: const Key('math_display_plate'),
          decoration: BoxDecoration(
            color: widget.plateBg,
            border: Border(
              top: BorderSide(color: ruleColor),
              bottom: BorderSide(color: ruleColor),
            ),
          ),
          child: Stack(
            children: [
              LayoutBuilder(
                builder: (_, constraints) {
                  final minInnerWidth = constraints.maxWidth.isFinite
                      ? math.max(0.0, constraints.maxWidth - 20.0 - endInset)
                      : 0.0;
                  return Directionality(
                    textDirection: TextDirection.ltr,
                    child: FocusableHorizontalScroller(
                      fadeColor: widget.plateBg,
                      borderRadius: BistreRadius.tiny,
                      padding: EdgeInsetsDirectional.fromSTEB(
                        20,
                        22,
                        endInset,
                        22,
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(minWidth: minInnerWidth),
                        child: Center(child: widget.formula),
                      ),
                    ),
                  );
                },
              ),
              PositionedDirectional(
                top: 6,
                end: 6,
                child: SelectionContainer.disabled(child: copyAction),
              ),
            ],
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

const int _kMaxMathDepth = 16;

List<MathNode> _parseMathNodes(
  String input, {
  int depth = 0,
  MathParseBudget? budget,
}) {
  final cap = budget ?? MathParseBudget();
  if (cap.remainingNodes <= 0) return const [];
  if (depth >= _kMaxMathDepth) {
    if (!cap.takeNode()) return const <MathNode>[];
    return <MathNode>[MathTextNode(substituteMathSymbols(input))];
  }
  final nodes = <MathNode>[];
  var i = 0;
  final buf = StringBuffer();

  void flushText() {
    if (buf.isNotEmpty) {
      if (cap.takeNode()) {
        nodes.add(MathTextNode(substituteMathSymbols(buf.toString())));
      }
      buf.clear();
    }
  }

  (String, int) readGroup(int start) {
    var pos = start;
    while (pos < input.length && input[pos] == ' ') pos++;
    if (pos >= input.length) return ('', pos);
    if (input[pos] != '{') {
      if (input[pos] == r'\') {
        final end = readMathCommandEnd(input, pos);
        return (input.substring(pos, end), end);
      }
      return (input[pos], pos + 1);
    }
    var braceDepth = 0;
    final bodyStart = pos + 1;
    while (pos < input.length) {
      if (input[pos] == '{') braceDepth++;
      if (input[pos] == '}') {
        braceDepth--;
        if (braceDepth == 0) {
          return (input.substring(bodyStart, pos), pos + 1);
        }
      }
      pos++;
    }
    return (input.substring(bodyStart), input.length);
  }

  while (i < input.length && cap.remainingNodes > 0) {
    if (input.startsWith(r'\begin{pmatrix}', i) ||
        input.startsWith(r'\begin{bmatrix}', i) ||
        input.startsWith(r'\begin{matrix}', i)) {
      flushText();
      final envEnd = input.indexOf('}', i);
      final envName = input.substring(i + 7, envEnd);
      final closeTag = '\\end{$envName}';
      final closeIdx = cap.unclosedEnvs.contains(envName)
          ? -1
          : input.indexOf(closeTag, envEnd + 1);
      if (closeIdx < 0) cap.unclosedEnvs.add(envName);
      if (closeIdx > envEnd) {
        if (!cap.takeNode()) break;
        final body = input.substring(envEnd + 1, closeIdx);
        final rows = <List<List<MathNode>>>[];
        for (final rawRow in body.split(r'\\')) {
          if (rawRow.trim().isEmpty) continue;
          if (cap.remainingMatrixCells <= 0 || cap.remainingNodes <= 0) break;
          final cells = <List<MathNode>>[];
          for (final rawCell in rawRow.split('&')) {
            if (!cap.takeMatrixCell() || cap.remainingNodes <= 0) break;
            cells.add(
              _parseMathNodes(rawCell.trim(), depth: depth + 1, budget: cap),
            );
          }
          if (cells.isNotEmpty) rows.add(cells);
        }
        nodes.add(MathMatrixNode(rows));
        i = closeIdx + closeTag.length;
        continue;
      }
    }

    if (input.startsWith(r'\frac', i)) {
      flushText();
      final (numStr, p1) = readGroup(i + 5);
      final (denStr, p2) = readGroup(p1);
      if (!cap.takeNode()) break;
      nodes.add(
        MathFracNode(
          _parseMathNodes(numStr, depth: depth + 1, budget: cap),
          _parseMathNodes(denStr, depth: depth + 1, budget: cap),
        ),
      );
      i = p2;
      continue;
    }

    if (input.startsWith(r'\sqrt', i)) {
      flushText();
      final (radStr, p1) = readGroup(i + 5);
      if (!cap.takeNode()) break;
      nodes.add(
        MathSqrtNode(_parseMathNodes(radStr, depth: depth + 1, budget: cap)),
      );
      i = p1;
      continue;
    }

    if (input[i] == '^' || input[i] == '_') {
      MathNode base;
      if (buf.isNotEmpty) {
        final raw = buf.toString();
        buf.clear();
        if (raw.length > 1) {
          if (cap.takeNode()) {
            nodes.add(
              MathTextNode(
                substituteMathSymbols(raw.substring(0, raw.length - 1)),
              ),
            );
          }
          if (!cap.takeNode()) break;
          base = MathTextNode(substituteMathSymbols(raw[raw.length - 1]));
        } else {
          if (!cap.takeNode()) break;
          base = MathTextNode(substituteMathSymbols(raw));
        }
      } else if (nodes.isNotEmpty) {
        base = nodes.removeLast();
      } else {
        if (!cap.takeNode()) break;
        base = const MathTextNode('');
      }
      if (!cap.takeNode()) {
        nodes.add(base);
        break;
      }

      List<MathNode>? sup, sub;
      while (i < input.length && (input[i] == '^' || input[i] == '_')) {
        final isSup = input[i] == '^';
        final (grp, nextPos) = readGroup(i + 1);
        if (isSup) {
          sup = _parseMathNodes(grp, depth: depth + 1, budget: cap);
        } else {
          sub = _parseMathNodes(grp, depth: depth + 1, budget: cap);
        }
        i = nextPos;
      }
      nodes.add(MathScriptNode(base: base, sup: sup, sub: sub));
      continue;
    }

    if (input[i] == r'\') {
      final cmdEnd = readMathCommandEnd(input, i);
      final cmd = input.substring(i, cmdEnd);
      if (cmd == r'\left' || cmd == r'\right') {
        i = cmdEnd;
        continue;
      }
      if (cmd == r'\text' || cmd == r'\mathrm' || cmd == r'\mathbf') {
        final (grp, nextPos) = readGroup(cmdEnd);
        buf.write(grp);
        i = nextPos;
        continue;
      }
      buf.write(kMathSymbols[cmd] ?? cmd.substring(1));
      i = cmdEnd;
      continue;
    }

    if (input[i] == '{' || input[i] == '}') {
      i++;
      continue;
    }

    buf.write(input[i]);
    i++;
  }

  flushText();
  return nodes;
}

final RegExp _kTexFracPattern = RegExp(r'\\frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}');
final RegExp _kTexSqrtPattern = RegExp(r'\\sqrt\s*\{([^{}]*)\}');
final RegExp _kTexSupPattern = RegExp(r'\^\{([^{}]+)\}|\^([A-Za-z0-9+\-=()])');
final RegExp _kTexSubPattern = RegExp(r'_\{([^{}]+)\}|_([A-Za-z0-9+\-=()])');
final RegExp _kCollapseWsPattern = RegExp(r'\s+');

String _renderInlineMath(String tex) {
  var out = tex.trim();
  // Convert `\frac{num}{den}` iteratively (innermost first) into readable inline fractions.
  for (var pass = 0; pass < 4 && out.contains(r'\frac'); pass++) {
    out = out.replaceAllMapped(_kTexFracPattern, (m) {
      final num = m.group(1)!.trim(), den = m.group(2)!.trim();
      final left = !num.contains(' ') && num.length <= 3 ? num : '($num)';
      final right = !den.contains(' ') && den.length <= 3 ? den : '($den)';
      return '$left/$right';
    });
  }
  out = out.replaceAllMapped(_kTexSqrtPattern, (m) {
    final inner = m.group(1)!.trim();
    return inner.length <= 2 ? '√$inner' : '√($inner)';
  });
  out = substituteMathSymbols(out);
  // Convert `^{...}` / `^x` and `_{...}` / `_x` to Unicode superscripts/subscripts when supported.
  out = out.replaceAllMapped(_kTexSupPattern, (m) {
    final body = m.group(1) ?? m.group(2) ?? '';
    final mapped = _toUnicodeScript(body, _kSupFrom, _kSupTo);
    return mapped ?? '^${m.group(1) != null ? '{$body}' : body}';
  });
  out = out.replaceAllMapped(_kTexSubPattern, (m) {
    final body = m.group(1) ?? m.group(2) ?? '';
    final mapped = _toUnicodeScript(body, _kSubFrom, _kSubTo);
    return mapped ?? '_${m.group(1) != null ? '{$body}' : body}';
  });
  return out
      .replaceAll('{', '')
      .replaceAll('}', '')
      .replaceAll(_kCollapseWsPattern, ' ')
      .trim();
}

String? _toUnicodeScript(String raw, String from, String to) {
  final buf = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final ch = raw[i];
    if (ch == ' ') continue;
    final idx = from.indexOf(ch);
    if (idx < 0) return null;
    buf.write(to[idx]);
  }
  return buf.isEmpty ? null : buf.toString();
}

const String _kSupFrom = '0123456789+-=()niabcdefghjklmoprstuvwxyz';
const String _kSupTo = '⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁿⁱᵃᵇᶜᵈᵉᶠᵍʰʲᵏˡᵐᵒᵖʳˢᵗᵘᵛʷˣʸᶻ';
const String _kSubFrom = '0123456789+-=()aehijklmnoprstuvx';
const String _kSubTo = '₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓ';
