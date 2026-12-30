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
String sanitizeCustomThinkingInput(String raw) => String.fromCharCodes(
  raw.trim().runes.where((r) => r >= 0x20 && r != 0x7f).take(64),
).trim();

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
  final bool reduceMotionOverride, compact;
  final Set<String> disabledLevels;

  @override
  State<ThinkingEffortPicker> createState() => _ThinkingEffortPickerState();
}

class _ThinkingEffortPickerState extends State<ThinkingEffortPicker> {
  final _customCtrl = TextEditingController();
  final _customFocus = FocusNode();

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

  void _syncCustomFieldFromValue(String raw) {
    if (isImeComposing(_customCtrl.value)) return;
    final norm = normalizeThinkingValue(raw);
    final isPreset =
        norm == 'adaptive' ||
        kThinkingSliderStops.any((s) => s.$1 == norm.toLowerCase());
    final nextText = isPreset ? '' : norm;
    if (_customCtrl.text != nextText) _customCtrl.text = nextText;
  }

  void _applyCustom() {
    final clean = sanitizeCustomThinkingInput(_customCtrl.text);
    widget.onChanged(clean.isEmpty ? 'adaptive' : clean);
  }

  Widget _buildAdaptiveChips(
    BistreLocalizationController l10n,
    List<(String, L10nKey)> levels,
    int at,
    bool isAdaptive, {
    required double spacing,
  }) => bistreWrap([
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
  ], spacing: spacing);

  Widget _buildCompactHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<(String, L10nKey)> levels,
    int at,
    bool isAdaptive,
  ) {
    final explicit = !isAdaptive;
    final isOff = normalizeThinkingValue(widget.value).toLowerCase() == 'off';
    final titleStrip = bistreRow([
      InkText.caption(
        l10n.t(L10nKey.chatReasoningEffort),
        color: theme.inkSecondary,
        fontWeight: FontWeight.w600,
        singleLine: true,
      ).flexible,
      if (explicit)
        InkText.caption(
          thinkingDisplayLabel(l10n, widget.value),
          color: isOff ? theme.inkMuted : theme.accentBrass,
          fontWeight: FontWeight.w600,
          singleLine: true,
        ).flexible,
    ], spacing: 6);
    final chips = _buildAdaptiveChips(l10n, levels, at, isAdaptive, spacing: 4);
    if (textScaleOf(context) >= 1.5) {
      return SizedBox(
        width: double.infinity,
        child: bistreWrap(
          [titleStrip, chips],
          spacing: 8,
          runSpacing: 4,
          alignment: WrapAlignment.spaceBetween,
          center: true,
        ),
      );
    }
    return bistreRow([titleStrip.exp, chips], spacing: 8, max: true);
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
        _buildCompactHeader(context, theme, l10n, levels, at, isAdaptive)
      else
        _buildAdaptiveChips(l10n, levels, at, isAdaptive, spacing: 6),
      if (levels.length > 1) ...[
        SizedBox(height: widget.compact ? BistreSpacing.s4 : BistreSpacing.s8),
        _buildSliderBlock(l10n, levels, at),
      ],
      SizedBox(height: widget.compact ? 6.0 : BistreSpacing.s12),
      if (!widget.compact) ...[
        InkText.caption(l10n.t(L10nKey.chatThinkingCustomLabel)),
        const SizedBox(height: BistreSpacing.s4),
      ],
      bistreRow(
        [
          QuillInput(
            key: const ValueKey('thinking_custom_input'),
            controller: _customCtrl,
            focusNode: _customFocus,
            placeholder: l10n.t(L10nKey.chatThinkingCustomPlaceholder),
            semanticsLabel: l10n.t(L10nKey.chatThinkingCustomPlaceholder),
            maxLines: 1,
            compact: true,
            onSubmitted: _applyCustom,
          ).exp,
          EngravedButton(
            key: const ValueKey('thinking_custom_apply'),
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
