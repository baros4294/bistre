import 'package:flutter/services.dart';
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
import 'diff_review_workbench.dart';

String _fileBaseName(String path) {
  final i = path.lastIndexOf('/');
  return i >= 0 && i + 1 < path.length ? path.substring(i + 1) : path;
}

String _fileParentDir(String path) {
  final i = path.lastIndexOf('/');
  return i > 0 ? path.substring(0, i) : '';
}

/// Architectural borderless vertical file rail with built-in fuzzy search and
/// a GPU-composited gliding active-file rubric bar (`Transform.translate` + `RepaintBoundary`).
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

class _DiffReviewFileRailState extends State<DiffReviewFileRail>
    with SingleTickerProviderStateMixin {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey _listStackKey = GlobalKey();
  final Map<String, GlobalKey> _rowKeys = <String, GlobalKey>{};

  late FuzzySearchIndex<DiffReviewFileItem> _index;
  late final AnimationController _rubricAnim = AnimationController(
    vsync: this,
    value: 1.0,
    duration: BistreMotion.micro,
  );
  late final Animation<double> _rubricCurve = CurvedAnimation(
    parent: _rubricAnim,
    curve: BistreMotion.easeOut,
  );

  int _highlightedIndex = 0;
  bool _searchHasFocus = false, _keyboardNavigated = false;
  double? _fromTop, _toTop, _fromHeight, _toHeight;
  String? _lastMeasuredPath;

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
    _scrollCtrl.addListener(_syncRubricImmediate);
    _scheduleRubricSync(animate: false);
  }

  @override
  void didUpdateWidget(covariant DiffReviewFileRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.files, widget.files)) _index = _buildIndex();
    if (oldWidget.selectedFilePath != widget.selectedFilePath) {
      if (!_updateRubricGeometry(animate: true, notify: false)) {
        _scheduleRubricSync(animate: true);
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_rubricAnim.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _rubricAnim
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void dispose() {
    _searchFocus
      ..removeListener(_onSearchFocus)
      ..dispose();
    _scrollCtrl
      ..removeListener(_syncRubricImmediate)
      ..dispose();
    _searchCtrl.dispose();
    _rubricAnim.dispose();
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

  void _scheduleRubricSync({required bool animate}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateRubricGeometry(animate: animate);
    });
  }

  void _syncRubricImmediate() => _updateRubricGeometry(animate: false);

  bool _updateRubricGeometry({required bool animate, bool notify = true}) {
    final path = widget.selectedFilePath;
    if (path == null) {
      if (_toTop != null) {
        _fromTop = _toTop = null;
        if (notify) setState(() {});
      }
      return true;
    }
    final stackObj = _listStackKey.currentContext?.findRenderObject();
    final rowObj = _rowKeys[path]?.currentContext?.findRenderObject();
    if (stackObj is! RenderBox ||
        rowObj is! RenderBox ||
        !stackObj.hasSize ||
        !rowObj.hasSize ||
        !stackObj.attached ||
        !rowObj.attached) {
      return false;
    }
    final top = rowObj.localToGlobal(Offset.zero, ancestor: stackObj).dy;
    final h = rowObj.size.height;
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final curTop = _currentRubricTop() ?? top;
    final curH = _currentRubricHeight() ?? h;
    if (!animate ||
        reduce ||
        _lastMeasuredPath == null ||
        _lastMeasuredPath == path ||
        (curTop - top).abs() < 0.5) {
      _lastMeasuredPath = path;
      if (_toTop != top || _toHeight != h) {
        _fromTop = _toTop = top;
        _fromHeight = _toHeight = h;
        _rubricAnim.value = 1.0;
        if (notify) setState(() {});
      }
      return true;
    }
    _lastMeasuredPath = path;
    _fromTop = curTop;
    _toTop = top;
    _fromHeight = curH;
    _toHeight = h;
    if (notify) setState(() {});
    _rubricAnim
      ..duration = BistreMotion.micro
      ..forward(from: 0.0).ignore();
    return true;
  }

  double? _currentRubricTop() {
    if (_toTop == null) return null;
    final from = _fromTop ?? _toTop!;
    return from + (_toTop! - from) * _rubricCurve.value;
  }

  double? _currentRubricHeight() {
    if (_toHeight == null) return null;
    final from = _fromHeight ?? _toHeight!;
    return from + (_toHeight! - from) * _rubricCurve.value;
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
    final query = _searchCtrl.text;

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
          _buildSearchHeader(t, l, filtered, safeIdx, query),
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
    String query,
  ) {
    final placeholder = l.t(L10nKey.toolNameGrep);
    final bodyStyle = BistreTypography.bodyCompact(
      t.inkPrimary,
      config: t.typography,
    );
    return BistreSpacing.steb(12, 7, 8, 7).pad(
      bistreRow(
        [
          BistreUiIcon.search.glyph(13, t.inkMuted),
          Stack(
            alignment: AlignmentDirectional.centerStart,
            children: [
              if (query.isEmpty)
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
                  key: widget.searchFieldKey,
                  controller: _searchCtrl,
                  focusNode: _searchFocus,
                  style: bodyStyle,
                  cursorColor: t.accentWax,
                  backgroundCursorColor: t.bgSurface,
                  selectionColor: t.accentBrass.withValues(alpha: 0.25),
                  textInputAction: TextInputAction.done,
                  onChanged: (_) {
                    setState(() => _highlightedIndex = 0);
                    _scheduleRubricSync(animate: false);
                  },
                  onSubmitted: (_) {
                    if (filtered.isNotEmpty) {
                      widget.onSelectFile(filtered[safeIdx].path);
                    }
                  },
                ),
              ),
            ],
          ).exp,
          if (query.isNotEmpty) ...[
            InkText.caption(
              '${filtered.length}/${widget.files.length}',
              color: t.inkMuted,
              tabularFigures: true,
            ),
            bistreCloseButton(
              l.t(L10nKey.settingsClearSearch),
              () {
                setState(() {
                  _searchCtrl.clear();
                  _highlightedIndex = 0;
                });
                _scheduleRubricSync(animate: false);
              },
              size: 11,
              dimension: 24,
            ),
          ],
        ],
        spacing: 6,
        max: true,
      ),
    );
  }

  Widget _buildFileList(
    BistreThemeData t,
    BistreLocalizationController l,
    List<DiffReviewFileItem> filtered,
    int safeIdx,
  ) {
    final showRubric =
        _toTop != null &&
        filtered.any((item) => item.path == widget.selectedFilePath);
    return Stack(
      key: _listStackKey,
      children: [
        ScrollEdgeFade(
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
        ),
        if (showRubric)
          PositionedDirectional(
            start: 0,
            top: 0,
            child: IgnorePointer(
              child: RepaintBoundary(
                child: AnimatedBuilder(
                  animation: _rubricCurve,
                  builder: (_, _) {
                    final top = _currentRubricTop() ?? 0.0;
                    final h = (_currentRubricHeight() ?? 34.0) - 10.0;
                    return Transform.translate(
                      offset: Offset(0, top + 5.0),
                      child: DecoratedBox(
                        key: const ValueKey<String>('workbench_rail_rubric'),
                        decoration: BoxDecoration(
                          color: t.accentWax,
                          borderRadius: const BorderRadiusDirectional.only(
                            topEnd: Radius.circular(2),
                            bottomEnd: Radius.circular(2),
                          ),
                        ),
                        child: SizedBox(
                          width: 2.5,
                          height: h < 12.0 ? 12.0 : h,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
      ],
    );
  }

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
