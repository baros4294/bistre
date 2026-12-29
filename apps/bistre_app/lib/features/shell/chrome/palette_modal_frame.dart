import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show CriticallyDampedMotionDriver;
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
        flushHeader ? search : BistreSpacing.steb(12, 12, 12, 10).pad(search),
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

/// GPU-composited VSYNC selection glide highlight that tracks [activeKey]
/// smoothly across dynamic-height rows.
class PaletteSelectionGlide extends StatefulWidget {
  const PaletteSelectionGlide({
    super.key,
    required this.activeKey,
    required this.reduceMotionOverride,
    required this.child,
    this.flush = false,
    this.railWidth = kRubricMarkWidth,
    this.railColor,
  });

  final GlobalKey? activeKey;
  final bool reduceMotionOverride;
  final Widget child;
  final bool flush;
  final double railWidth;
  final Color? railColor;

  @override
  State<PaletteSelectionGlide> createState() => _PaletteSelectionGlideState();
}

class _PaletteSelectionGlideState extends State<PaletteSelectionGlide>
    with SingleTickerProviderStateMixin {
  final GlobalKey _stackKey = GlobalKey();
  late final CriticallyDampedMotionDriver _motion =
      CriticallyDampedMotionDriver(
        vsync: this,
        initialValue: 1.0,
        openSpring: BistreMotion.hoverLiftSpring,
      );

  double _fromTop = 0, _toTop = 0, _fromHeight = 0, _toHeight = 0;
  bool _hasRect = false;

  @override
  void initState() {
    super.initState();
    _scheduleSync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_motion.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _fromTop = _toTop;
      _fromHeight = _toHeight;
      _motion.snapTo(1.0);
    }
  }

  @override
  void didUpdateWidget(covariant PaletteSelectionGlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleSync();
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  void _scheduleSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncToActiveKey();
    });
  }

  void _syncToActiveKey() {
    final stackBox = _stackKey.currentContext?.findRenderObject();
    final targetBox = widget.activeKey?.currentContext?.findRenderObject();
    if (stackBox is! RenderBox ||
        targetBox is! RenderBox ||
        !stackBox.attached ||
        !targetBox.attached ||
        !targetBox.hasSize) {
      if (_hasRect) setState(() => _hasRect = false);
      return;
    }
    final nextTop = targetBox.localToGlobal(Offset.zero, ancestor: stackBox).dy;
    final nextH = targetBox.size.height;
    if (!nextTop.isFinite || !nextH.isFinite || nextH <= 0) return;

    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!_hasRect || reduce) {
      _motion.snapTo(1.0);
      setState(() {
        _fromTop = _toTop = nextTop;
        _fromHeight = _toHeight = nextH;
        _hasRect = true;
      });
      return;
    }
    if ((nextTop - _toTop).abs() < 0.5 && (nextH - _toHeight).abs() < 0.5) {
      return;
    }
    final t = _motion.value;
    _fromTop = _fromTop + (_toTop - _fromTop) * t;
    _fromHeight = _fromHeight + (_toHeight - _fromHeight) * t;
    _toTop = nextTop;
    _toHeight = nextH;
    _motion.animateTo(1.0, reduced: false, from: 0.0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final boxDecoration = _paletteHighlightDecoration(
      theme,
      flush: widget.flush,
      railColor: widget.railColor,
    );
    final railTone = theme.reducedEffects
        ? theme.borderControl
        : BistreAccentOption.readableInk(
            widget.railColor ?? theme.accentWax,
            <Color>[boxDecoration.color ?? theme.bgElevated, theme.bgElevated],
            theme.inkPrimary,
          );
    final highlightChild = Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(decoration: boxDecoration),
        if (widget.railWidth > 0)
          PositionedDirectional(
            start: 0,
            top: 4,
            bottom: 4,
            width: widget.railWidth,
            child: DecoratedBox(
              key: const ValueKey<String>('palette_selection_rail'),
              decoration: BoxDecoration(
                color: railTone,
                borderRadius: BorderRadiusDirectional.horizontal(
                  end: Radius.circular(widget.railWidth),
                ),
              ),
            ),
          ),
      ],
    );
    return Stack(
      key: _stackKey,
      children: [
        if (_hasRect)
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _motion.animation,
                  child: highlightChild,
                  builder: (_, child) {
                    final t = _motion.value;
                    final y = _fromTop + (_toTop - _fromTop) * t;
                    final h = _fromHeight + (_toHeight - _fromHeight) * t;
                    return Align(
                      alignment: Alignment.topCenter,
                      child: Transform.translate(
                        offset: Offset(0, y),
                        child: SizedBox(
                          width: double.infinity,
                          height: h,
                          child: child,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        widget.child,
      ],
    );
  }
}

BoxDecoration _paletteHighlightDecoration(
  BistreThemeData theme, {
  required bool flush,
  Color? railColor,
}) {
  final rail = railColor ?? theme.accentWax;
  final fill = BistreHsv.blendOver(
    rail.withValues(
      alpha: flush
          ? (theme.isDark ? 0.17 : 0.10)
          : (theme.isDark ? 0.18 : 0.11),
    ),
    theme.bgElevated,
  );
  if (flush) {
    final hcRule = BorderSide(color: theme.borderControl, width: 1);
    return BoxDecoration(
      color: fill,
      border: theme.reducedEffects ? Border(top: hcRule, bottom: hcRule) : null,
    );
  }
  return bistreBox(
    color: fill,
    radius: BistreRadius.card,
    borderColor: theme.reducedEffects
        ? theme.accentBrass
        : rail.withValues(alpha: theme.isDark ? 0.28 : 0.20),
    borderWidth: theme.reducedEffects ? 1.5 : 1,
  );
}

/// Shared selectable row/card tile used by `CommandPalette`,
/// `ShortcutsOverlay`, and `GlobalSearchHitCard`.
Widget buildPaletteTile({
  Key? tileKey,
  required BistreThemeData theme,
  required String semanticsLabel,
  required bool isSelected,
  required VoidCallback onHoverEnter,
  required VoidCallback onTap,
  required EdgeInsetsGeometry padding,
  required Widget child,
  bool externalSelectionHighlight = false,
  bool flush = false,
  Color? restingFill,
  Color? restingBorder,
  Color? railColor,
}) => BistreInteractive(
  key: tileKey,
  semanticsLabel: semanticsLabel,
  selected: isSelected,
  insetFocusRing: flush,
  focusBorderRadius: flush ? 0 : BistreRadius.r10,
  onHoverChanged: (inside) {
    if (inside) onHoverEnter();
  },
  onTap: onTap,
  builder: (_, hovered, _) {
    final useSelectedBox = isSelected && !externalSelectionHighlight;
    final decoration = useSelectedBox
        ? _paletteHighlightDecoration(theme, flush: flush, railColor: railColor)
        : flush
        ? BoxDecoration(
            color: !isSelected && hovered ? theme.hoverTint : restingFill,
          )
        : bistreBox(
            color: !isSelected && hovered ? theme.hoverTint : restingFill,
            radius: BistreRadius.card,
            borderColor: restingBorder,
          );
    return EaseDecoration(decoration: decoration, child: padding.pad(child));
  },
);

/// Shared controller, focus, scroll, and keyboard-selection lifecycle for
/// `CommandPalette`, `ShortcutsOverlay`, and `GlobalSearchModal`.
mixin PaletteModalStateMixin<T extends StatefulWidget> on State<T> {
  String get initialPaletteQuery => '';
  bool get paletteReduceMotion;

  late final TextEditingController queryController = TextEditingController(
    text: initialPaletteQuery,
  );
  final FocusNode queryFocus = FocusNode();
  final ScrollController scrollCtrl = ScrollController();
  final Map<int, GlobalKey> itemKeys = {};
  final Map<int, GlobalKey> tileKeys = {};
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

  void selectAndReveal(int index) {
    setState(() => selectedIndex = index);
    BistreListboxScroll.revealKeyedItem(
      context,
      itemKeys[index],
      alignment: 0.5,
      alignmentPolicy: ScrollPositionAlignmentPolicy.explicit,
      reduceMotionOverride: paletteReduceMotion,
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
