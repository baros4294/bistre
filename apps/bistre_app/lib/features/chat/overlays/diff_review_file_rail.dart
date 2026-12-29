import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../timeline/tool_timeline_view.dart';
import 'diff_review_workbench_chrome.dart';

String _fileBaseName(String path) {
  final i = path.lastIndexOf('/');
  return i >= 0 && i + 1 < path.length ? path.substring(i + 1) : path;
}

String _fileParentDir(String path) {
  final i = path.lastIndexOf('/');
  return i > 0 ? path.substring(0, i) : '';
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
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<String, GlobalKey> _rowKeys = <String, GlobalKey>{};

  late FuzzySearchIndex<DiffReviewFileItem> _index;
  int _highlightedIndex = 0;
  bool _searchHasFocus = false, _keyboardNavigated = false;

  FuzzySearchIndex<DiffReviewFileItem> _buildIndex() =>
      FuzzySearchIndex<DiffReviewFileItem>(
        widget.files,
        fieldsOf: (item) => <String>[item.path, ?item.badgeLabel],
      );

  @override
  void initState() {
    super.initState();
    _index = _buildIndex();
    _searchFocus.addListener(_onSearchFocus);
  }

  @override
  void didUpdateWidget(covariant DiffReviewFileRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.files, widget.files)) {
      _index = _buildIndex();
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
  ) => BistreSpacing.steb(8, 6, 8, 6).pad(
    buildRailSearchInput(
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
    ),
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
    final baseName = _fileBaseName(item.path);
    final parentDir = _fileParentDir(item.path);
    final trailing = _buildFileTrailing(t, l, item);
    final selBg = BistreHsv.blendOver(
      t.accentWax.withValues(alpha: t.isDark ? 0.14 : 0.08),
      t.bgSurface,
    );
    return BistreInteractive(
      semanticsLabel: parentDir.isNotEmpty ? '$baseName, $parentDir' : baseName,
      selected: selected,
      onTap: () => widget.onSelectFile(item.path),
      builder: (_, hovered, _) => ColoredBox(
        color: selected
            ? selBg
            : (hovered || highlighted ? t.hoverTint : t.bgSurface),
        child: BistreSpacing.steb(12, 7, 10, 7).pad(
          bistreRow(
            [
              item.hasConflict
                  ? bistreDot(t.statusErr, 6)
                  : BistreUiIcon.document.glyph(
                      12,
                      selected ? t.accentWax : (item.badgeColor ?? t.inkMuted),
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
    );
  }

  Widget? _buildFileTrailing(
    BistreThemeData t,
    BistreLocalizationController l,
    DiffReviewFileItem item,
  ) {
    final counts = !item.isBinary && item.diffText.isNotEmpty
        ? memoizedDiffLineCounts(item.callId, item.diffText)
        : null;
    final hasCounts =
        counts != null && (counts.added > 0 || counts.removed > 0);
    if (!hasCounts && item.badgeLabel == null) return null;
    if (hasCounts) return buildDiffLineCountsBadge(t, l, counts);
    return InkText.caption(
      item.badgeLabel!,
      color: item.badgeColor ?? t.inkMuted,
      fontWeight: FontWeight.w600,
    );
  }
}
