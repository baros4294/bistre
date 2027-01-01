import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import 'palette_chrome_parts.dart';

export 'palette_chrome_parts.dart';

/// Shared top-aligned command sheet used by `CommandPalette` and
/// `GlobalSearchModal`.
class PaletteModalFrame extends StatelessWidget {
  const PaletteModalFrame({
    super.key,
    required this.onDismiss,
    required this.reduceMotionOverride,
    required this.onKeyEvent,
    required this.topPadding,
    required this.maxWidth,
    required this.maxHeight,
    required this.queryController,
    required this.queryFocus,
    required this.placeholder,
    required this.semanticsLabel,
    required this.onSubmitted,
    required this.onChanged,
    this.trailing,
    this.matchCounter,
    this.flushHeader = false,
    this.visible = true,
    this.onExitComplete,
    required this.children,
  });

  final VoidCallback onDismiss, onSubmitted;
  final VoidCallback? onExitComplete;
  final bool reduceMotionOverride, visible, flushHeader;
  final FocusOnKeyEventCallback onKeyEvent;
  final double topPadding, maxWidth, maxHeight;
  final TextEditingController queryController;
  final FocusNode queryFocus;
  final String placeholder, semanticsLabel;
  final String? matchCounter;
  final ValueChanged<String> onChanged;
  final Widget? trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final showKeyHints =
        !isPhoneWidth(context) &&
        !isCompactHeight(context) &&
        MediaQuery.textScalerOf(context).scale(1.0) < 1.5;
    final search = PaletteSearchInput(
      controller: queryController,
      focusNode: queryFocus,
      placeholder: placeholder,
      semanticsLabel: semanticsLabel,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      reduceMotionOverride: reduceMotionOverride,
      matchCounter: matchCounter,
      trailing: trailing,
      flush: flushHeader,
      borderRadius: BistreRadius.card,
    );
    final headerBg = theme.reducedEffects
        ? theme.bgSurface
        : folioRecessedFill(theme, host: theme.bgElevated);
    return PaletteModalShell(
      onDismiss: onDismiss,
      visible: visible,
      onExitComplete: onExitComplete,
      reduceMotionOverride: reduceMotionOverride,
      onKeyEvent: onKeyEvent,
      alignment: AlignmentDirectional.topCenter,
      scaleAlignment: Alignment.topCenter,
      padding: BistreSpacing.steb(
        BistreSpacing.s16,
        topPadding,
        BistreSpacing.s16,
        BistreSpacing.s16,
      ),
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      child: bistreColumn([
        ColoredBox(
          color: headerBg,
          child: flushHeader
              ? search
              : BistreSpacing.steb(12, 12, 12, 10).pad(search),
        ),
        const FolioDivider(),
        ...children,
        if (showKeyHints) ...[
          const FolioDivider(),
          PaletteKeyHintFooter(
            leadingCombos: const <String>['↑+↓', 'Enter'],
            trailingCombo: 'Esc',
            reduceMotionOverride: reduceMotionOverride,
            horizontalPadding: 14,
          ),
        ],
      ]),
    );
  }
}

BoxDecoration _paletteHighlightDecoration(
  BistreThemeData theme, {
  required bool flush,
}) {
  final fill = theme.activeSelectionFill(theme.bgElevated);
  if (flush) {
    final hcRule = BorderSide(color: theme.borderControl, width: 1);
    return BoxDecoration(
      color: fill,
      border: theme.reducedEffects ? Border(top: hcRule, bottom: hcRule) : null,
    );
  }
  return folioActiveCardDecoration(
    theme,
    radius: BistreRadius.control,
    fill: fill,
  );
}

/// Shared selectable row/card tile used by `CommandPalette`,
/// `ShortcutsOverlay`, and `GlobalSearchHitCard` with lifted tonal highlight
/// and inset vertical brushed-bronze bookmark bar.
Widget buildPaletteTile({
  Key? tileKey,
  required BistreThemeData theme,
  required String semanticsLabel,
  required bool isSelected,
  required VoidCallback onHoverEnter,
  required VoidCallback onTap,
  required EdgeInsetsGeometry padding,
  required Widget child,
  bool flush = false,
  Color? restingFill,
  Color? restingBorder,
}) => BistreInteractive(
  key: tileKey,
  semanticsLabel: semanticsLabel,
  selected: isSelected,
  insetFocusRing: flush,
  focusBorderRadius: flush ? 0 : BistreRadius.r8,
  onHoverChanged: (inside) {
    if (inside) onHoverEnter();
  },
  onTap: onTap,
  builder: (_, hovered, _) {
    final decoration = isSelected
        ? _paletteHighlightDecoration(theme, flush: flush)
        : flush
        ? BoxDecoration(color: hovered ? theme.hoverTint : restingFill)
        : bistreBox(
            color: hovered ? theme.hoverTint : restingFill,
            radius: BistreRadius.control,
            borderColor: restingBorder,
          );
    return EaseDecoration(
      decoration: decoration,
      child: folioBookmarkedChild(
        theme,
        active: isSelected,
        start: flush ? 4 : 3,
        child: padding.pad(child),
      ),
    );
  },
);

/// Shared controller, focus, scroll, and keyboard-selection lifecycle for
/// virtualized `CommandPalette`, `ShortcutsOverlay`, and `GlobalSearchModal`.
mixin PaletteModalStateMixin<T extends StatefulWidget> on State<T> {
  String get initialPaletteQuery => '';
  bool get paletteReduceMotion;

  late final TextEditingController queryController = TextEditingController(
    text: initialPaletteQuery,
  );
  final FocusNode queryFocus = FocusNode();
  final ScrollController scrollCtrl = ScrollController();
  int selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) queryFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    queryController.dispose();
    queryFocus.dispose();
    scrollCtrl.dispose();
    super.dispose();
  }

  void selectAndRevealIndex(int index, {required int totalCount}) {
    setState(() => selectedIndex = index);
    if (totalCount <= 0) return;
    BistreListboxScroll.revealScrollIndex(
      context,
      scrollCtrl,
      index: index,
      itemCount: totalCount,
    );
  }
}

/// Shared keyboard navigation handler for `CommandPalette`, `ShortcutsOverlay`,
/// and `GlobalSearchModal`. Supports hierarchical `Escape` when [onClearQuery]
/// is provided.
KeyEventResult handlePaletteKeyEvent({
  required KeyEvent event,
  required TextEditingValue editingValue,
  required int itemCount,
  required int selectedIndex,
  required ValueChanged<int> onSelect,
  required VoidCallback onActivate,
  VoidCallback? onClearQuery,
}) {
  if (event is! KeyDownEvent || isImeComposing(editingValue)) {
    return KeyEventResult.ignored;
  }
  if (event.logicalKey == LogicalKeyboardKey.escape &&
      editingValue.text.isNotEmpty &&
      onClearQuery != null) {
    onClearQuery();
    return KeyEventResult.handled;
  }
  final next = BistreListboxStep.nextIndex(
    event,
    currentIndex: selectedIndex,
    itemCount: itemCount,
    composingValue: editingValue,
  );
  if (next != null) {
    onSelect(next);
    return KeyEventResult.handled;
  }
  if ((event.logicalKey == LogicalKeyboardKey.enter ||
          event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
      itemCount > 0) {
    onActivate();
    return KeyEventResult.handled;
  }
  return KeyEventResult.ignored;
}
