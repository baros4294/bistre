import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLedgerToolbar;
import '../shared/settings_rows.dart' show buildSettingsLedgerFilter;
import 'schedule_create_dialog.dart';
import 'schedule_ledger_row.dart';
import 'schedule_words.dart';

export 'schedule_ledger_row.dart' show ScheduleLedgerRow;

/// Filter values for [SharedScheduleList]'s vertical searchable cadence/status
/// dropdown.
enum ScheduleLedgerFilter {
  all,
  active,
  paused,
  failed,
  hourly,
  daily,
  weekdays,
  weekly,
  custom,
}

/// Shared scheduled-task ledger with modal creation used by
/// Settings > Agent > Schedules.
class SharedScheduleList extends StatefulWidget {
  const SharedScheduleList({
    super.key,
    required this.controller,
    required this.jobs,
    this.workspaceId = 'default',
    this.rowPadding = const EdgeInsetsDirectional.symmetric(
      horizontal: BistreSpacing.s4,
      vertical: BistreSpacing.s12,
    ),
    this.withDividers = false,
  });

  final FolioController controller;
  final List<EngineCronJob> jobs;
  final String workspaceId;
  final bool withDividers;
  final EdgeInsetsGeometry rowPadding;

  @override
  State<SharedScheduleList> createState() => _SharedScheduleListState();
}

class _SharedScheduleListState extends State<SharedScheduleList> {
  static const int _kSearchThreshold = 2;
  static const int _kVirtualizeThreshold = 12;

  final FocusNode _addBtnFocus = FocusNode();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'schedule_search');
  String _query = '';
  ScheduleLedgerFilter _filter = ScheduleLedgerFilter.all;
  late FuzzySearchIndex<EngineCronJob> _index;

  @override
  void initState() {
    super.initState();
    _rebuildIndex();
  }

  @override
  void didUpdateWidget(covariant SharedScheduleList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.jobs != widget.jobs) _rebuildIndex();
  }

  @override
  void dispose() {
    _searchFocus.dispose();
    _searchCtrl.dispose();
    _addBtnFocus.dispose();
    super.dispose();
  }

  void _rebuildIndex() {
    _index = FuzzySearchIndex<EngineCronJob>(
      widget.jobs,
      fieldsOf: (j) => <String>[j.name, j.prompt, j.scheduleExpr, j.lastStatus],
    );
  }

  void _clearSearch() {
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _filter = ScheduleLedgerFilter.all;
    });
  }

  static ScheduleLedgerFilter _cadenceBucket(String expr) {
    final norm = expr.trim().toLowerCase();
    if (norm == 'every 1h' || norm.startsWith('every ') && norm.endsWith('h')) {
      return ScheduleLedgerFilter.hourly;
    }
    final parts = norm.split(RegExp(r'\s+'));
    if (parts.length == 5) {
      if (parts[2] == '*' && parts[3] == '*' && parts[4] == '*') {
        return ScheduleLedgerFilter.daily;
      }
      if (parts[2] == '*' && parts[3] == '*' && parts[4] == '1-5') {
        return ScheduleLedgerFilter.weekdays;
      }
      if (parts[2] == '*' && parts[3] == '*' && parts[4] != '*') {
        return ScheduleLedgerFilter.weekly;
      }
    }
    return ScheduleLedgerFilter.custom;
  }

  bool _matchesFilter(EngineCronJob job) {
    final isFailed = ScheduleRunStatus.fromWire(job.lastStatus).isFailure;
    return switch (_filter) {
      ScheduleLedgerFilter.all => true,
      ScheduleLedgerFilter.active => job.enabled && !isFailed,
      ScheduleLedgerFilter.paused => !job.enabled,
      ScheduleLedgerFilter.failed => isFailed,
      ScheduleLedgerFilter.hourly ||
      ScheduleLedgerFilter.daily ||
      ScheduleLedgerFilter.weekdays ||
      ScheduleLedgerFilter.weekly ||
      ScheduleLedgerFilter.custom =>
        _cadenceBucket(job.scheduleExpr) == _filter,
    };
  }

  List<BistreDropdownOption<ScheduleLedgerFilter>> _filterOptions(
    BistreLocalizationController l,
  ) => <BistreDropdownOption<ScheduleLedgerFilter>>[
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.all,
      label: l.t(L10nKey.shortcutsSectionAll),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.active,
      label: l.t(L10nKey.sidebarScopeActive),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.paused,
      label: l.t(L10nKey.audioStatePaused),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.failed,
      label: l.t(L10nKey.automationsLastFailed),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.hourly,
      label: l.t(L10nKey.automationsPresetHourly),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.daily,
      label: l.t(L10nKey.automationsPresetDaily),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.weekdays,
      label: l.t(L10nKey.automationsPresetWeekdays),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.weekly,
      label: l.t(L10nKey.automationsPresetWeekly),
    ),
    BistreDropdownOption<ScheduleLedgerFilter>(
      value: ScheduleLedgerFilter.custom,
      label: l.t(L10nKey.automationsPresetCustom),
    ),
  ];

  Future<void> _openScheduleModal({EngineCronJob? initial}) async {
    await pushBistreModal(
      context,
      (onClose) => AddScheduleDialog(
        controller: widget.controller,
        workspaceId: widget.workspaceId,
        initial: initial,
        onClose: onClose,
      ),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    if (mounted) restoreFocusNextFrame(_addBtnFocus);
  }

  Widget _buildHeader(
    BistreThemeData t,
    BistreLocalizationController l, {
    required bool showSearch,
    required int visibleCount,
    required int totalCount,
  }) => BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
    SettingsLedgerToolbar(
      primaryAction: EngravedButton(
        key: const Key('schedule_add_open_btn'),
        focusNode: _addBtnFocus,
        label: l.t(L10nKey.projectWorkspaceAddSchedule),
        primary: true,
        compact: true,
        icon: BistreUiIcon.plus,
        iconColor: t.onAccentWax,
        onPressed: () => unawaited(_openScheduleModal()),
      ),
      showSearch: showSearch,
      searchController: _searchCtrl,
      searchFocusNode: _searchFocus,
      searchInputKey: const Key('schedule_search_input'),
      counterKey: const Key('schedule_match_count'),
      searchPlaceholder: l.t(L10nKey.automationsTitle),
      visibleCount: visibleCount,
      totalCount: totalCount,
      isFiltered:
          _query.trim().isNotEmpty || _filter != ScheduleLedgerFilter.all,
      onSearchChanged: (v) => setState(() => _query = v),
      onSearchClear: _clearSearch,
      filterBuilder: totalCount > 0
          ? (fullWidth) => buildSettingsLedgerFilter<ScheduleLedgerFilter>(
              key: const Key('schedule_filter_dropdown'),
              options: _filterOptions(l),
              selected: _filter,
              onSelected: (v) => setState(() => _filter = v),
              semanticsLabel: l.t(L10nKey.automationsPresetLabel),
              searchPlaceholder: l.t(
                L10nKey.automationsPresetSearchPlaceholder,
              ),
              active: _filter != ScheduleLedgerFilter.all,
              reduceMotionOverride: widget.controller.reduceMotionOverride,
              fullWidth: fullWidth,
            )
          : null,
    ),
  );

  Widget _buildRow(EngineCronJob job) => ScheduleLedgerRow(
    key: ValueKey<String>('schedule_row_${job.id}'),
    controller: widget.controller,
    job: job,
    rowPadding: widget.rowPadding,
    onEdit: () => unawaited(_openScheduleModal(initial: job)),
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final showSearch =
        widget.jobs.length >= _kSearchThreshold || _query.isNotEmpty;
    final trimmed = _query.trim();
    final searched = trimmed.isEmpty ? widget.jobs : _index.search(trimmed);
    final visible = _filter == ScheduleLedgerFilter.all
        ? searched
        : [
            for (final j in searched)
              if (_matchesFilter(j)) j,
          ];

    return bistreColumn([
      _buildHeader(
        t,
        l,
        showSearch: showSearch,
        visibleCount: visible.length,
        totalCount: widget.jobs.length,
      ),
      if (widget.withDividers) const FolioDivider(),
      if (widget.jobs.isEmpty)
        FolioEmptyState(
          key: const Key('schedules_empty_state'),
          icon: BistreUiIcon.refresh,
          title: l.t(L10nKey.automationsEmpty),
          actionLabel: l.t(L10nKey.projectWorkspaceAddSchedule),
          onAction: () => unawaited(_openScheduleModal()),
          padding: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24),
        )
      else if (visible.isEmpty)
        FolioEmptyState.compact(
          key: const Key('schedules_search_empty'),
          icon: BistreUiIcon.search,
          title: l.t(L10nKey.commonNoMatches),
          actionLabel: l.t(L10nKey.settingsClearSearch),
          onAction: _clearSearch,
          announce: true,
          padding: BistreSpacing.xy(BistreSpacing.s16, 20),
        )
      else if (visible.length > _kVirtualizeThreshold)
        SizedBox(
          height: 440,
          child: ScrollEdgeFade(
            fadeColor: t.bgCanvas,
            child: ListView.separated(
              key: const Key('schedules_virtualized_list'),
              padding: EdgeInsetsDirectional.zero,
              itemCount: visible.length,
              separatorBuilder: (_, _) => widget.withDividers
                  ? const FolioDivider()
                  : const SizedBox.shrink(),
              itemBuilder: (_, i) => _buildRow(visible[i]),
            ),
          ),
        )
      else
        for (var i = 0; i < visible.length; i++) ...[
          if (widget.withDividers && i > 0) const FolioDivider(),
          _buildRow(visible[i]),
        ],
    ]);
  }
}
