part of 'diff_review_workbench.dart';

/// Borderless vertical file rail with [BistreSearchField] fuzzy search and
/// keyboard listbox navigation (zero unrounded vertical left bar).
class DiffReviewFileRail extends StatefulWidget {
  const DiffReviewFileRail({
    super.key,
    required this.files,
    required this.selectedFilePath,
    required this.onSelectFile,
    required this.listKey,
    required this.searchFieldKey,
    this.reduceMotionOverride = false,
  });

  final List<DiffReviewFileItem> files;
  final String? selectedFilePath;
  final ValueChanged<String> onSelectFile;
  final Key listKey, searchFieldKey;
  final bool reduceMotionOverride;

  @override
  State<DiffReviewFileRail> createState() => _DiffReviewFileRailState();
}

class _DiffReviewFileRailState extends State<DiffReviewFileRail> {
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final _scrollCtrl = ScrollController();
  final _rowKeys = <String, GlobalKey>{};
  late FuzzySearchIndex<DiffReviewFileItem> _index = _newIndex();
  int _highlightedIndex = 0;
  bool _searchHasFocus = false, _keyboardNavigated = false;

  FuzzySearchIndex<DiffReviewFileItem> _newIndex() => FuzzySearchIndex(
    widget.files,
    fieldsOf: (item) => [item.path, ?item.badgeLabel],
  );

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onSearchFocus);
  }

  @override
  void didUpdateWidget(covariant DiffReviewFileRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.files, widget.files)) {
      _index = _newIndex();
      final active = widget.files.map((f) => f.path).toSet();
      _rowKeys.removeWhere((k, _) => !active.contains(k));
    }
  }

  @override
  void dispose() {
    _searchFocus
      ..removeListener(_onSearchFocus)
      ..dispose();
    _scrollCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onSearchFocus() {
    final hasFocus = _searchFocus.hasFocus;
    if (_searchHasFocus != hasFocus || (!hasFocus && _keyboardNavigated)) {
      setState(() {
        _searchHasFocus = hasFocus;
        if (!hasFocus) _keyboardNavigated = false;
      });
    }
  }

  void _moveHighlight(int next, List<DiffReviewFileItem> filtered) {
    setState(() {
      _highlightedIndex = next;
      _keyboardNavigated = true;
    });
    if (next >= 0 && next < filtered.length) {
      BistreListboxScroll.revealKeyedItem(
        context,
        _rowKeys[filtered[next].path],
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final filtered = _index.search(_searchCtrl.text);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        final next = BistreListboxStep.nextIndex(
          event,
          currentIndex: _highlightedIndex,
          itemCount: filtered.length,
          composingValue: _searchCtrl.value,
        );
        if (next == null) return KeyEventResult.ignored;
        _moveHighlight(next, filtered);
        return KeyEventResult.handled;
      },
      child: bistreColumn([
        if (widget.files.length > 1) ...[
          BistreSpacing.xy(8, 6).pad(
            BistreSearchField(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              inputKey: widget.searchFieldKey,
              placeholder: l.t(L10nKey.toolNameGrep),
              visibleCount: filtered.length,
              totalCount: widget.files.length,
              compact: true,
              canvasBase: false,
              onChanged: (_) => setState(() => _highlightedIndex = 0),
              onClear: () => setState(() {
                _searchCtrl.clear();
                _highlightedIndex = 0;
              }),
              onSubmitted: () {
                if (filtered.isNotEmpty) {
                  widget.onSelectFile(filtered[safeIdx].path);
                }
              },
            ),
          ),
          const FolioDivider(),
        ],
        if (filtered.isEmpty)
          BistreLiveStatus.text(
            l.t(L10nKey.commonNoMatches),
            padding: BistreSpacing.xy(12, 14),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          _buildFileList(t, l, filtered, safeIdx).exp,
      ], max: true),
    );
  }

  Widget _buildFileList(
    BistreThemeData t,
    BistreLocalizationController l,
    List<DiffReviewFileItem> filtered,
    int safeIdx,
  ) => ScrollEdgeFade(
    key: widget.listKey,
    fadeColor: t.bgSurface,
    child: ListView.builder(
      controller: _scrollCtrl,
      padding: BistreSpacing.symV(4),
      itemCount: filtered.length,
      itemBuilder: (_, index) {
        final item = filtered[index];
        final isSelected = item.path == widget.selectedFilePath;
        final isActive =
            index == safeIdx &&
            (_searchHasFocus ||
                _keyboardNavigated ||
                _searchCtrl.text.trim().isNotEmpty);
        return KeyedSubtree(
          key: _rowKeys.putIfAbsent(item.path, GlobalKey.new),
          child: _buildFileRow(t, l, item, isSelected, isActive),
        );
      },
    ),
  );

  Widget _buildFileRow(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem item,
    bool selected,
    bool highlighted,
  ) {
    final slash = item.path.lastIndexOf('/');
    final baseName = slash >= 0 && slash + 1 < item.path.length
        ? item.path.substring(slash + 1)
        : item.path;
    final parentDir = slash > 0 ? item.path.substring(0, slash) : '';
    final counts = !item.isBinary && item.diffText.isNotEmpty
        ? memoizedDiffLineCounts(item.callId, item.diffText)
        : null;
    final hasCounts =
        counts != null && (counts.added > 0 || counts.removed > 0);
    final trailing = hasCounts
        ? buildDiffLineCountsBadge(t, l, counts)
        : item.badgeLabel == null
        ? null
        : InkText.caption(
            item.badgeLabel!,
            color: item.badgeColor ?? t.inkMuted,
            fontWeight: FontWeight.w600,
          );
    final selBg = t.activeSelectionFill(t.bgSurface);
    return BistreSpacing.xy(6, 1).pad(
      BistreInteractive(
        semanticsLabel: parentDir.isNotEmpty
            ? '$baseName, $parentDir'
            : baseName,
        selected: selected,
        onTap: () => widget.onSelectFile(item.path),
        builder: (_, hovered, focused) {
          final kbFocus = (highlighted || focused) && !selected;
          return EaseDecoration(
            decoration: BoxDecoration(
              color: selected
                  ? selBg
                  : (hovered || kbFocus ? t.hoverTint : null),
              borderRadius: BistreRadius.control,
              border: Border.all(
                color: selected
                    ? (t.reducedEffects
                          ? t.borderControl
                          : (item.hasConflict ? t.statusErr : t.accentWax)
                                .withValues(alpha: t.isDark ? 0.34 : 0.24))
                    : kbFocus
                    ? (t.reducedEffects ? t.borderControl : t.accentBrass)
                    : const Color(0x00000000),
                width: kbFocus ? 1.5 : 1.0,
              ),
            ),
            child: BistreSpacing.xy(8, 6).pad(
              bistreRow(
                [
                  item.hasConflict
                      ? bistreDot(t.statusErr, 6)
                      : BistreUiIcon.document.glyph(
                          12,
                          selected
                              ? t.accentWax
                              : (item.badgeColor ?? t.inkMuted),
                        ),
                  bistreColumn([
                    InkText(
                      baseName,
                      role: selected
                          ? InkTextRole.labelStrong
                          : InkTextRole.bodyCompact,
                      color: selected ? t.accentWax : t.inkPrimary,
                      singleLine: true,
                      textDirection: TextDirection.ltr,
                    ),
                    if (parentDir.isNotEmpty)
                      InkText.caption(
                        parentDir,
                        color: t.inkMuted,
                        singleLine: true,
                        textDirection: TextDirection.ltr,
                      ),
                  ], start: true).exp,
                  ?trailing,
                ],
                spacing: 7,
                max: true,
              ),
            ),
          );
        },
      ),
    );
  }
}
