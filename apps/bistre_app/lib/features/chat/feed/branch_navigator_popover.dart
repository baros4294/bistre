import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/bistre_search_field.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'branch_navigator_row.dart';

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
    _index = buildBranchSearchIndex(widget.siblings, null);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final l10n = BistreLocalizations.of(context);
    if (_lastLocale != l10n.activeLocale) {
      _lastLocale = l10n.activeLocale;
      _index = buildBranchSearchIndex(widget.siblings, l10n);
    }
  }

  @override
  void didUpdateWidget(covariant BranchNavigatorLedger oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.siblings, widget.siblings)) {
      _index = buildBranchSearchIndex(
        widget.siblings,
        BistreLocalizations.of(context),
      );
    }
  }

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
        itemExtent: 58.0 * textScaleOf(context),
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
    final showSearch = widget.siblings.length > 3;
    final matches = showSearch
        ? _index.search(_queryCtrl.text)
        : widget.siblings;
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
              if (showSearch) _buildSearchWell(l10n, ruleColor, matches),
              Flexible(
                child: matches.isEmpty
                    ? BistreLiveStatus.text(
                        l10n.t(L10nKey.commonNoMatches),
                        color: theme.inkMuted,
                        padding: const EdgeInsetsDirectional.all(14),
                      )
                    : ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight:
                              (matches.length * 64.0 * textScaleOf(context))
                                  .clamp(64.0, 340.0),
                        ),
                        child: ScrollEdgeFade(
                          fadeColor: theme.bgElevated,
                          child: ListView.builder(
                            key: const ValueKey<String>(
                              'branch_navigator_list',
                            ),
                            controller: _scroll,
                            shrinkWrap: matches.length <= 8,
                            itemCount: matches.length,
                            itemBuilder: (_, i) => BranchNavigatorTreeRow(
                              key: ValueKey<String>(
                                'branch_nav_row_${matches[i].index}',
                              ),
                              summary: matches[i],
                              isActive: matches[i].index == widget.activeIndex,
                              isSelected: i == _selectedRow,
                              isFirst: i == 0,
                              isLast: i == matches.length - 1,
                              isCompared: matches[i].isCompared,
                              searchQuery: showSearch ? _queryCtrl.text : '',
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
              l10n.t(L10nKey.chatBranchesTitle),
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
    BistreLocalizationController l10n,
    Color ruleColor,
    List<BranchSiblingSummary> matches,
  ) => DecoratedBox(
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: ruleColor)),
    ),
    child: BistreSpacing.xy(10, 8).pad(
      BistreSearchField(
        controller: _queryCtrl,
        focusNode: _queryFocus,
        inputKey: const ValueKey<String>('branch_navigator_search'),
        placeholder: l10n.t(L10nKey.chatBranchCompareSearchPlaceholder),
        compact: true,
        canvasBase: false,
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
