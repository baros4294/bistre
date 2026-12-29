part of 'turn_rewind_overlay.dart';

extension _TurnRewindStageExt on _TurnRewindOverlayState {
  Widget _buildEmptyOrStatusStage({required bool emptyTurns}) =>
      switch (_phase) {
        _PreviewPhase.loading => Center(
          child: BistreSpacing.xy(24, 24).pad(
            _progress(
              L10nKey.rewindPreviewLoading,
              'rewind_preview_loading',
            ).constrain(maxWidth: 360, minHeight: 72),
          ),
        ),
        _PreviewPhase.error => BistreSpacing.xy(16, 16).pad(
          buildRewindErrorBanner(
            _t,
            _l,
            _ctrl,
            'preview',
            _previewError!,
            L10nKey.rewindPreviewError,
            targetTag: _targetTag,
            onRetry: _target == null
                ? null
                : () => unawaited(_loadPreview(_target!)),
          ),
        ),
        _PreviewPhase.ready => Center(
          child: FolioEmptyState(
            key: const ValueKey('rewind_empty_preview_state'),
            icon: BistreUiIcon.document,
            title: _l.t(
              emptyTurns
                  ? L10nKey.rewindEmptyTurns
                  : L10nKey.rewindNoFileChanges,
            ),
            cue: _l.t(L10nKey.rewindNoFileChangesHint),
          ),
        ),
      };
}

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
  return [
    Semantics(
      key: const ValueKey('rewind_collapsed_turn_pill'),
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
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final _scrollCtrl = ScrollController();
  late FuzzySearchIndex<RewindTurnEntry> _index = _newIndex();

  FuzzySearchIndex<RewindTurnEntry> _newIndex() =>
      FuzzySearchIndex(widget.turns, fieldsOf: (e) => [e.summary, e.turn.id]);

  @override
  void didUpdateWidget(covariant TurnRewindTurnRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.turns, widget.turns)) _index = _newIndex();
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
      currentIndex: cur < 0 ? -1 : cur,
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
          bistreRow(
            [
              InkText(
                l.t(L10nKey.rewindTurnsHeading),
                role: InkTextRole.sectionEyebrow,
                color: t.inkMuted,
                isHeader: true,
              ).exp,
              InkText.caption(
                '${widget.turns.length}',
                color: t.inkMuted,
                tabularFigures: true,
                textDirection: TextDirection.ltr,
              ),
            ],
            spacing: 6,
            max: true,
          ),
        ),
        if (widget.turns.length > 4) ...[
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
              if (widget.submitting || visible.isEmpty) return;
              final cur = visible.indexWhere(
                (e) => e.turn.id == widget.selectedTurnId,
              );
              widget.onSelectTurn(visible[cur >= 0 ? cur : 0].turn.id);
            },
          ),
          const FolioDivider(),
        ],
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
    final id = e.turn.id, selected = widget.selectedTurnId == id;
    final count = selected && widget.readyPreview != null
        ? widget.readyPreview!.files.length
        : e.fileCount;
    final filesLabel = count > 0
        ? l.t(L10nKey.rewindFilesCount, {'count': '$count'})
        : null;
    final selBg = BistreHsv.blendOver(
      t.accentWax.withValues(alpha: t.isDark ? 0.16 : 0.09),
      t.bgSurface,
    );
    final railColor = t.reducedEffects ? t.borderControl : t.accentWax;
    return BistreSpacing.symV(1).pad(
      BistreInteractive(
        onTap: widget.submitting ? null : () => widget.onSelectTurn(id),
        semanticsLabel: joinSemanticsLabel(e.summary, filesLabel),
        selected: selected,
        builder: (_, hov, focused) => ClipRRect(
          borderRadius: BistreRadius.control,
          child: Stack(
            children: [
              EaseDecoration(
                decoration: BoxDecoration(
                  color: selected
                      ? selBg
                      : (hov || focused ? t.hoverTint : null),
                  borderRadius: BistreRadius.control,
                  border: Border.all(
                    color: selected
                        ? (t.reducedEffects
                              ? t.borderControl
                              : t.accentWax.withValues(
                                  alpha: t.isDark ? 0.28 : 0.20,
                                ))
                        : focused
                        ? (t.reducedEffects ? t.borderControl : t.accentBrass)
                        : const Color(0x00000000),
                    width: focused && !selected ? 1.5 : 1.0,
                  ),
                ),
                child: BistreSpacing.steb(selected ? 12 : 10, 7, 10, 7).pad(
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
                          color: selected ? t.accentBrass : t.inkMuted,
                          tabularFigures: true,
                        ),
                    ],
                    spacing: 6,
                    max: true,
                  ),
                ),
              ),
              if (selected)
                PositionedDirectional(
                  start: 0,
                  top: 5,
                  bottom: 5,
                  width: 2.5,
                  child: ColoredBox(color: railColor),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
