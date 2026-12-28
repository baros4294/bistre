import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_loading_shimmer.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/search_vector_glyphs.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart' show SettingsControllerListenerMixin;
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_search.dart' show SettingsDisclosureIds;
import 'diagnostic_log_parser.dart';

export 'settings_mobile_card.dart' show MobileSettingsCard;

/// Displays runtime metadata and diagnostic logs in Settings > Data.
/// Renders 1 px horizontal dividers, tabular monospace metrics, 24-hour
/// timestamps, a vertical searchable severity/subsystem dropdown, inline fuzzy
/// search, and copy, export, refresh, and two-press clear actions.
class DiagnosticLogCard extends StatefulWidget {
  const DiagnosticLogCard({super.key, required this.controller});

  final FolioController controller;

  @override
  State<DiagnosticLogCard> createState() => _DiagnosticLogCardState();
}

class _DiagnosticLogCardState extends State<DiagnosticLogCard>
    with SettingsControllerListenerMixin<DiagnosticLogCard> {
  bool _expanded = false, _loading = false;
  String _logText = '';
  DiagnosticLogFilter _filter = DiagnosticLogFilter.all;
  String _query = '';
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  String _parsedSignature = '';
  ParsedDiagnosticReport _parsed = const ParsedDiagnosticReport(
    metadata: <String, String>{},
    entries: <DiagnosticLogEntry>[],
  );
  FuzzySearchIndex<DiagnosticLogEntry>? _entryIndex;

  @override
  Listenable get listenedController => widget.controller;

  @override
  void onListenedControllerChanged() {
    if (mounted) _maybeExpandForSearch();
  }

  @override
  void initState() {
    super.initState();
    _maybeExpandForSearch(fromInit: true);
  }

  @override
  void didUpdateWidget(covariant DiagnosticLogCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _maybeExpandForSearch();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _maybeExpandForSearch({bool fromInit = false}) {
    if (widget.controller.prefs.pendingSettingsDisclosureId !=
            SettingsDisclosureIds.diagnosticLog ||
        _expanded) {
      return;
    }
    if (fromInit) {
      _expanded = true;
    } else {
      setState(() => _expanded = true);
    }
    unawaited(_refresh());
  }

  ParsedDiagnosticReport _ensureParsed(BistreLocalizationController l10n) {
    final sig = '${l10n.activeLocale}|${l10n.use24HourClock}|$_logText';
    if (_entryIndex != null && _parsedSignature == sig) return _parsed;
    _parsed = parseDiagnosticLogReport(_logText, l10n);
    _parsedSignature = sig;
    _entryIndex = FuzzySearchIndex<DiagnosticLogEntry>(
      _parsed.entries,
      fieldsOf: (e) => <String>[e.message, e.subsystem, e.timestamp, e.rawLine],
    );
    return _parsed;
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final report = await widget.controller.sessionOpsController
          .buildDebugLogReport();
      if (!mounted) return;
      setState(() => _logText = report);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggle() async {
    final next = !_expanded;
    setState(() => _expanded = next);
    if (next) await _refresh();
  }

  Future<void> _copy() async {
    await widget.controller.sessionOpsController.copyDebugLog();
    if (_expanded && mounted) await _refresh();
  }

  Future<void> _exportLog() async {
    final l10n = BistreLocalizations.of(context);
    final report = _logText.isNotEmpty
        ? _logText
        : await widget.controller.sessionOpsController.buildDebugLogReport();
    if (!mounted) return;
    await widget.controller.threadTransferController.saveFileWithOutcome(
      title: l10n.t(L10nKey.settingsDiagExportLog),
      defaultName: 'bistre-diagnostics.log',
      filterLabel: l10n.t(L10nKey.settingsStorageAppLogTitle),
      filterSpec: '*.log',
      writeToPath: (path) async {
        await File(path).writeAsString(report);
        return true;
      },
      okKey: L10nKey.toastExported,
    );
  }

  Future<void> _clear() async {
    await widget.controller.sessionOpsController.clearDebugLog();
    if (mounted) await _refresh();
  }

  void _clearSearch() {
    _searchCtrl.clear();
    setState(() => _query = '');
    _searchFocus.requestFocus();
  }

  Color _severityColor(BistreThemeData theme, DiagnosticLogSeverity severity) {
    if (theme.reducedEffects) return theme.borderControl;
    return switch (severity) {
      DiagnosticLogSeverity.error => theme.statusErr,
      DiagnosticLogSeverity.warn => theme.statusWarn,
      DiagnosticLogSeverity.info => theme.accentBrass,
    };
  }

  Widget _buildMetadataStrip(
    BistreThemeData theme,
    Map<String, String> metadata,
  ) {
    final rubricColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return SettingsRubricRow(
      rubricKey: const Key('diagnostic_log_rubric'),
      rubricColor: rubricColor,
      padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 0, 6),
      rubricInset: 4,
      child: metadata.isEmpty
          ? InkText.caption(
              BistreLocalizations.of(context).t(L10nKey.settingsDiagEmptyLog),
              color: theme.inkMuted,
            )
          : bistreWrap(
              [
                for (final entry in metadata.entries)
                  SettingsLtrMetricText(
                    '${entry.key}=${entry.value}',
                    color: theme.inkSecondary,
                  ),
              ],
              spacing: 12,
              runSpacing: 4,
              center: true,
            ),
    );
  }

  Widget _buildFilterControls(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required Map<DiagnosticLogFilter, int> counts,
    required int matched,
    required int total,
  }) {
    final ctrl = widget.controller;
    final dropdown = BistreDropdown<DiagnosticLogFilter>(
      key: const Key('diagnostic_log_filter'),
      selected: _filter,
      searchable: true,
      expand: true,
      quiet: true,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      semanticsLabel: l10n.t(L10nKey.settingsDiagFilterLabel),
      searchPlaceholder: l10n.t(L10nKey.settingsDiagSearchPlaceholder),
      onSelected: (next) => setState(() => _filter = next),
      options: [
        for (final filter in DiagnosticLogFilter.values)
          BistreDropdownOption<DiagnosticLogFilter>(
            value: filter,
            label: diagnosticFilterLabel(l10n, filter),
            badge: '${counts[filter] ?? 0}',
          ),
      ],
    );
    final searchField = _buildSearchField(
      theme,
      l10n,
      matched: matched,
      total: total,
    );
    final stack = isPhoneWidth(context) || textScaleOf(context) >= 1.3;
    if (stack) {
      return bistreColumn([dropdown, searchField], spacing: BistreSpacing.s8);
    }
    return bistreRow(
      [SizedBox(width: 196, child: dropdown), searchField.exp],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  Widget _buildSearchField(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int matched,
    required int total,
  }) {
    final placeholder = l10n.t(L10nKey.settingsDiagSearchPlaceholder);
    return ListenableBuilder(
      listenable: _searchFocus,
      builder: (_, child) {
        final focused = _searchFocus.hasFocus;
        final fill = theme.reducedEffects
            ? theme.bgSurface
            : theme.recessedSurfaceOn(
                theme.bgElevated,
                lightDepth: focused ? 0.025 : 0.04,
                darkDepth: focused ? 0.16 : 0.24,
              );
        final border = focused
            ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
            : (theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline);
        return DecoratedBox(
          decoration: bistreBox(
            color: fill,
            radius: BistreRadius.control,
            borderColor: border,
            borderWidth: focused && theme.reducedEffects ? 1.5 : 1.0,
          ),
          child: child,
        );
      },
      child: BistreSpacing.xy(10, 6).pad(
        bistreRow([
          SearchLensGlyph(
            active: _query.isNotEmpty || _searchFocus.hasFocus,
            size: 14,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
          ),
          const SizedBox(width: 8),
          QuillInput(
            key: const Key('diagnostic_log_search'),
            controller: _searchCtrl,
            focusNode: _searchFocus,
            placeholder: placeholder,
            semanticsLabel: placeholder,
            maxLines: 1,
            submitOnEnter: false,
            frameless: true,
            showFocusBorder: false,
            onChanged: (q) => setState(() => _query = q),
            onSubmitted: () {},
          ).exp,
          if (_query.isNotEmpty)
            BistreIconButton(
              key: const Key('diagnostic_log_search_clear'),
              iconBuilder: (c) => SearchClearGlyph(color: c),
              dimension: 24,
              semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
              onPressed: _clearSearch,
            ),
          const SizedBox(width: 6),
          InkText.caption(
            '$matched / $total',
            key: const Key('diagnostic_log_count'),
            color: theme.inkMuted,
            tabularFigures: true,
            textDirection: TextDirection.ltr,
            singleLine: true,
          ),
        ], max: true),
      ),
    );
  }

  Widget _buildLedgerBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<DiagnosticLogEntry> entries,
  ) {
    if (_loading && _logText.isEmpty) {
      return FolioLoadingShimmer(
        reduceMotionOverride: widget.controller.reduceMotionOverride,
      );
    }
    if (entries.isEmpty) {
      return BistreSpacing.xy(4, 12).pad(
        InkText.caption(
          _query.trim().isNotEmpty || _filter != DiagnosticLogFilter.all
              ? l10n.t(L10nKey.commonNoMatches)
              : l10n.t(L10nKey.settingsDiagEmptyLog),
          color: theme.inkMuted,
        ),
      );
    }
    return RepaintBoundary(
      child: SingleChildScrollView(
        child: BistreSelectableRegion(
          child: bistreColumn([
            for (var i = 0; i < entries.length; i++) ...[
              if (i > 0) const FolioDivider(),
              _DiagnosticLogEntryRow(
                entry: entries[i],
                railColor: _severityColor(theme, entries[i].severity),
              ),
            ],
          ]),
        ),
      ).constrain(maxHeight: 260),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final parsed = _ensureParsed(l10n);
    final counts = diagnosticFilterCounts(parsed.entries);
    final filtered = _entryIndex!.search(
      _query,
      where: (e) => matchesDiagnosticFilter(e, _filter),
    );

    return bistreColumn([
      BistreSettingRow(
        anchorKey: 'updates.diagnostic_log',
        label: l10n.t(L10nKey.settingsStorageAppLogTitle),
        trailing: bistreWrap(
          [
            SettingsQuietActionButton(
              key: const Key('diagnostic_log_copy_btn'),
              label: l10n.t(L10nKey.settingsStorageAppLogCopy),
              confirmedLabel: l10n.t(L10nKey.chatActionCopied),
              icon: BistreUiIcon.copy,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              onPressed: _copy,
            ),
            EngravedButton(
              key: const Key('diagnostic_log_toggle_btn'),
              label: l10n.t(
                _expanded
                    ? L10nKey.settingsStorageAppLogHide
                    : L10nKey.settingsStorageAppLogShow,
              ),
              compact: true,
              borderless: true,
              quiet: true,
              expanded: _expanded,
              trailing: VSyncDisclosureChevron(
                open: _expanded,
                vertical: true,
                color: theme.inkMuted,
                reduceMotionOverride: ctrl.reduceMotionOverride,
              ),
              onPressed: () => unawaited(_toggle()),
            ),
          ],
          spacing: 4,
          center: true,
        ),
      ),
      DisclosureReveal(
        open: _expanded,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: BistreSpacing.steb(BistreSpacing.s16, 0, BistreSpacing.s16, 14)
            .pad(
              bistreColumn([
                const FolioDivider(),
                if (_loading)
                  LiveHairlineActivityRule(
                    color: theme.accentBrass,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                  ),
                _buildMetadataStrip(theme, parsed.metadata),
                const FolioDivider(),
                _buildFilterControls(
                  context,
                  theme,
                  l10n,
                  counts: counts,
                  matched: filtered.length,
                  total: parsed.entries.length,
                ),
                const FolioDivider(),
                _buildLedgerBody(theme, l10n, filtered),
                const FolioDivider(),
                bistreWrap(
                  [
                    SettingsQuietActionButton(
                      label: l10n.t(L10nKey.settingsStorageRefreshFiles),
                      icon: BistreUiIcon.refresh,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onPressed: _loading ? null : _refresh,
                    ),
                    SettingsQuietActionButton(
                      key: const Key('diagnostic_log_export_btn'),
                      label: l10n.t(L10nKey.settingsDiagExportLog),
                      confirmedLabel: l10n.t(L10nKey.toastExported),
                      icon: BistreUiIcon.download,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onPressed: _loading ? null : _exportLog,
                    ),
                    BistreSettingAnchor(
                      anchorKey: 'updates.diagnostic_log_clear',
                      borderRadius: BistreRadius.control,
                      child: BistreTwoPressConfirmButton.labeled(
                        key: const Key('diagnostic_log_clear_btn'),
                        label: l10n.t(L10nKey.settingsStorageAppLogClear),
                        confirmLabel: l10n.t(
                          L10nKey.settingsAgentShellAllowlistClearConfirm,
                        ),
                        confirmSemanticsLabel: l10n.t(
                          L10nKey.settingsStorageAppLogClearConfirm,
                        ),
                        enabled: !_loading,
                        onConfirmed: () => unawaited(_clear()),
                      ),
                    ),
                  ],
                  spacing: 6,
                  center: true,
                ),
              ], spacing: 8),
            ),
      ),
    ]);
  }
}

class _DiagnosticLogEntryRow extends StatelessWidget {
  const _DiagnosticLogEntryRow({required this.entry, required this.railColor});

  final DiagnosticLogEntry entry;
  final Color railColor;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Stack(
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 4, 6),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: bistreColumn(
              [
                bistreWrap(
                  [
                    if (entry.timestamp.isNotEmpty)
                      InkText.caption(
                        entry.timestamp,
                        color: theme.inkMuted,
                        tabularFigures: true,
                        singleLine: true,
                      ),
                    InkText.caption(
                      entry.subsystem,
                      color: theme.reducedEffects
                          ? theme.inkPrimary
                          : railColor,
                      fontWeight: FontWeight.w600,
                      singleLine: true,
                    ),
                  ],
                  spacing: 8,
                  runSpacing: 2,
                  center: true,
                ),
                InkText(
                  entry.message,
                  role: InkTextRole.codeBlock,
                  color: theme.inkSecondary,
                ),
              ],
              spacing: 2,
              start: true,
            ),
          ),
        ),
        PositionedDirectional(
          start: 0,
          top: 4,
          bottom: 4,
          width: 2,
          child: ColoredBox(color: railColor),
        ),
      ],
    );
  }
}
