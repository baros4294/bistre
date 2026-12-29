import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'diff_review_workbench_chrome.dart'
    show DiffReviewWorkbenchFooter, buildRailSearchInput;
import 'turn_rewind_counts.dart';

/// Footer action bar for single-checkpoint mode inside [TurnRewindOverlay].
Widget buildRewindCheckpointFooter(
  BistreLocalizationController l, {
  required VoidCallback onClose,
  required VoidCallback? onRestoreCode,
}) => DiffReviewWorkbenchFooter(
  trailing: bistreWrap(
    [
      EngravedButton(
        label: l.t(L10nKey.shellClose),
        compact: true,
        onPressed: onClose,
      ),
      EngravedButton(
        key: const ValueKey('rewind_confirm_code_only'),
        label: l.t(L10nKey.rewindRestoreCode),
        compact: true,
        primary: true,
        onPressed: onRestoreCode,
      ),
    ],
    spacing: 8,
    alignment: WrapAlignment.end,
    center: true,
  ),
);

/// Warning banner shown inside [TurnRewindOverlay] when a live stream blocks rewind.
Widget buildRewindActiveRunBanner(
  BistreThemeData t,
  BistreLocalizationController l, {
  required VoidCallback onStop,
}) => ColoredBox(
  color: BistreHsv.blendOver(
    t.statusErr.withValues(alpha: t.isDark ? 0.14 : 0.08),
    t.bgCanvas,
  ),
  child: BistreSpacing.xy(14, 8).pad(
    bistreRow(
      [
        InkText.compact(
          l.t(L10nKey.rewindActiveRunWarning),
          color: t.statusErr,
        ).exp,
        EngravedButton(
          label: l.t(L10nKey.toolStop),
          compact: true,
          onPressed: onStop,
        ),
      ],
      spacing: 8,
      max: true,
    ),
  ),
);

/// Header metadata pill shown when [TurnRewindOverlay] has a single rewindable turn.
List<Widget> buildSingleTurnHeaderMeta(
  BistreThemeData t,
  BistreLocalizationController l,
  RewindTurnEntry entry,
  EngineRewindPreview? ready,
) {
  final count = ready?.files.length ?? entry.fileCount;
  final filesLabel = count > 0
      ? l.t(L10nKey.rewindFilesCount, {'count': '$count'})
      : null;
  return <Widget>[
    Semantics(
      key: const ValueKey<String>('rewind_collapsed_turn_pill'),
      container: true,
      label: joinSemanticsLabel(entry.summary, filesLabel),
      child: ExcludeSemantics(
        child: bistreRow([
          bistreDot(t.accentBrass, 6),
          InkText.caption(
            entry.summary,
            color: t.inkSecondary,
            singleLine: true,
          ).constrain(maxWidth: 280).flexible,
        ], spacing: 6),
      ),
    ),
    if (filesLabel != null)
      ExcludeSemantics(
        child: InkText.caption(
          filesLabel,
          color: t.accentBrass,
          fontWeight: FontWeight.w600,
          tabularFigures: true,
        ),
      ),
  ];
}

/// Vertical turn selector rail inside [TurnRewindOverlay] with built-in fuzzy search
/// for long threads and keyboard listbox navigation.
class TurnRewindTurnRail extends StatefulWidget {
  const TurnRewindTurnRail({
    super.key,
    required this.turns,
    required this.selectedTurnId,
    required this.readyPreview,
    required this.submitting,
    required this.reduceMotionOverride,
    required this.onSelectTurn,
  });

  final List<RewindTurnEntry> turns;
  final String? selectedTurnId;
  final EngineRewindPreview? readyPreview;
  final bool submitting, reduceMotionOverride;
  final ValueChanged<String> onSelectTurn;

  @override
  State<TurnRewindTurnRail> createState() => _TurnRewindTurnRailState();
}

class _TurnRewindTurnRailState extends State<TurnRewindTurnRail> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  late FuzzySearchIndex<RewindTurnEntry> _index;

  FuzzySearchIndex<RewindTurnEntry> _buildIndex() =>
      FuzzySearchIndex<RewindTurnEntry>(
        widget.turns,
        fieldsOf: (e) => <String>[e.summary, e.turn.id],
      );

  @override
  void initState() {
    super.initState();
    _index = _buildIndex();
  }

  @override
  void didUpdateWidget(covariant TurnRewindTurnRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.turns, widget.turns)) _index = _buildIndex();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(List<RewindTurnEntry> visible, KeyEvent event) {
    if (widget.submitting || visible.isEmpty) return KeyEventResult.ignored;
    final cur = visible.indexWhere((e) => e.turn.id == widget.selectedTurnId);
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: cur < 0 ? 0 : cur,
      itemCount: visible.length,
      allowHomeEnd: _searchCtrl.text.isEmpty,
      composingValue: _searchCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    widget.onSelectTurn(visible[next].turn.id);
    BistreListboxScroll.revealScrollIndex(
      context,
      _scrollCtrl,
      index: next,
      itemCount: visible.length,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    return KeyEventResult.handled;
  }

  Widget _buildSearchBox(
    BistreThemeData t,
    BistreLocalizationController l,
    List<RewindTurnEntry> visible,
  ) => BistreSpacing.steb(8, 2, 8, 6).pad(
    buildRailSearchInput(
      t,
      l,
      fieldKey: const ValueKey('rewind_turn_search'),
      controller: _searchCtrl,
      focusNode: _searchFocus,
      placeholder: l.t(L10nKey.chatNavFilterPlaceholder),
      matchedCount: visible.length,
      totalCount: widget.turns.length,
      onChanged: (_) => setState(() {}),
      onClear: () => setState(_searchCtrl.clear),
      onSubmitted: () {
        if (!widget.submitting && visible.isNotEmpty) {
          widget.onSelectTurn(visible.first.turn.id);
        }
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final query = _searchCtrl.text.trim();
    final visible = query.isEmpty ? widget.turns : _index.search(query);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleKey(visible, event),
      child: bistreColumn([
        BistreSpacing.steb(12, 10, 12, 4).pad(
          InkText(
            l.t(L10nKey.rewindTurnsHeading),
            role: InkTextRole.sectionEyebrow,
            color: t.inkMuted,
            isHeader: true,
          ),
        ),
        if (widget.turns.length > 4) _buildSearchBox(t, l, visible),
        if (visible.isEmpty)
          BistreLiveStatus.text(
            l.t(L10nKey.commonNoMatches),
            padding: BistreSpacing.xy(12, 10),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          ScrollEdgeFade(
            key: const ValueKey<String>('rewind_turn_rail'),
            fadeColor: t.bgSurface,
            child: ListView.builder(
              controller: _scrollCtrl,
              padding: BistreSpacing.xy(8, 2),
              itemCount: visible.length,
              itemBuilder: (_, idx) => _buildTurnRow(t, l, visible[idx]),
            ),
          ).exp,
      ], max: true),
    );
  }

  Widget _buildTurnRow(
    BistreThemeData t,
    BistreLocalizationController l,
    RewindTurnEntry e,
  ) {
    final id = e.turn.id;
    final selected = widget.selectedTurnId == id;
    final count = selected && widget.readyPreview != null
        ? widget.readyPreview!.files.length
        : e.fileCount;
    final filesLabel = count > 0
        ? l.t(L10nKey.rewindFilesCount, {'count': '$count'})
        : null;
    final accent = selected ? t.accentBrass : t.inkMuted;
    return BistreInteractive(
      onTap: widget.submitting ? null : () => widget.onSelectTurn(id),
      semanticsLabel: joinSemanticsLabel(e.summary, filesLabel),
      selected: selected,
      builder: (_, hov, _) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? BistreHsv.blendOver(
                  t.accentWax.withValues(alpha: t.isDark ? 0.16 : 0.09),
                  t.bgSurface,
                )
              : (hov ? t.hoverTint : null),
          borderRadius: BistreRadius.card,
          border: selected && t.reducedEffects
              ? Border.all(color: t.accentBrass)
              : null,
        ),
        child: BistreSpacing.xy(10, 7).pad(
          bistreRow(
            [
              InkText.compact(
                e.summary,
                color: selected ? t.inkPrimary : t.inkSecondary,
                fontWeight: selected ? FontWeight.w600 : null,
                singleLine: true,
              ).exp,
              if (filesLabel != null)
                InkText.caption(
                  filesLabel,
                  color: accent,
                  tabularFigures: true,
                ),
            ],
            spacing: 6,
            max: true,
          ),
        ),
      ),
    );
  }
}
