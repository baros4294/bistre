import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_phone_controls.dart';

/// `kv_meta` key storing user-disabled thinking slider levels as a JSON string array.
const String kDisabledThinkingLevelsKvKey = 'settings.disabled_thinking_levels';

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
  if (clean.isEmpty ||
      clean.toLowerCase() == 'default' ||
      clean.toLowerCase() == 'auto' ||
      clean.toLowerCase() == 'adaptive') {
    return 'adaptive';
  }
  return clean;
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

/// The one Thinking control (composer, chat inspector, provider settings): Adaptive chip,
/// slider over enabled fixed levels (`Off` to `Max`), and an inline custom level/budget input.
class ThinkingEffortPicker extends StatefulWidget {
  const ThinkingEffortPicker({
    super.key,
    required this.value,
    required this.onChanged,
    this.reduceMotionOverride = false,
    this.disabledLevels = const <String>{},
  });

  final String value;
  final ValueChanged<String> onChanged;
  final bool reduceMotionOverride;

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

  bool _isKnownPreset(String norm) {
    if (norm == 'adaptive') return true;
    final lower = norm.toLowerCase();
    return kThinkingSliderStops.any((s) => s.$1 == lower);
  }

  void _syncCustomFieldFromValue(String raw) {
    if (_customCtrl.value.composing.isValid) return;
    final norm = normalizeThinkingValue(raw);
    final nextText = _isKnownPreset(norm) ? '' : norm;
    if (_customCtrl.text != nextText) {
      _customCtrl.text = nextText;
    }
  }

  void _applyCustom() {
    final clean = sanitizeCustomThinkingInput(_customCtrl.text);
    widget.onChanged(clean.isEmpty ? 'adaptive' : clean);
  }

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
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            InkChip(
              label: l10n.t(L10nKey.chatEffortAdaptive),
              selected: isAdaptive,
              onSelected: () => widget.onChanged('adaptive'),
            ),
            if (levels.length == 1)
              InkChip(
                label: l10n.t(levels.single.$2),
                selected: at == 0,
                onSelected: () => widget.onChanged(levels.single.$1),
              ),
          ],
        ),
        if (levels.length > 1) ...[
          const SizedBox(height: BistreSpacing.s8),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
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
              Row(
                children: [
                  Expanded(
                    child: InkText(
                      l10n.t(L10nKey.chatThinkingFaster),
                      role: InkTextRole.captionMeta,
                      color: at < 0
                          ? theme.inkMuted.withValues(alpha: 0.55)
                          : theme.inkMuted,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InkText(
                      l10n.t(L10nKey.chatThinkingThorough),
                      role: InkTextRole.captionMeta,
                      color: at < 0
                          ? theme.inkMuted.withValues(alpha: 0.55)
                          : theme.inkMuted,
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
        const SizedBox(height: BistreSpacing.s12),
        InkText(
          l10n.t(L10nKey.chatThinkingCustomLabel),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
        const SizedBox(height: BistreSpacing.s4),
        Row(
          children: [
            Expanded(
              child: QuillInput(
                controller: _customCtrl,
                focusNode: _customFocus,
                placeholder: l10n.t(L10nKey.chatThinkingCustomPlaceholder),
                maxLines: 1,
                compact: true,
                onSubmitted: _applyCustom,
              ),
            ),
            const SizedBox(width: BistreSpacing.s8),
            EngravedButton(
              label: l10n.t(L10nKey.chatThinkingCustomApply),
              compact: true,
              onPressed: _applyCustom,
            ),
          ],
        ),
      ],
    );
  }
}

/// Composer chip `Thinking: Adaptive` that opens a [ThinkingEffortPicker] above itself.
class ThinkingControl extends StatefulWidget {
  const ThinkingControl({
    super.key,
    required this.value,
    required this.onChanged,
    this.reduceMotionOverride = false,
    this.compact = false,
    this.disabledLevels = const <String>{},
  });

  /// Slider stop keys disabled by the user in Settings > Default Models.
  final Set<String> disabledLevels;

  /// Narrow windows and large text show only the icon and the level; screen readers
  /// and the hover hint still get the full `Thinking: <level>`.
  final bool compact;
  final String value;
  final ValueChanged<String> onChanged;
  final bool reduceMotionOverride;

  @override
  State<ThinkingControl> createState() => _ThinkingControlState();
}

class _ThinkingControlState extends State<ThinkingControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final level = thinkingDisplayLabel(l10n, widget.value);
    final full = l10n.t(L10nKey.chatThinkingChip, <String, Object?>{
      'level': level,
    });
    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildPopover,
      child: CompositedTransformTarget(
        link: _link,
        child: _chip(theme, l10n, level, full),
      ),
    );
  }

  Widget _chip(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String level,
    String full,
  ) {
    final active = isExplicitThinkingValue(widget.value);
    return ComposerGhostChip(
      label: widget.compact ? level : full,
      semanticsLabel: widget.compact ? full : l10n.t(L10nKey.chatThinkingHint),
      active: active,
      leading: BistreIcon(
        BistreUiIcon.think,
        size: 14,
        color: active ? theme.accentBrass : theme.inkSecondary,
      ),
      onPressed: () {
        if (_popover.isShowing) {
          _hidePopover();
        } else {
          _popover.show();
          AnchoredPopoverRegistry.register(_hidePopover);
        }
      },
    );
  }

  void _hidePopover() {
    AnchoredPopoverRegistry.unregister(_hidePopover);
    _popover.hide();
  }

  @override
  void dispose() {
    AnchoredPopoverRegistry.unregister(_hidePopover);
    super.dispose();
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dir = Directionality.of(context);
    final width = PopoverPlacement.popoverWidthFor(context, 332);
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: width,
      alignStart: true,
    );
    final isPhone = isPhoneWidth(context);
    final vertical = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferredMaxHeight: 340,
      minAboveBeforeFlip: 280,
    );
    final label = thinkingDisplayLabel(l10n, widget.value);
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _hidePopover,
            child: isPhone
                ? ColoredBox(color: theme.scrim.withValues(alpha: 0.45))
                : const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.bottomStart
                      : AlignmentDirectional.topStart)
                  .resolve(dir),
          followerAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.topStart
                      : AlignmentDirectional.bottomStart)
                  .resolve(dir),
          offset: Offset(shift, vertical.openBelow ? 8 : -8),
          child: FolioFadeSlide(
            beginOffset: Offset(0, vertical.openBelow ? -0.06 : 0.06),
            fade: false,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: width,
                maxWidth: width,
                maxHeight: vertical.maxHeight,
              ),
              child: FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 14, 12),
                borderRadius: 12,
                boxShadow: theme.floatingShadow,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: InkText(
                              l10n.t(L10nKey.chatReasoningEffort),
                              role: InkTextRole.labelStrong,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: InkText(
                              label,
                              role: InkTextRole.captionMeta,
                              color: isExplicitThinkingValue(widget.value)
                                  ? theme.accentBrass
                                  : theme.inkMuted,
                              textAlign: TextAlign.end,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: BistreSpacing.s8),
                      ThinkingEffortPicker(
                        value: widget.value,
                        onChanged: widget.onChanged,
                        reduceMotionOverride: widget.reduceMotionOverride,
                        disabledLevels: widget.disabledLevels,
                      ),
                      const SizedBox(height: BistreSpacing.s8),
                      InkText(
                        l10n.t(L10nKey.chatThinkingHint),
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
