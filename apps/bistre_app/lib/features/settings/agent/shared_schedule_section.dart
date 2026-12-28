import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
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
import '../shared/settings_rows.dart' show buildSettingsLedgerFilter;
import 'schedule_create_dialog.dart';
import 'schedule_ledger_row.dart';

export 'schedule_ledger_row.dart' show ScheduleLedgerRow;

/// Filter values for [SharedScheduleList]'s vertical searchable cadence/status
/// dropdown.
abstract final class ScheduleLedgerFilter {
  static const String all = 'all';
  static const String active = 'active';
  static const String paused = 'paused';
  static const String failed = 'failed';
  static const String hourly = 'hourly';
  static const String daily = 'daily';
  static const String weekdays = 'weekdays';
  static const String weekly = 'weekly';
  static const String custom = 'custom';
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
  String _filter = ScheduleLedgerFilter.all;
  bool _searchFocused = false;
  late FuzzySearchIndex<EngineCronJob> _index;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onSearchFocus);
    _rebuildIndex();
  }

  @override
  void didUpdateWidget(covariant SharedScheduleList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.jobs != widget.jobs) _rebuildIndex();
  }

  @override
  void dispose() {
    _searchFocus
      ..removeListener(_onSearchFocus)
      ..dispose();
    _searchCtrl.dispose();
    _addBtnFocus.dispose();
    super.dispose();
  }

  void _onSearchFocus() {
    if (_searchFocused != _searchFocus.hasFocus && mounted) {
      setState(() => _searchFocused = _searchFocus.hasFocus);
    }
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

  static bool _isFailed(String status) {
    final norm = status.trim().toLowerCase();
    return norm.isNotEmpty &&
        norm != 'idle' &&
        norm != 'triggered' &&
        norm != 'started' &&
        norm != 'completed' &&
        norm != 'succeeded' &&
        norm != 'success' &&
        norm != 'ok';
  }

  static String _cadenceBucket(String expr) {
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

  bool _matchesFilter(EngineCronJob job) => switch (_filter) {
    ScheduleLedgerFilter.all => true,
    ScheduleLedgerFilter.active => job.enabled && !_isFailed(job.lastStatus),
    ScheduleLedgerFilter.paused => !job.enabled,
    ScheduleLedgerFilter.failed => _isFailed(job.lastStatus),
    ScheduleLedgerFilter.hourly ||
    ScheduleLedgerFilter.daily ||
    ScheduleLedgerFilter.weekdays ||
    ScheduleLedgerFilter.weekly ||
    ScheduleLedgerFilter.custom => _cadenceBucket(job.scheduleExpr) == _filter,
    _ => true,
  };

  List<BistreDropdownOption<String>> _filterOptions(
    BistreLocalizationController l,
  ) => <BistreDropdownOption<String>>[
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.all,
      label: l.t(L10nKey.shortcutsSectionAll),
    ),
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.active,
      label: l.t(L10nKey.sidebarScopeActive),
    ),
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.paused,
      label: l.t(L10nKey.audioStatePaused),
    ),
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.failed,
      label: l.t(L10nKey.automationsLastFailed),
    ),
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.hourly,
      label: l.t(L10nKey.automationsPresetHourly),
    ),
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.daily,
      label: l.t(L10nKey.automationsPresetDaily),
    ),
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.weekdays,
      label: l.t(L10nKey.automationsPresetWeekdays),
    ),
    BistreDropdownOption<String>(
      value: ScheduleLedgerFilter.weekly,
      label: l.t(L10nKey.automationsPresetWeekly),
    ),
    BistreDropdownOption<String>(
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
  }) {
    final searchFill = _searchFocused || t.reducedEffects
        ? t.bgElevated
        : t.recessedSurfaceOn(t.bgCanvas, lightDepth: 0.045);
    final searchBorder = _searchFocused
        ? t.accentBrass
        : (t.reducedEffects ? t.borderControl : t.borderHairline);
    final isFiltering =
        _query.trim().isNotEmpty || _filter != ScheduleLedgerFilter.all;
    return BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
      bistreColumn([
        SizedBox(
          width: double.infinity,
          child: bistreWrap(
            [
              AdaptiveTapTarget(
                child: EngravedButton(
                  key: const Key('schedule_add_open_btn'),
                  focusNode: _addBtnFocus,
                  label: l.t(L10nKey.projectWorkspaceAddSchedule),
                  primary: true,
                  compact: true,
                  icon: BistreUiIcon.plus,
                  iconColor: t.onAccentWax,
                  onPressed: () => unawaited(_openScheduleModal()),
                ),
              ),
              if (totalCount > 0)
                bistreWrap(
                  [
                    buildSettingsLedgerFilter<String>(
                      key: const Key('schedule_filter_dropdown'),
                      options: _filterOptions(l),
                      selected: _filter,
                      onSelected: (v) => setState(() => _filter = v),
                      semanticsLabel: l.t(L10nKey.automationsPresetLabel),
                      searchPlaceholder: l.t(
                        L10nKey.automationsPresetSearchPlaceholder,
                      ),
                      active: _filter != ScheduleLedgerFilter.all,
                      reduceMotionOverride:
                          widget.controller.reduceMotionOverride,
                    ),
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: InkText.caption(
                        isFiltering
                            ? '$visibleCount / $totalCount'
                            : '$totalCount',
                        key: const Key('schedule_match_count'),
                        color: t.inkMuted,
                        fontWeight: FontWeight.w600,
                        tabularFigures: true,
                        singleLine: true,
                      ),
                    ),
                  ],
                  spacing: BistreSpacing.s8,
                  runSpacing: BistreSpacing.s4,
                  center: true,
                ),
            ],
            spacing: BistreSpacing.s12,
            runSpacing: BistreSpacing.s8,
            alignment: WrapAlignment.spaceBetween,
            center: true,
          ),
        ),
        if (showSearch)
          EaseDecoration(
            decoration: bistreBox(
              color: searchFill,
              radius: BistreRadius.control,
              borderColor: searchBorder,
              borderWidth: 1,
            ),
            child: BistreSpacing.xy(10, 6).pad(
              bistreRow([
                BistreUiIcon.search.glyph(
                  13,
                  _searchFocused ? t.accentBrass : t.inkMuted,
                ),
                const SizedBox(width: 8),
                QuillInput(
                  key: const Key('schedule_search_input'),
                  controller: _searchCtrl,
                  focusNode: _searchFocus,
                  placeholder: l.t(L10nKey.automationsTitle),
                  semanticsLabel: l.t(L10nKey.automationsTitle),
                  maxLines: 1,
                  submitOnEnter: false,
                  frameless: true,
                  compact: true,
                  onChanged: (v) => setState(() => _query = v),
                  onSubmitted: () {},
                ).exp,
                if (_query.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  bistreCloseButton(
                    l.t(L10nKey.settingsClearSearch),
                    _clearSearch,
                    size: 12,
                    dimension: 24,
                  ),
                ],
              ], max: true),
            ),
          ),
      ], spacing: 10),
    );
  }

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
        BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24).pad(
          Center(
            heightFactor: 1,
            child: InkText.compact(
              l.t(L10nKey.automationsEmpty),
              key: const Key('schedules_empty_state'),
              color: t.inkMuted,
            ),
          ),
        )
      else if (visible.isEmpty)
        FolioEmptyState.compact(
          key: const Key('schedules_search_empty'),
          icon: BistreUiIcon.search,
          title: l.t(L10nKey.commonNoMatches),
          actionLabel: l.t(L10nKey.settingsClearSearch),
          onAction: _clearSearch,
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
