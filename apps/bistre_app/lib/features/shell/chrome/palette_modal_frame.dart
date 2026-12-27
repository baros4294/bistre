import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'search_vector_glyphs.dart';

/// Shared top-aligned editorial command sheet used by `CommandPalette` and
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

  Widget _buildSearchRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final row = bistreRow([
      ListenableBuilder(
        listenable: Listenable.merge([queryController, queryFocus]),
        builder: (_, _) => SearchLensGlyph(
          active: queryController.text.isNotEmpty || queryFocus.hasFocus,
          size: 16,
          reduceMotionOverride: reduceMotionOverride,
        ),
      ),
      const SizedBox(width: 10),
      QuillInput(
        controller: queryController,
        focusNode: queryFocus,
        placeholder: placeholder,
        semanticsLabel: semanticsLabel,
        maxLines: 1,
        submitOnEnter: false,
        frameless: true,
        showFocusBorder: false,
        onSubmitted: onSubmitted,
        onChanged: onChanged,
      ).exp,
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: queryController,
        builder: (_, val, _) => val.text.isEmpty
            ? const SizedBox.shrink()
            : BistreIconButton(
                key: const ValueKey<String>('palette_clear_query'),
                iconBuilder: (c) => SearchClearGlyph(color: c),
                dimension: 26,
                semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                onPressed: () {
                  queryController.clear();
                  onChanged('');
                  queryFocus.requestFocus();
                },
              ),
      ),
      if (matchCounter case final counter?) ...[
        const SizedBox(width: 8),
        InkText.caption(
          counter,
          key: const ValueKey<String>('palette_match_counter'),
          color: theme.inkMuted,
          tabularFigures: true,
          textDirection: TextDirection.ltr,
          singleLine: true,
        ),
      ],
    ], max: true);
    return flushHeader
        ? ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 28),
            child: row,
          )
        : row;
  }

  Widget _buildSearchHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final row = _buildSearchRow(theme, l10n);
    if (flushHeader) {
      final wellColor = theme.reducedEffects
          ? theme.bgSurface
          : theme.recessedSurfaceOn(
              theme.bgElevated,
              lightDepth: 0.04,
              darkDepth: 0.24,
            );
      return ColoredBox(
        key: const ValueKey<String>('palette_search_well'),
        color: wellColor,
        child: BistreSpacing.xy(16, 11).pad(
          trailing == null
              ? row
              : bistreRow([
                  row.exp,
                  const SizedBox(width: 8),
                  trailing!,
                ], max: true),
        ),
      );
    }
    final searchBox = ListenableBuilder(
      listenable: queryFocus,
      builder: (context, child) {
        final focused = queryFocus.hasFocus;
        final soft = !theme.reducedEffects;
        final fill = soft
            ? theme.recessedSurfaceOn(
                theme.bgElevated,
                lightDepth: focused ? 0.03 : 0.045,
                darkDepth: focused ? 0.18 : 0.28,
              )
            : theme.bgElevated;
        final border = focused
            ? theme.accentBrass
            : (soft ? theme.borderHairline : theme.borderControl);
        return EaseDecoration(
          decoration: bistreBox(
            color: fill,
            radius: BistreRadius.card,
            borderColor: border,
            borderWidth: focused ? 1.5 : 1,
          ),
          child: child!,
        );
      },
      child: BistreSpacing.steb(12, 8, 8, 8).pad(row),
    );
    return BistreSpacing.steb(12, 12, 12, 10).pad(
      trailing == null
          ? searchBox
          : bistreRow([
              searchBox.exp,
              const SizedBox(width: 6),
              trailing!,
            ], max: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final showKeyHints =
        !isPhoneWidth(context) &&
        !isCompactHeight(context) &&
        MediaQuery.textScalerOf(context).scale(1.0) < 1.5;
    return FolioModalBackdrop(
      onDismiss: onDismiss,
      visible: visible,
      onExitComplete: onExitComplete,
      reduceMotionOverride: reduceMotionOverride,
      alignment: AlignmentDirectional.topCenter,
      scaleAlignment: Alignment.topCenter,
      child:
          BistreSpacing.steb(
            BistreSpacing.s16,
            topPadding,
            BistreSpacing.s16,
            BistreSpacing.s16,
          ).pad(
            Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: onKeyEvent,
              child: bistrePanel(
                null,
                radius: BistreRadius.sheet,
                boxShadow: paletteElevatedShadows(theme),
                child: ClipRRect(
                  borderRadius: BistreRadius.sheet,
                  child: FolioSurface(
                    tone: FolioTone.elevated,
                    padding: EdgeInsetsDirectional.zero,
                    borderRadius: BistreRadius.r16,
                    child: bistreColumn([
                      _buildSearchHeader(context, theme, l10n),
                      const FolioDivider(),
                      ...children,
                      if (showKeyHints) ...[
                        const FolioDivider(),
                        ColoredBox(
                          color: theme.reducedEffects
                              ? theme.bgSurface
                              : theme.recessedSurfaceOn(
                                  theme.bgElevated,
                                  lightDepth: 0.035,
                                  darkDepth: 0.22,
                                ),
                          child: BistreSpacing.xy(14, 8).pad(
                            bistreRow(
                              [
                                buildPaletteKeycaps(theme, '↑+↓'),
                                buildPaletteKeycaps(theme, 'Enter'),
                                const Spacer(),
                                buildPaletteKeycaps(theme, 'Esc'),
                              ],
                              spacing: 8,
                              max: true,
                            ),
                          ),
                        ),
                      ],
                    ]),
                  ),
                ),
              ).constrain(maxWidth: maxWidth, maxHeight: maxHeight),
            ),
          ),
    );
  }
}

/// GPU-composited VSYNC selection glide highlight + leading `accentWax` rubric
/// bar that tracks [activeKey] smoothly across dynamic-height rows.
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
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
  );
  late final Animation<double> _curve = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
  );

  double _fromTop = 0, _toTop = 0, _fromHeight = 0, _toHeight = 0;
  bool _hasRect = false;

  @override
  void initState() {
    super.initState();
    _scheduleSync();
  }

  @override
  void didUpdateWidget(covariant PaletteSelectionGlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleSync();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _scheduleSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncToActiveKey();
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
      _controller.stop();
      setState(() {
        _fromTop = _toTop = nextTop;
        _fromHeight = _toHeight = nextH;
        _hasRect = true;
      });
      _controller.value = 1.0;
      return;
    }
    if ((nextTop - _toTop).abs() < 0.5 && (nextH - _toHeight).abs() < 0.5) {
      return;
    }
    final t = _curve.value;
    _fromTop = _fromTop + (_toTop - _fromTop) * t;
    _fromHeight = _fromHeight + (_toHeight - _fromHeight) * t;
    _toTop = nextTop;
    _toHeight = nextH;
    _controller.forward(from: 0).ignore();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final flush = widget.flush;
    final fill = BistreHsv.blendOver(
      theme.accentWax.withValues(
        alpha: flush
            ? (theme.isDark ? 0.14 : 0.08)
            : (theme.isDark ? 0.16 : 0.09),
      ),
      theme.bgElevated,
    );
    final border = theme.reducedEffects
        ? theme.accentBrass
        : theme.accentWax.withValues(alpha: theme.isDark ? 0.28 : 0.20);
    final hcRule = BorderSide(color: theme.borderControl, width: 1);
    final boxDecoration = flush
        ? BoxDecoration(
            color: fill,
            border: theme.reducedEffects
                ? Border(top: hcRule, bottom: hcRule)
                : null,
          )
        : bistreBox(
            color: fill,
            radius: BistreRadius.card,
            borderColor: border,
            borderWidth: theme.reducedEffects ? 1.5 : 1,
          );
    return Stack(
      key: _stackKey,
      children: [
        if (_hasRect)
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _curve,
                  builder: (_, _) {
                    final t = _curve.value;
                    final y = _fromTop + (_toTop - _fromTop) * t;
                    final h = _fromHeight + (_toHeight - _fromHeight) * t;
                    return Align(
                      alignment: Alignment.topCenter,
                      child: Transform.translate(
                        offset: Offset(0, y),
                        child: SizedBox(
                          width: double.infinity,
                          height: h,
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: DecoratedBox(decoration: boxDecoration),
                              ),
                              PositionedDirectional(
                                start: flush ? 0 : 3,
                                top: flush ? 0 : 7,
                                bottom: flush ? 0 : 7,
                                width: widget.railWidth,
                                child: flush
                                    ? ColoredBox(
                                        color:
                                            widget.railColor ?? theme.accentWax,
                                      )
                                    : bistrePanel(
                                        widget.railColor ?? theme.accentWax,
                                        radius: BistreRadius.full,
                                      ),
                              ),
                            ],
                          ),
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

/// Shared selectable row/card tile used by `CommandPalette` and `GlobalSearchHitCard`.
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
    if (externalSelectionHighlight) {
      return EaseDecoration(
        decoration: flush
            ? BoxDecoration(
                color: !isSelected && hovered ? theme.hoverTint : restingFill,
              )
            : bistreBox(
                color: !isSelected && hovered ? theme.hoverTint : restingFill,
                radius: BistreRadius.card,
                borderColor: restingBorder,
              ),
        child: padding.pad(child),
      );
    }
    final hcRule = BorderSide(color: theme.borderControl, width: 1);
    final selectedFill = BistreHsv.blendOver(
      theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
      theme.bgElevated,
    );
    return Stack(
      children: [
        EaseDecoration(
          decoration: flush
              ? BoxDecoration(
                  color: isSelected
                      ? selectedFill
                      : (hovered ? theme.hoverTint : restingFill),
                  border: isSelected && theme.reducedEffects
                      ? Border(top: hcRule, bottom: hcRule)
                      : null,
                )
              : bistreBox(
                  color: isSelected
                      ? selectedFill
                      : (hovered ? theme.hoverTint : restingFill),
                  radius: BistreRadius.card,
                  borderColor: isSelected
                      ? (theme.reducedEffects
                            ? theme.accentBrass
                            : theme.accentWax.withValues(
                                alpha: theme.isDark ? 0.28 : 0.20,
                              ))
                      : (restingBorder ?? theme.accentWax.withValues(alpha: 0)),
                  borderWidth: isSelected && theme.reducedEffects ? 1.5 : 1,
                ),
          child: padding.pad(child),
        ),
        if (isSelected)
          PositionedDirectional(
            start: flush ? 0 : 3,
            top: flush ? 0 : 7,
            bottom: flush ? 0 : 7,
            width: kRubricMarkWidth,
            child: flush
                ? ColoredBox(color: theme.accentWax)
                : bistrePanel(theme.accentWax, radius: BistreRadius.full),
          ),
      ],
    );
  },
);

/// Shared controller, focus, scroll, and keyboard-selection lifecycle for
/// `CommandPalette` and `GlobalSearchModal`.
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
/// and `GlobalSearchModal`. Supports hierarchical `Escape` when [onClearQuery] is provided.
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
