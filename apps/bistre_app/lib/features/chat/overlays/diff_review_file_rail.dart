part of 'diff_review_workbench.dart';

/// Shared flush borderless fuzzy search input with tabular match count and clear button for rail headers.
Widget buildRailSearchInput(
  BistreThemeData t,
  BistreLocalizationController l, {
  required Key fieldKey,
  required TextEditingController controller,
  required FocusNode focusNode,
  required String placeholder,
  required int matchedCount,
  required int totalCount,
  required ValueChanged<String> onChanged,
  required VoidCallback onClear,
  required VoidCallback onSubmitted,
}) {
  final hasQuery = controller.text.isNotEmpty;
  return BistreSpacing.steb(12, 7, 8, 7).pad(
    bistreRow(
      [
        BistreUiIcon.search.glyph(
          13,
          focusNode.hasFocus ? t.accentBrass : t.inkMuted,
        ),
        Stack(
          alignment: AlignmentDirectional.centerStart,
          children: [
            if (!hasQuery)
              IgnorePointer(
                child: InkText.compact(
                  placeholder,
                  color: t.inkMuted,
                  singleLine: true,
                ),
              ),
            Semantics(
              label: placeholder,
              textField: true,
              child: EditableText(
                key: fieldKey,
                controller: controller,
                focusNode: focusNode,
                style: BistreTypography.bodyCompact(
                  t.inkPrimary,
                  config: t.typography,
                ),
                cursorColor: t.accentWax,
                backgroundCursorColor: t.bgSurface,
                selectionColor: t.accentBrass.withValues(alpha: 0.25),
                textInputAction: TextInputAction.done,
                onChanged: onChanged,
                onSubmitted: (_) => onSubmitted(),
              ),
            ),
          ],
        ).exp,
        if (hasQuery) ...[
          InkText.caption(
            '$matchedCount/$totalCount',
            color: t.inkMuted,
            tabularFigures: true,
            textDirection: TextDirection.ltr,
          ),
          bistreCloseButton(
            l.t(L10nKey.settingsClearSearch),
            onClear,
            size: 11,
            dimension: 20,
          ),
        ],
      ],
      spacing: 6,
      max: true,
    ),
  );
}

/// Borderless vertical file rail with built-in fuzzy search and keyboard listbox navigation.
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
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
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
          _buildSearchHeader(t, l, filtered, safeIdx),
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

  Widget _buildSearchHeader(
    BistreThemeData t,
    BistreLocalizationController l,
    List<DiffReviewFileItem> filtered,
    int safeIdx,
  ) => buildRailSearchInput(
    t,
    l,
    fieldKey: widget.searchFieldKey,
    controller: _searchCtrl,
    focusNode: _searchFocus,
    placeholder: l.t(L10nKey.toolNameGrep),
    matchedCount: filtered.length,
    totalCount: widget.files.length,
    onChanged: (_) => setState(() => _highlightedIndex = 0),
    onClear: () => setState(() {
      _searchCtrl.clear();
      _highlightedIndex = 0;
    }),
    onSubmitted: () {
      if (filtered.isNotEmpty) widget.onSelectFile(filtered[safeIdx].path);
    },
  );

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
    final selBg = BistreHsv.blendOver(
      t.accentWax.withValues(alpha: t.isDark ? 0.14 : 0.08),
      t.bgSurface,
    );
    final railColor = item.hasConflict
        ? t.statusErr
        : (t.reducedEffects ? t.borderControl : t.accentWax);
    return BistreSpacing.xy(6, 1).pad(
      BistreInteractive(
        semanticsLabel: parentDir.isNotEmpty
            ? '$baseName, $parentDir'
            : baseName,
        selected: selected,
        onTap: () => widget.onSelectFile(item.path),
        builder: (_, hovered, focused) {
          final kbFocus = (highlighted || focused) && !selected;
          return ClipRRect(
            borderRadius: BistreRadius.control,
            child: Stack(
              children: [
                EaseDecoration(
                  decoration: BoxDecoration(
                    color: selected
                        ? selBg
                        : (hovered || kbFocus ? t.hoverTint : null),
                    borderRadius: BistreRadius.control,
                    border: Border.all(
                      color: selected
                          ? (t.reducedEffects
                                ? t.borderControl
                                : t.accentWax.withValues(
                                    alpha: t.isDark ? 0.28 : 0.20,
                                  ))
                          : kbFocus
                          ? (t.reducedEffects ? t.borderControl : t.accentBrass)
                          : const Color(0x00000000),
                      width: kbFocus ? 1.5 : 1.0,
                    ),
                  ),
                  child: BistreSpacing.steb(selected ? 10 : 8, 6, 8, 6).pad(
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
          );
        },
      ),
    );
  }
}
