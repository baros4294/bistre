import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../overlays/hover_hint.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_focus_ring.dart';
import 'bistre_interactive.dart';
import 'press_feedback.dart';

/// Unified recessed search input with constant `1 px` border (zero layout shift),
/// optional [flushHeader] palette-well mode, recessed inline clear affordance
/// visually distinct from modal close buttons, Escape clear, and optional
/// LTR-pinned tabular `matched / total` counter.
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
    this.wellKey,
    this.borderRadius,
    this.compact = false,
    this.canvasBase = true,
    this.flushHeader = false,
    this.recessedClear = true,
    this.showBottomDivider,
    this.showTrailingDivider = false,
    this.counterOutside = false,
    this.clearOnEscape = true,
    this.submitOnEnter,
    this.trailing,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final String? semanticsLabel, clearSemanticsLabel, counterText;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onClear, onSubmitted;
  final int? visibleCount, totalCount;
  final Key? inputKey, clearKey, counterKey, wellKey;
  final BorderRadius? borderRadius;
  final bool compact,
      canvasBase,
      flushHeader,
      recessedClear,
      showTrailingDivider,
      counterOutside,
      clearOnEscape;
  final bool? showBottomDivider, submitOnEnter;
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

  Widget _buildClearButton(BistreThemeData theme, String label) {
    if (!recessedClear) {
      return bistreCloseButton(
        label,
        _clear,
        key: clearKey,
        size: compact ? 11 : 12,
        dimension: compact ? 24 : 26,
      );
    }
    final dim = compact ? 18.0 : 20.0;
    return AdaptiveTapTarget(
      compact: true,
      child: HoverHint(
        message: label,
        child: SizedBox.square(
          dimension: dim,
          child: BistreInteractive(
            key: clearKey,
            onTap: _clear,
            semanticsLabel: label,
            showDefaultFocusRing: false,
            pressScale: 0.94,
            stateBuilder: (_, hovered, focused, pressed) {
              final base = theme.recessedSurfaceOn(
                theme.bgElevated,
                lightDepth: 0.08,
                darkDepth: 0.30,
              );
              final fill = hovered || pressed
                  ? oklchSurfaceState(
                      base,
                      theme,
                      hovered: hovered,
                      pressed: pressed,
                    )
                  : base;
              final border = focused
                  ? calibratedFocusRingColor(theme)
                  : (theme.reducedEffects ? theme.borderControl : null);
              return EaseDecoration(
                snap: pressed,
                decoration: BoxDecoration(
                  color: fill,
                  shape: BoxShape.circle,
                  border: border == null ? null : Border.all(color: border),
                  boxShadow: focused ? calibratedFocusRingShadows(theme) : null,
                ),
                child: BistreUiIcon.close
                    .glyph(
                      compact ? 9 : 10,
                      hovered || pressed ? theme.inkPrimary : theme.inkMuted,
                    )
                    .centered,
              );
            },
          ),
        ),
      ),
    );
  }

  Decoration _buildDecoration(BistreThemeData theme, bool focused) {
    if (flushHeader) {
      final fill = theme.reducedEffects
          ? theme.bgSurface
          : theme.recessedSurfaceOn(
              theme.bgElevated,
              lightDepth: 0.04,
              darkDepth: 0.24,
            );
      final bottomColor = focused
          ? (theme.reducedEffects
                ? theme.borderControl
                : theme.accentBrass.withValues(
                    alpha: theme.isDark ? 0.65 : 0.55,
                  ))
          : (showBottomDivider ?? true)
          ? (theme.reducedEffects ? theme.borderControl : theme.borderHairline)
          : theme.borderHairline.withValues(alpha: 0);
      return BoxDecoration(
        color: fill,
        border: Border(bottom: BorderSide(color: bottomColor)),
      );
    }
    final host = canvasBase ? theme.bgCanvas : theme.bgElevated;
    final fill = focused || theme.reducedEffects
        ? theme.bgElevated
        : theme.recessedSurfaceOn(host, lightDepth: 0.04);
    final border = focused
        ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
        : (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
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
    return bistreBox(
      color: fill,
      radius: borderRadius ?? BistreRadius.control,
      borderColor: border,
      boxShadow: focusShadow,
    );
  }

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
        final pad = flushHeader
            ? BistreSpacing.xy(16, 11)
            : BistreSpacing.xy(compact ? 8 : 10, compact ? 5 : 6);
        final iconSize = flushHeader ? 15.0 : (compact ? 12.0 : 14.0);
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
            key: wellKey,
            decoration: _buildDecoration(theme, focused),
            child: pad.pad(
              bistreRow([
                BistreUiIcon.search.glyph(
                  iconSize,
                  focused || (flushHeader && hasText)
                      ? theme.accentBrass
                      : theme.inkSecondary,
                ),
                SizedBox(width: flushHeader ? 10 : (compact ? 6 : 8)),
                QuillInput(
                  key: inputKey,
                  controller: controller,
                  focusNode: focusNode,
                  placeholder: placeholder,
                  semanticsLabel: effectiveLabel,
                  maxLines: 1,
                  submitOnEnter: submitOnEnter ?? (onSubmitted != null),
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
                  const SizedBox(width: 6),
                  _buildClearButton(theme, clearLabel),
                ],
                if (trailing case final extra?) ...[
                  if (showTrailingDivider) ...[
                    const SizedBox(width: 8),
                    const SizedBox(
                      height: 16,
                      child: FolioDivider(vertical: true),
                    ),
                    const SizedBox(width: 8),
                  ] else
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
