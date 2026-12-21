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

class _GlobalSearchModalState extends State<GlobalSearchModal> {
  static const Duration _kDebounce = Duration(milliseconds: 120);

  late final TextEditingController _queryController = TextEditingController(
    text: widget.initialQuery,
  );
  final FocusNode _queryFocus = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _itemKeys = {};

  String? _selectedProjectId;
  String? _selectedRole;
  int? _selectedDays;
  List<EngineSearchHit> _hits = const [];
  int _selectedIndex = 0;
  int _searchSeq = 0;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _queryFocus.requestFocus();
    });
    if (widget.initialQuery.trim().isNotEmpty) unawaited(_runSearch());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _queryController.dispose();
    _queryFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _clearHits() => setState(() {
    _hits = const <EngineSearchHit>[];
    _selectedIndex = 0;
  });

  void _scheduleSearch() {
    _debounce?.cancel();
    if (_queryController.text.trim().isEmpty) {
      _searchSeq++;
      _clearHits();
      return;
    }
    _debounce = Timer(_kDebounce, () => unawaited(_runSearch()));
  }

  Future<void> _runSearch() async {
    _debounce?.cancel();
    final q = _queryController.text.trim();
    final seq = ++_searchSeq;
    if (q.isEmpty) {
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
      _selectedIndex = 0;
    });
  }

  void _selectAndReveal(int index) {
    setState(() => _selectedIndex = index);
    ensurePaletteItemVisible(
      contextOf: () => context,
      itemKey: _itemKeys[index],
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
  }

  void _activateHit(EngineSearchHit hit) {
    final q = _queryController.text.trim();
    widget.onClose();
    widget.onSelectHit(hit, q);
  }

  Widget _filterChip(String label, bool selected, VoidCallback apply) =>
      InkChip(
        label: label,
        selected: selected,
        onSelected: () {
          setState(apply);
          unawaited(_runSearch());
        },
      );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final clampedIndex = _hits.isEmpty
        ? 0
        : _selectedIndex.clamp(0, _hits.length - 1);
    return PaletteModalFrame(
      onDismiss: widget.onClose,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onKeyEvent: (_, event) => handlePaletteKeyEvent(
        event: event,
        editingValue: _queryController.value,
        itemCount: _hits.length,
        selectedIndex: clampedIndex,
        onSelect: _selectAndReveal,
        onActivate: () => _activateHit(_hits[clampedIndex]),
      ),
      topPadding: 56,
      maxWidth: 640,
      maxHeight: 540,
      children: [
        _buildSearchHeader(theme, l10n, clampedIndex),
        const FolioDivider(),
        _buildFilterBar(l10n, ctrl),
        const FolioDivider(),
        Flexible(
          child: _buildResultsBody(context, theme, l10n, ctrl, clampedIndex),
        ),
      ],
    );
  }

  Widget _buildSearchHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int clampedIndex,
  ) => Padding(
    padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 10, 12),
    child: Row(
      children: [
        BistreIcon(BistreUiIcon.search, size: 16, color: theme.accentBrass),
        const SizedBox(width: BistreSpacing.s12),
        Expanded(
          child: QuillInput(
            controller: _queryController,
            focusNode: _queryFocus,
            placeholder: l10n.t(L10nKey.searchGlobalPlaceholder),
            semanticsLabel: l10n.t(L10nKey.searchGlobalTitle),
            maxLines: 1,
            submitOnEnter: false,
            frameless: true,
            onSubmitted: () {
              if (_hits.isNotEmpty) _activateHit(_hits[clampedIndex]);
            },
            onChanged: (_) => _scheduleSearch(),
          ),
        ),
        BistreIconButton(
          icon: BistreUiIcon.close,
          size: 14,
          dimension: 28,
          semanticsLabel: l10n.t(L10nKey.shellClose),
          onPressed: widget.onClose,
        ),
      ],
    ),
  );

  Widget _buildFilterBar(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final projects = ctrl.projects;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 8, 14, 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (projects.isNotEmpty) ...[
            _filterChip(
              l10n.t(L10nKey.searchFilterAllProjects),
              _selectedProjectId == null,
              () => _selectedProjectId = null,
            ),
            for (final p in projects)
              _filterChip(
                p.name,
                _selectedProjectId == p.id,
                () => _selectedProjectId = _selectedProjectId == p.id
                    ? null
                    : p.id,
              ),
          ],
          _filterChip(
            l10n.t(L10nKey.searchFilterAllRoles),
            _selectedRole == null,
            () => _selectedRole = null,
          ),
          for (final (roleId, key) in const [
            ('user', L10nKey.shellRoleUser),
            ('assistant', L10nKey.shellRoleAssistant),
          ])
            _filterChip(
              l10n.t(key),
              _selectedRole == roleId,
              () => _selectedRole = _selectedRole == roleId ? null : roleId,
            ),
          for (final (days, key) in const [
            (null, L10nKey.searchFilterAnyTime),
            (7, L10nKey.searchFilterLast7Days),
            (30, L10nKey.searchFilterLast30Days),
            (90, L10nKey.searchFilterLast90Days),
          ])
            _filterChip(
              l10n.t(key),
              _selectedDays == days,
              () => _selectedDays = _selectedDays == days ? null : days,
            ),
        ],
      ),
    );
  }

  Widget _buildResultsBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    int clampedIndex,
  ) {
    if (_queryController.text.trim().isEmpty) {
      return Padding(
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
        child: InkText.compact(
          l10n.t(L10nKey.searchEmptyPrompt),
          color: theme.inkMuted,
          textAlign: TextAlign.center,
        ),
      );
    }
    final statusLabel = l10n.t(L10nKey.shellSearchResults, {
      'count': _hits.length,
    });
    if (_hits.isEmpty) {
      return BistreLiveStatus.text(
        statusLabel,
        role: InkTextRole.bodyCompact,
        color: theme.inkMuted,
        textAlign: TextAlign.center,
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
        debounce: BistreLiveStatus.defaultDebounce,
      );
    }
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BistreLiveStatus.text(
          statusLabel,
          color: theme.inkMuted,
          padding: const EdgeInsetsDirectional.fromSTEB(14, 6, 14, 2),
          debounce: BistreLiveStatus.defaultDebounce,
        ),
        Flexible(
          child: ScrollEdgeFade.singleChild(
            fadeColor: theme.bgElevated,
            controller: _scrollCtrl,
            padding: const EdgeInsetsDirectional.fromSTEB(8, 4, 8, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < _hits.length; i++)
                  GlobalSearchHitCard(
                    key: _itemKeys.putIfAbsent(i, GlobalKey.new),
                    controller: ctrl,
                    hit: _hits[i],
                    isSelected: i == clampedIndex,
                    use24Hour: use24Hour,
                    onHoverEnter: () {
                      if (_selectedIndex != i) {
                        setState(() => _selectedIndex = i);
                      }
                    },
                    onTap: () => _activateHit(_hits[i]),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
