import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'press_feedback.dart';

/// Unified recessed search input with constant `1 px` border (zero layout shift),
/// search icon, Escape clear, optional inline clear button, and optional LTR-pinned
/// tabular `matched / total` counter.
class BistreSearchField extends StatelessWidget {
  const BistreSearchField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    this.semanticsLabel,
    this.clearSemanticsLabel,
    this.onChanged,
    this.onClear,
    this.onSubmitted,
    this.visibleCount,
    this.totalCount,
    this.counterText,
    this.inputKey,
    this.clearKey,
    this.counterKey,
    this.compact = false,
    this.canvasBase = true,
    this.counterOutside = false,
    this.clearOnEscape = true,
    this.trailing,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final String? semanticsLabel, clearSemanticsLabel, counterText;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onClear, onSubmitted;
  final int? visibleCount, totalCount;
  final Key? inputKey, clearKey, counterKey;
  final bool compact, canvasBase, counterOutside, clearOnEscape;
  final Widget? trailing;

  String? _resolveCounter(String query) {
    if (counterText != null) return counterText;
    final total = totalCount;
    if (total == null || total <= 0) return null;
    if (query.isEmpty) return '$total';
    return visibleCount == null ? '$total' : '$visibleCount / $total';
  }

  void _clear() {
    if (onClear != null) {
      onClear!();
      return;
    }
    controller.clear();
    onChanged?.call('');
    if (focusNode.canRequestFocus) focusNode.requestFocus();
  }

  Widget _counterWidget(BistreThemeData theme, String label) => InkText.caption(
    label,
    key: counterKey,
    color: theme.inkMuted,
    tabularFigures: true,
    textDirection: TextDirection.ltr,
    singleLine: true,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = context
        .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
        ?.notifier;
    final clearLabel =
        clearSemanticsLabel ??
        l10n?.t(L10nKey.settingsClearSearch) ??
        'Clear search';
    final effectiveLabel = semanticsLabel ?? placeholder;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[controller, focusNode]),
      builder: (context, _) {
        final query = controller.text.trim();
        final focused = focusNode.hasFocus;
        final hasText = controller.text.isNotEmpty;
        final count = _resolveCounter(query);
        final host = canvasBase ? theme.bgCanvas : theme.bgElevated;
        final fill = focused || theme.reducedEffects
            ? theme.bgElevated
            : theme.recessedSurfaceOn(host, lightDepth: 0.04);
        final border = focused
            ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
            : (theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline);
        final focusShadow = focused
            ? <BoxShadow>[
                BoxShadow(
                  color:
                      (theme.reducedEffects
                              ? theme.borderControl
                              : theme.accentBrass)
                          .withValues(alpha: theme.isDark ? 0.30 : 0.22),
                  spreadRadius: 1.0,
                ),
              ]
            : null;
        final box = Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) {
            if (clearOnEscape &&
                hasText &&
                event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape &&
                !isImeComposing(controller.value)) {
              _clear();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: EaseDecoration(
            decoration: bistreBox(
              color: fill,
              radius: BistreRadius.control,
              borderColor: border,
              boxShadow: focusShadow,
            ),
            child: BistreSpacing.xy(compact ? 8 : 10, compact ? 5 : 6).pad(
              bistreRow([
                BistreUiIcon.search.glyph(
                  compact ? 12 : 14,
                  focused ? theme.accentBrass : theme.inkSecondary,
                ),
                SizedBox(width: compact ? 6 : 8),
                QuillInput(
                  key: inputKey,
                  controller: controller,
                  focusNode: focusNode,
                  placeholder: placeholder,
                  semanticsLabel: effectiveLabel,
                  maxLines: 1,
                  submitOnEnter: onSubmitted != null,
                  frameless: true,
                  showFocusBorder: false,
                  onChanged: onChanged,
                  onSubmitted: onSubmitted ?? () {},
                ).exp,
                if (count != null && !counterOutside) ...[
                  const SizedBox(width: 6),
                  _counterWidget(theme, count),
                ],
                if (hasText) ...[
                  const SizedBox(width: 4),
                  bistreCloseButton(
                    clearLabel,
                    _clear,
                    key: clearKey,
                    size: compact ? 11 : 12,
                    dimension: compact ? 24 : 26,
                  ),
                ],
                if (trailing case final extra?) ...[
                  const SizedBox(width: 4),
                  extra,
                ],
              ], max: true),
            ),
          ),
        );
        if (count == null || !counterOutside) return box;
        return bistreRow(
          [box.exp, _counterWidget(theme, count)],
          spacing: compact ? BistreSpacing.s8 : BistreSpacing.s12,
          max: true,
        );
      },
    );
  }
}
