import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'branch_compare_pane.dart' show formatBranchMeta;
import 'content_direction.dart';

/// Anchored popover hosting [BranchNavigatorLedger] for fork navigation.
class BranchNavigatorPopover extends StatelessWidget {
  const BranchNavigatorPopover({
    super.key,
    required this.link,
    required this.anchorContext,
    required this.siblings,
    required this.activeIndex,
    required this.onSelectBranch,
    required this.onDismiss,
    this.onCompareWith,
    this.reduceMotionOverride = false,
  });

  final LayerLink link;
  final BuildContext anchorContext;
  final List<BranchSiblingSummary> siblings;
  final int activeIndex;
  final ValueChanged<int> onSelectBranch;
  final ValueChanged<int>? onCompareWith;
  final VoidCallback onDismiss;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) => BistreAnchoredPopover(
    link: link,
    anchorContext: anchorContext,
    preferredWidth: 360,
    minWidth: 260,
    preferredMaxHeight: 420,
    alignStart: false,
    preferBelow: true,
    onDismiss: onDismiss,
    reduceMotionOverride: reduceMotionOverride,
    padding: EdgeInsetsDirectional.zero,
    child: BranchNavigatorLedger(
      siblings: siblings,
      activeIndex: activeIndex,
      framed: false,
      onSelectBranch: (idx) {
        onDismiss();
        onSelectBranch(idx);
      },
      onCompareWith: onCompareWith == null
          ? null
          : (idx) {
              onDismiss();
              onCompareWith!(idx);
            },
      onClose: onDismiss,
      reduceMotionOverride: reduceMotionOverride,
    ),
  );
}

/// Unlimited-item vertical searchable branch tree ledger backed by [FuzzySearchIndex].
class BranchNavigatorLedger extends StatefulWidget {
  const BranchNavigatorLedger({
    super.key,
    required this.siblings,
    required this.activeIndex,
    required this.onSelectBranch,
    this.onCompareWith,
    this.onClose,
    this.reduceMotionOverride = false,
    this.framed = true,
  });

  final List<BranchSiblingSummary> siblings;
  final int activeIndex;
  final ValueChanged<int> onSelectBranch;
  final ValueChanged<int>? onCompareWith;
  final VoidCallback? onClose;
  final bool reduceMotionOverride;
  final bool framed;

  @override
  State<BranchNavigatorLedger> createState() => _BranchNavigatorLedgerState();
}

class _BranchNavigatorLedgerState extends State<BranchNavigatorLedger> {
  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  final ScrollController _scroll = ScrollController();
  late FuzzySearchIndex<BranchSiblingSummary> _index;
  String _lastLocale = '';
  int _selectedRow = 0;

  @override
  void initState() {
    super.initState();
    _selectedRow = widget.activeIndex.clamp(
      0,
      widget.siblings.isEmpty ? 0 : widget.siblings.length - 1,
    );
    _index = _buildIndex(null);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final l10n = BistreLocalizations.of(context);
    if (_lastLocale != l10n.activeLocale) {
      _lastLocale = l10n.activeLocale;
      _index = _buildIndex(l10n);
    }
  }

  @override
  void didUpdateWidget(covariant BranchNavigatorLedger oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.siblings, widget.siblings)) {
      _index = _buildIndex(BistreLocalizations.of(context));
    }
  }

  FuzzySearchIndex<BranchSiblingSummary> _buildIndex(
    BistreLocalizationController? l10n,
  ) => FuzzySearchIndex<BranchSiblingSummary>(
    widget.siblings,
    fieldsOf: (s) {
      final branchNum = l10n == null
          ? 'Branch ${s.index + 1}'
          : l10n.t(L10nKey.chatBranchCompareSibling, {'index': s.index + 1});
      final timeLabel = s.createdAtMs > 0 && l10n != null
          ? l10n.formatClockTime(
              DateTime.fromMillisecondsSinceEpoch(s.createdAtMs),
            )
          : '';
      return <String>[branchNum, s.modelId, s.preview, timeLabel];
    },
  );

  @override
  void dispose() {
    _queryCtrl.dispose();
    _queryFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(
    List<BranchSiblingSummary> matches,
    KeyEvent event,
  ) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      widget.onClose?.call();
      return KeyEventResult.handled;
    }
    if (matches.isEmpty || isImeComposing(_queryCtrl.value)) {
      return KeyEventResult.ignored;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _selectedRow,
      itemCount: matches.length,
    );
    if (next != null) {
      setState(() => _selectedRow = next);
      BistreListboxScroll.revealScrollIndex(
        context,
        _scroll,
        index: next,
        itemCount: matches.length,
        itemExtent: 58,
        reduceMotionOverride: widget.reduceMotionOverride,
      );
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.enter) {
      widget.onSelectBranch(matches[_selectedRow].index);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final matches = _index.search(_queryCtrl.text);
    _selectedRow = matches.isEmpty
        ? 0
        : _selectedRow.clamp(0, matches.length - 1);
    final hc = theme.reducedEffects;
    final headerBg = hc
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.035,
            darkDepth: 0.28,
          );
    final ruleColor = hc ? theme.borderControl : theme.borderHairline;
    final counter = l10n.t(L10nKey.chatBranchIndicator, {
      'current': (widget.activeIndex + 1).clamp(1, widget.siblings.length),
      'total': widget.siblings.length,
    });

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, e) => _handleKey(matches, e),
      child: DecoratedBox(
        key: const ValueKey<String>('branch_navigator_ledger'),
        decoration: BoxDecoration(
          color: theme.bgElevated,
          border: widget.framed ? Border.all(color: ruleColor) : null,
          borderRadius: BistreRadius.surface,
        ),
        child: ClipRRect(
          borderRadius: BistreRadius.surface,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(theme, l10n, headerBg, ruleColor, counter),
              _buildSearchWell(theme, l10n, ruleColor, matches),
              Flexible(
                child: matches.isEmpty
                    ? BistreLiveStatus.text(
                        l10n.t(L10nKey.commonNoMatches),
                        color: theme.inkMuted,
                        padding: const EdgeInsetsDirectional.all(14),
                      )
                    : ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: (matches.length * 60.0).clamp(60.0, 300.0),
                        ),
                        child: ScrollEdgeFade(
                          fadeColor: theme.bgElevated,
                          child: ListView.builder(
                            key: const ValueKey<String>(
                              'branch_navigator_list',
                            ),
                            controller: _scroll,
                            itemCount: matches.length,
                            itemBuilder: (_, i) => _BranchTreeRow(
                              key: ValueKey<String>(
                                'branch_nav_row_${matches[i].index}',
                              ),
                              summary: matches[i],
                              isActive: matches[i].index == widget.activeIndex,
                              isSelected: i == _selectedRow,
                              isFirst: i == 0,
                              isLast: i == matches.length - 1,
                              reduceMotionOverride: widget.reduceMotionOverride,
                              onSelect: () =>
                                  widget.onSelectBranch(matches[i].index),
                              onHover: (inside) {
                                if (inside && _selectedRow != i) {
                                  setState(() => _selectedRow = i);
                                }
                              },
                              onCompare:
                                  widget.onCompareWith != null &&
                                      matches[i].index != widget.activeIndex
                                  ? () =>
                                        widget.onCompareWith!(matches[i].index)
                                  : null,
                            ),
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Color headerBg,
    Color ruleColor,
    String counter,
  ) => DecoratedBox(
    decoration: BoxDecoration(
      color: headerBg,
      border: Border(bottom: BorderSide(color: ruleColor)),
    ),
    child: BistreSpacing.xy(12, 8).pad(
      Row(
        spacing: 8,
        children: [
          BistreUiIcon.branchTree.glyph(
            13,
            theme.reducedEffects ? theme.borderControl : theme.accentBrass,
          ),
          Expanded(
            child: InkText(
              l10n.t(L10nKey.chatBranchCompare),
              role: InkTextRole.sectionEyebrow,
              color: theme.inkSecondary,
              singleLine: true,
            ),
          ),
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText(
              counter,
              role: InkTextRole.sectionEyebrow,
              color: theme.inkMuted,
              tabularFigures: true,
              singleLine: true,
              textDirection: TextDirection.ltr,
            ),
          ),
          if (widget.onClose != null)
            bistreCloseButton(
              l10n.t(L10nKey.shellClose),
              widget.onClose,
              size: 12,
              dimension: 26,
            ),
        ],
      ),
    ),
  );

  Widget _buildSearchWell(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Color ruleColor,
    List<BranchSiblingSummary> matches,
  ) => DecoratedBox(
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: ruleColor)),
    ),
    child: BistreSpacing.xy(10, 8).pad(
      QuillInput(
        key: const ValueKey<String>('branch_navigator_search'),
        controller: _queryCtrl,
        focusNode: _queryFocus,
        placeholder: l10n.t(L10nKey.chatBranchCompareSearchPlaceholder),
        semanticsLabel: l10n.t(L10nKey.chatBranchCompareSearchPlaceholder),
        maxLines: 1,
        compact: true,
        submitOnEnter: false,
        onChanged: (_) => setState(() => _selectedRow = 0),
        onSubmitted: () {
          if (matches.isNotEmpty) {
            widget.onSelectBranch(matches[_selectedRow].index);
          }
        },
      ),
    ),
  );
}

class _BranchTreeRow extends StatefulWidget {
  const _BranchTreeRow({
    super.key,
    required this.summary,
    required this.isActive,
    required this.isSelected,
    required this.isFirst,
    required this.isLast,
    required this.reduceMotionOverride,
    required this.onSelect,
    required this.onHover,
    this.onCompare,
  });

  final BranchSiblingSummary summary;
  final bool isActive, isSelected, isFirst, isLast, reduceMotionOverride;
  final VoidCallback onSelect;
  final ValueChanged<bool> onHover;
  final VoidCallback? onCompare;

  @override
  State<_BranchTreeRow> createState() => _BranchTreeRowState();
}

class _BranchTreeRowState extends State<_BranchTreeRow> {
  bool _hovered = false;
  bool _actionFocus = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final ruleColor = hc ? theme.borderControl : theme.borderHairline;
    final railColor = hc ? theme.borderControl : theme.accentBrass;
    final phone = ViewportLayoutScope.isTouchViewportOf(context);
    final branchTitle = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': widget.summary.index + 1,
    });
    final meta = formatBranchMeta(l10n, widget.summary);
    final preview = widget.summary.preview.replaceAll('\n', ' ').trim();
    final showActions = phone || _hovered || _actionFocus || widget.isSelected;

    return AdaptiveTapTarget(
      child: BistreInteractive(
        semanticsLabel: '$branchTitle $meta $preview',
        selected: widget.isActive,
        onHoverChanged: (inside) {
          if (_hovered != inside) setState(() => _hovered = inside);
          widget.onHover(inside);
        },
        onTap: widget.onSelect,
        builder: (_, hovered, focused) {
          final bg = widget.isActive
              ? (hc
                    ? theme.bgSurface
                    : theme.recessedSurfaceOn(
                        theme.bgElevated,
                        lightDepth: 0.04,
                        darkDepth: 0.30,
                      ))
              : (hovered || focused || widget.isSelected
                    ? theme.hoverTint
                    : null);
          return Stack(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: bg,
                  border: Border(
                    top: widget.isFirst
                        ? BorderSide.none
                        : BorderSide(color: ruleColor),
                  ),
                ),
                child: BistreSpacing.xy(12, 9).pad(
                  Row(
                    spacing: 8,
                    children: [
                      SizedBox(
                        width: 10,
                        height: 28,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            Positioned(
                              top: 0,
                              bottom: 0,
                              width: 1,
                              child: ColoredBox(color: ruleColor),
                            ),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: widget.isActive ? railColor : ruleColor,
                                shape: BoxShape.circle,
                              ),
                              child: SizedBox.square(
                                dimension: widget.isActive ? 6 : 4,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          spacing: 2,
                          children: [
                            Wrap(
                              spacing: 6,
                              runSpacing: 2,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                InkText(
                                  branchTitle,
                                  role: InkTextRole.sectionEyebrow,
                                  color: widget.isActive
                                      ? railColor
                                      : theme.inkPrimary,
                                  tabularFigures: true,
                                  singleLine: true,
                                ),
                                if (meta.isNotEmpty)
                                  InkText(
                                    meta,
                                    role: InkTextRole.sectionEyebrow,
                                    color: theme.inkMuted,
                                    tabularFigures: true,
                                    singleLine: true,
                                  ),
                              ],
                            ),
                            if (preview.isNotEmpty)
                              OwnDirection(
                                text: preview,
                                child: InkText.compact(
                                  preview,
                                  color: theme.inkSecondary,
                                  singleLine: true,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (widget.onCompare != null)
                        RestAccessibleActions(
                          visible: showActions,
                          reduceMotionOverride: widget.reduceMotionOverride,
                          onFocusWithinChanged: (v) {
                            if (_actionFocus != v) {
                              setState(() => _actionFocus = v);
                            }
                          },
                          child: BistreIconButton(
                            key: ValueKey<String>(
                              'branch_nav_compare_${widget.summary.index}',
                            ),
                            icon: BistreUiIcon.branchTree,
                            size: 12,
                            dimension: 26,
                            color: theme.inkMuted,
                            semanticsLabel: l10n.t(L10nKey.chatBranchCompare),
                            tooltip: l10n.t(L10nKey.chatBranchCompare),
                            onPressed: widget.onCompare,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (widget.isActive)
                PositionedDirectional(
                  start: 0,
                  top: 0,
                  bottom: 0,
                  width: 2,
                  child: ColoredBox(
                    key: const ValueKey<String>('branch_nav_active_rail'),
                    color: railColor,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
