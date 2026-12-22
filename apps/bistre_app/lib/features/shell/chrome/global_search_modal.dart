import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'global_search_hit_card.dart';

/// Keyboard-navigable cross-chat search modal (`Ctrl+Shift+F`) with project,
/// speaker role, and date-range filters backed by pre-LIMIT SQLite FTS5 queries.
class GlobalSearchModal extends StatefulWidget {
  const GlobalSearchModal({
    super.key,
    required this.controller,
    required this.onClose,
    required this.onSelectHit,
    this.initialQuery = '',
  });

  final FolioController controller;
  final VoidCallback onClose;
  final void Function(EngineSearchHit hit, String query) onSelectHit;
  final String initialQuery;

  @override
  State<GlobalSearchModal> createState() => _GlobalSearchModalState();
}

class _GlobalSearchModalState extends State<GlobalSearchModal>
    with PaletteModalStateMixin<GlobalSearchModal> {
  static const Duration _kDebounce = Duration(milliseconds: 120);

  static final _kCjkChar = RegExp(
    r'[\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF\uFF66-\uFF9F\u{20000}-\u{2CEAF}]',
    unicode: true,
  );
  static bool _canDispatch(String q) =>
      q.runes.length >= 2 || (q.runes.length == 1 && _kCjkChar.hasMatch(q));

  @override
  String get initialPaletteQuery => widget.initialQuery;
  @override
  bool get paletteReduceMotion => widget.controller.reduceMotionOverride;

  String? _selectedProjectId, _selectedRole;
  int? _selectedDays;
  List<EngineSearchHit> _hits = const [];
  int _searchSeq = 0;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    if (_canDispatch(widget.initialQuery.trim())) unawaited(_runSearch());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _clearHits() => setState(() {
    _hits = const <EngineSearchHit>[];
    selectedIndex = 0;
  });

  void _scheduleSearch() {
    _debounce?.cancel();
    if (!_canDispatch(queryController.text.trim())) {
      _searchSeq++;
      _clearHits();
      return;
    }
    _debounce = Timer(_kDebounce, () => unawaited(_runSearch()));
  }

  Future<void> _runSearch() async {
    _debounce?.cancel();
    final q = queryController.text.trim();
    final seq = ++_searchSeq;
    if (!_canDispatch(q)) {
      if (mounted) _clearHits();
      return;
    }
    final createdAfterMs = _selectedDays == null
        ? null
        : DateTime.now().millisecondsSinceEpoch -
              Duration(days: _selectedDays!).inMilliseconds;
    final hits = await widget.controller.searchGlobalMessages(
      q,
      workspaceId: _selectedProjectId,
      role: _selectedRole,
      createdAfterMs: createdAfterMs,
    );
    if (!mounted || seq != _searchSeq) return;
    setState(() {
      _hits = hits;
      selectedIndex = 0;
    });
  }

  void _activateHit(EngineSearchHit hit) {
    widget.onClose();
    widget.onSelectHit(hit, queryController.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final clampedIndex = _hits.isEmpty
        ? 0
        : selectedIndex.clamp(0, _hits.length - 1);
    return PaletteModalFrame(
      onDismiss: widget.onClose,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onKeyEvent: (_, event) => handlePaletteKeyEvent(
        event: event,
        editingValue: queryController.value,
        itemCount: _hits.length,
        selectedIndex: clampedIndex,
        onSelect: selectAndReveal,
        onActivate: () => _activateHit(_hits[clampedIndex]),
      ),
      topPadding: 56,
      maxWidth: 640,
      maxHeight: 540,
      queryController: queryController,
      queryFocus: queryFocus,
      placeholder: l10n.t(L10nKey.searchGlobalPlaceholder),
      semanticsLabel: l10n.t(L10nKey.searchGlobalTitle),
      onSubmitted: () {
        if (_hits.isNotEmpty) _activateHit(_hits[clampedIndex]);
      },
      onChanged: (_) => _scheduleSearch(),
      trailing: bistreCloseButton(
        l10n.t(L10nKey.shellClose),
        widget.onClose,
        size: 14,
      ),
      children: [
        _buildFilterBar(l10n, ctrl),
        const FolioDivider(),
        _buildResultsBody(context, theme, l10n, clampedIndex).flexible,
      ],
    );
  }

  Widget _buildFilterBar(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => BistreSpacing.xy(14, 8).pad(
    Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (ctrl.projects.isNotEmpty)
          ..._chipGroup<String>(
            [
              (null, l10n.t(L10nKey.searchFilterAllProjects)),
              for (final p in ctrl.projects) (p.id, p.name),
            ],
            _selectedProjectId,
            (v) => _selectedProjectId = v,
          ),
        ..._chipGroup<String>(
          [
            (null, l10n.t(L10nKey.searchFilterAllRoles)),
            ('user', l10n.t(L10nKey.shellRoleUser)),
            ('assistant', l10n.t(L10nKey.shellRoleAssistant)),
          ],
          _selectedRole,
          (v) => _selectedRole = v,
        ),
        ..._chipGroup<int>(
          [
            (null, l10n.t(L10nKey.searchFilterAnyTime)),
            (7, l10n.t(L10nKey.searchFilterLast7Days)),
            (30, l10n.t(L10nKey.searchFilterLast30Days)),
            (90, l10n.t(L10nKey.searchFilterLast90Days)),
          ],
          _selectedDays,
          (v) => _selectedDays = v,
        ),
      ],
    ),
  );

  List<Widget> _chipGroup<T>(
    List<(T?, String)> options,
    T? current,
    ValueChanged<T?> setVal,
  ) => [
    for (final (v, label) in options)
      InkChip(
        label: label,
        selected: current == v,
        onSelected: () {
          setState(() => setVal(current == v ? null : v));
          unawaited(_runSearch());
        },
      ),
  ];

  Widget _buildResultsBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int clampedIndex,
  ) {
    final trimmed = queryController.text.trim();
    if (!_canDispatch(trimmed)) {
      final key = trimmed.isEmpty
          ? L10nKey.searchEmptyPrompt
          : L10nKey.searchMinCharsPrompt;
      return (const EdgeInsetsDirectional.all(BistreSpacing.s24)).pad(
        InkText.compact(
          l10n.t(key),
          color: theme.inkMuted,
          textAlign: TextAlign.center,
        ),
      );
    }
    final statusLabel = l10n.t(L10nKey.shellSearchResults, {
      'count': _hits.length,
    });
    Widget status(EdgeInsetsGeometry padding, {bool centered = false}) =>
        BistreLiveStatus.text(
          statusLabel,
          role: centered ? InkTextRole.bodyCompact : InkTextRole.captionMeta,
          color: theme.inkMuted,
          textAlign: centered ? TextAlign.center : null,
          padding: padding,
          debounce: BistreLiveStatus.defaultDebounce,
        );
    if (_hits.isEmpty) {
      return status(
        const EdgeInsetsDirectional.all(BistreSpacing.s24),
        centered: true,
      );
    }
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        status(BistreSpacing.steb(14, 6, 14, 2)),
        ScrollEdgeFade.singleChild(
          fadeColor: theme.bgElevated,
          controller: scrollCtrl,
          padding: BistreSpacing.steb(8, 4, 8, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < _hits.length; i++)
                GlobalSearchHitCard(
                  key: itemKeys.putIfAbsent(i, GlobalKey.new),
                  controller: widget.controller,
                  hit: _hits[i],
                  isSelected: i == clampedIndex,
                  use24Hour: use24Hour,
                  onHoverEnter: () {
                    if (selectedIndex != i) setState(() => selectedIndex = i);
                  },
                  onTap: () => _activateHit(_hits[i]),
                ),
            ],
          ),
        ).flexible,
      ],
    );
  }
}
