import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineModelCatalogInfo;
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// All slider thinking levels in ascending order (stored keys parsed by `ReasoningEffort::parse`).
const List<(String, L10nKey)> kThinkingSliderStops = <(String, L10nKey)>[
  ('off', L10nKey.chatEffortOff),
  ('minimal', L10nKey.chatEffortMinimal),
  ('low', L10nKey.chatEffortLow),
  ('medium', L10nKey.chatEffortMedium),
  ('high', L10nKey.chatEffortHigh),
  ('xhigh', L10nKey.chatEffortExtra),
  ('max', L10nKey.chatEffortMax),
];

/// Normalizes legacy `'default'`, `'auto'`, and empty strings to `'adaptive'`.
String normalizeThinkingValue(String raw) {
  final clean = raw.trim();
  return const {'', 'default', 'auto', 'adaptive'}.contains(clean.toLowerCase())
      ? 'adaptive'
      : clean;
}

/// Human-readable label for a thinking setting: localized for Adaptive and built-in stops,
/// verbatim for custom effort names or token budgets.
String thinkingDisplayLabel(BistreLocalizationController l10n, String raw) {
  final norm = normalizeThinkingValue(raw);
  if (norm == 'adaptive') return l10n.t(L10nKey.chatEffortAdaptive);
  final lower = norm.toLowerCase();
  for (final stop in kThinkingSliderStops) {
    if (stop.$1 == lower) return l10n.t(stop.$2);
  }
  return norm;
}

/// True when [raw] is an explicit level or custom value (not Adaptive).
bool isExplicitThinkingValue(String raw) =>
    normalizeThinkingValue(raw) != 'adaptive';

/// True when [info] supports text reasoning (or when catalog metadata is unknown).
bool supportsThinkingForModel(EngineModelCatalogInfo? info) =>
    info == null || (info.writesText && info.reasoning != false);

/// Cleans a user-typed custom thinking level or numeric token budget (max 64 chars, no control chars).
String sanitizeCustomThinkingInput(String raw) {
  final buf = StringBuffer();
  for (final rune in raw.trim().runes) {
    if (rune < 0x20 || rune == 0x7f) continue;
    buf.writeCharCode(rune);
    if (buf.length >= 64) break;
  }
  return buf.toString().trim();
}

/// Shared thinking effort control (model selector popover and provider settings):
/// Adaptive toggle, slider over enabled fixed levels (`Off` to `Max`), and custom level/budget input.
class ThinkingEffortPicker extends StatefulWidget {
  const ThinkingEffortPicker({
    super.key,
    required this.value,
    required this.onChanged,
    this.reduceMotionOverride = false,
    this.disabledLevels = const {},
    this.compact = false,
  });

  final String value;
  final ValueChanged<String> onChanged;
  final bool reduceMotionOverride;

  /// Compact inline layout for the model selector popover.
  final bool compact;

  /// Slider stop keys hidden by the user in Settings > Default Models (`off` .. `max`).
  final Set<String> disabledLevels;

  @override
  State<ThinkingEffortPicker> createState() => _ThinkingEffortPickerState();
}

class _ThinkingEffortPickerState extends State<ThinkingEffortPicker> {
  final TextEditingController _customCtrl = TextEditingController();
  final FocusNode _customFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _syncCustomFieldFromValue(widget.value);
  }

  @override
  void didUpdateWidget(covariant ThinkingEffortPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value && !_customFocus.hasFocus) {
      _syncCustomFieldFromValue(widget.value);
    }
  }

  @override
  void dispose() {
    _customCtrl.dispose();
    _customFocus.dispose();
    super.dispose();
  }

  bool _isKnownPreset(String norm) =>
      norm == 'adaptive' ||
      kThinkingSliderStops.any((s) => s.$1 == norm.toLowerCase());

  void _syncCustomFieldFromValue(String raw) {
    if (isImeComposing(_customCtrl.value)) return;
    final norm = normalizeThinkingValue(raw);
    final nextText = _isKnownPreset(norm) ? '' : norm;
    if (_customCtrl.text != nextText) _customCtrl.text = nextText;
  }

  void _applyCustom() {
    final clean = sanitizeCustomThinkingInput(_customCtrl.text);
    widget.onChanged(clean.isEmpty ? 'adaptive' : clean);
  }

  Widget _buildCompactHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<(String, L10nKey)> levels,
    int at,
    bool isAdaptive,
  ) {
    final explicit = !isAdaptive;
    final isOff = normalizeThinkingValue(widget.value).toLowerCase() == 'off';
    final depthColor = explicit
        ? (isOff ? theme.inkMuted : theme.accentBrass)
        : theme.inkSecondary;
    return bistreRow(
      [
        bistreRow([
          InkText.caption(
            l10n.t(L10nKey.chatReasoningEffort),
            color: theme.inkSecondary,
            fontWeight: FontWeight.w600,
            singleLine: true,
          ).flexible,
          ThinkingDepthBars(
            value: widget.value,
            width: 15,
            height: 11,
            activeColor: depthColor,
            mutedColor: theme.inkMuted.withValues(
              alpha: theme.reducedEffects ? 0.55 : 0.34,
            ),
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
          if (explicit)
            InkText.caption(
              thinkingDisplayLabel(l10n, widget.value),
              color: isOff ? theme.inkMuted : theme.accentBrass,
              fontWeight: FontWeight.w600,
              singleLine: true,
            ).flexible,
        ], spacing: 6).exp,
        bistreWrap([
          InkChip(
            label: l10n.t(L10nKey.chatEffortAdaptive),
            tooltip: l10n.t(L10nKey.chatEffortAdaptiveHint),
            selected: isAdaptive,
            onSelected: () => widget.onChanged('adaptive'),
          ),
          if (levels.length == 1)
            InkChip(
              label: l10n.t(levels.single.$2),
              selected: at == 0,
              onSelected: () => widget.onChanged(levels.single.$1),
            ),
        ], spacing: 4),
      ],
      spacing: 8,
      max: true,
    );
  }

  Widget _buildSliderBlock(
    BistreLocalizationController l10n,
    List<(String, L10nKey)> levels,
    int at,
  ) => bistreColumn([
    BistreSlider(
      value: at < 0 ? (levels.length - 1) / 2 : at.toDouble(),
      min: 0,
      max: (levels.length - 1).toDouble(),
      unset: at < 0,
      valueLabel: at < 0
          ? thinkingDisplayLabel(l10n, widget.value)
          : l10n.t(levels[at].$2),
      reduceMotionOverride: widget.reduceMotionOverride,
      semanticsLabel: l10n.t(L10nKey.chatReasoningEffort),
      onChanged: (v) {
        final i = v.round().clamp(0, levels.length - 1);
        if (i != at) widget.onChanged(levels[i].$1);
      },
    ),
    bistreRow(
      [
        InkText.caption(
          l10n.t(L10nKey.chatThinkingFaster),
          singleLine: true,
        ).exp,
        InkText.caption(
          l10n.t(L10nKey.chatThinkingThorough),
          textAlign: TextAlign.end,
          singleLine: true,
        ).exp,
      ],
      spacing: 8,
      max: true,
    ),
  ]);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final norm = normalizeThinkingValue(widget.value);
    final lower = norm.toLowerCase();
    final levels = kThinkingSliderStops
        .where((s) => !widget.disabledLevels.contains(s.$1))
        .toList(growable: false);
    final at = levels.indexWhere((s) => s.$1 == lower);
    final isAdaptive = norm == 'adaptive';
    return bistreColumn([
      if (widget.compact)
        _buildCompactHeader(theme, l10n, levels, at, isAdaptive)
      else
        bistreWrap([
          InkChip(
            label: l10n.t(L10nKey.chatEffortAdaptive),
            tooltip: l10n.t(L10nKey.chatEffortAdaptiveHint),
            selected: isAdaptive,
            onSelected: () => widget.onChanged('adaptive'),
          ),
          if (levels.length == 1)
            InkChip(
              label: l10n.t(levels.single.$2),
              selected: at == 0,
              onSelected: () => widget.onChanged(levels.single.$1),
            ),
        ], spacing: 6),
      if (levels.length > 1) ...[
        SizedBox(height: widget.compact ? BistreSpacing.s4 : BistreSpacing.s8),
        _buildSliderBlock(l10n, levels, at),
      ],
      SizedBox(height: widget.compact ? BistreSpacing.s8 : BistreSpacing.s12),
      if (!widget.compact) ...[
        InkText.caption(l10n.t(L10nKey.chatThinkingCustomLabel)),
        const SizedBox(height: BistreSpacing.s4),
      ],
      bistreRow(
        [
          QuillInput(
            controller: _customCtrl,
            focusNode: _customFocus,
            placeholder: l10n.t(L10nKey.chatThinkingCustomPlaceholder),
            semanticsLabel: l10n.t(L10nKey.chatThinkingCustomPlaceholder),
            maxLines: 1,
            compact: true,
            onSubmitted: _applyCustom,
          ).exp,
          EngravedButton(
            label: l10n.t(L10nKey.chatThinkingCustomApply),
            compact: true,
            onPressed: _applyCustom,
          ),
        ],
        spacing: BistreSpacing.s8,
        max: true,
      ),
    ]);
  }
}

/// Target normalized heights `[0..1]` for the 4 tiered micro-bars representing reasoning depth.
List<double> _thinkingDepthLevels(String raw) {
  final norm = normalizeThinkingValue(raw).toLowerCase();
  return switch (norm) {
    'off' => const <double>[0.18, 0.18, 0.18, 0.18],
    'minimal' || 'low' => const <double>[0.45, 0.20, 0.20, 0.20],
    'medium' => const <double>[0.45, 0.70, 0.20, 0.20],
    'high' => const <double>[0.45, 0.70, 0.88, 0.20],
    'adaptive' => const <double>[0.42, 0.78, 0.56, 0.86],
    _ => const <double>[0.45, 0.70, 0.88, 1.0],
  };
}

/// Number of lit bars for a normalized thinking level (`-1` signals Adaptive balanced mode).
int _thinkingLitCount(String raw) {
  final norm = normalizeThinkingValue(raw).toLowerCase();
  return switch (norm) {
    'off' => 0,
    'minimal' || 'low' => 1,
    'medium' => 2,
    'high' => 3,
    'adaptive' => -1,
    _ => 4,
  };
}

/// GPU-composited VSYNC micro-bar depth indicator for active thinking effort (zero `saveLayer`).
class ThinkingDepthBars extends StatefulWidget {
  const ThinkingDepthBars({
    super.key,
    required this.value,
    required this.activeColor,
    required this.mutedColor,
    required this.reduceMotionOverride,
    this.width = 18.0,
    this.height = 13.0,
  });

  final String value;
  final Color activeColor, mutedColor;
  final bool reduceMotionOverride;
  final double width, height;

  @override
  State<ThinkingDepthBars> createState() => _ThinkingDepthBarsState();
}

class _ThinkingDepthBarsState extends State<ThinkingDepthBars>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: BistreMotion.arriving,
    value: 1.0,
  );
  late List<double> _from = _thinkingDepthLevels(widget.value);
  late List<double> _to = _from;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_anim.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _from = _to;
      _anim
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant ThinkingDepthBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (normalizeThinkingValue(oldWidget.value) ==
        normalizeThinkingValue(widget.value)) {
      return;
    }
    final next = _thinkingDepthLevels(widget.value);
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _from = _to = next;
      _anim.value = 1.0;
      return;
    }
    final t = BistreMotion.easeOut.transform(_anim.value);
    _from = <double>[
      for (var i = 0; i < 4; i++) _from[i] + (_to[i] - _from[i]) * t,
    ];
    _to = next;
    _anim
      ..value = 0.0
      ..forward().ignore();
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale = iconScaleOf(context);
    final lit = _thinkingLitCount(widget.value);
    return RepaintBoundary(
      child: CustomPaint(
        size: Size(widget.width * scale, widget.height * scale),
        painter: _ThinkingDepthBarsPainter(
          animation: _anim,
          from: _from,
          to: _to,
          litCount: lit,
          activeColor: widget.activeColor,
          mutedColor: widget.mutedColor,
        ),
      ),
    );
  }
}

class _ThinkingDepthBarsPainter extends CustomPainter {
  _ThinkingDepthBarsPainter({
    required this.animation,
    required this.from,
    required this.to,
    required this.litCount,
    required this.activeColor,
    required this.mutedColor,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final List<double> from, to;
  final int litCount;
  final Color activeColor, mutedColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.width.isFinite || !size.height.isFinite) return;
    final t = BistreMotion.easeOut.transform(animation.value);
    const barCount = 4;
    final gap = size.width * 0.14;
    final barW = (size.width - gap * (barCount - 1)) / barCount;
    final radius = Radius.circular(barW / 2);
    final activePaint = Paint()..color = activeColor;
    final mutedPaint = Paint()..color = mutedColor;

    for (var i = 0; i < barCount; i++) {
      final level = (from[i] + (to[i] - from[i]) * t).clamp(0.16, 1.0);
      final h = size.height * level;
      final x = i * (barW + gap);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, size.height - h, barW, h),
        radius,
      );
      final isLit = litCount < 0 ? (i == 1 || i == 3) : i < litCount;
      canvas.drawRRect(rect, isLit ? activePaint : mutedPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ThinkingDepthBarsPainter old) =>
      old.litCount != litCount ||
      old.activeColor != activeColor ||
      old.mutedColor != mutedColor ||
      old.to != to;
}
