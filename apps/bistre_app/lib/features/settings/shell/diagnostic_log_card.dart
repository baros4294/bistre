import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_activity_indicators.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart' show SettingsControllerListenerMixin;
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_search.dart' show SettingsDisclosureIds;
import 'diagnostic_log_ledger.dart';
import 'diagnostic_log_parser.dart';

export 'settings_mobile_card.dart' show MobileSettingsCard;

/// Displays runtime metadata and virtualized diagnostic logs in Settings > Data.
class DiagnosticLogCard extends StatefulWidget {
  const DiagnosticLogCard({super.key, required this.controller});

  final FolioController controller;

  @override
  State<DiagnosticLogCard> createState() => _DiagnosticLogCardState();
}

class _DiagnosticLogCardState extends State<DiagnosticLogCard>
    with SettingsControllerListenerMixin<DiagnosticLogCard> {
  bool _expanded = false, _loading = false;
  String _logText = '', _query = '', _parsedSignature = '';
  DiagnosticLogFilter _filter = DiagnosticLogFilter.all;
  TextEditingController? _searchCtrl;
  FocusNode? _searchFocus;

  ParsedDiagnosticReport _parsed = const ParsedDiagnosticReport(
    metadata: <String, String>{},
    entries: <DiagnosticLogEntry>[],
  );
  FuzzySearchIndex<DiagnosticLogEntry>? _entryIndex;

  @override
  Listenable get listenedController => widget.controller.stores.panes;

  TextEditingController _ensureSearchCtrl() =>
      _searchCtrl ??= TextEditingController();

  FocusNode _ensureSearchFocus() => _searchFocus ??= FocusNode();

  void _clearParsedLog() {
    _searchCtrl?.clear();
    _logText = '';
    _query = '';
    _parsedSignature = '';
    _parsed = const ParsedDiagnosticReport(
      metadata: <String, String>{},
      entries: <DiagnosticLogEntry>[],
    );
    _entryIndex = null;
  }

  void _releaseExpandedState() {
    _clearParsedLog();
    _searchCtrl?.dispose();
    _searchCtrl = null;
    _searchFocus?.dispose();
    _searchFocus = null;
  }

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
    _releaseExpandedState();
    super.dispose();
  }

  void _maybeExpandForSearch({bool fromInit = false}) {
    if (widget.controller.prefs.pendingSettingsDisclosureId !=
            SettingsDisclosureIds.diagnosticLog ||
        _expanded) {
      return;
    }
    fromInit ? _expanded = true : setState(() => _expanded = true);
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
      if (mounted) setState(() => _logText = report);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggle() async {
    final next = !_expanded;
    setState(() {
      _expanded = next;
      if (!next) _clearParsedLog();
    });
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

  Widget _actionButton(
    BistreLocalizationController l10n,
    L10nKey labelKey,
    BistreUiIcon icon,
    Future<void> Function()? onTap, {
    Key? key,
    L10nKey? confirmedKey,
  }) => SettingsQuietActionButton(
    key: key,
    label: l10n.t(labelKey),
    confirmedLabel: confirmedKey == null ? null : l10n.t(confirmedKey),
    icon: icon,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    onPressed: onTap,
  );

  Widget _buildFooterActions(BistreLocalizationController l10n) => bistreWrap(
    [
      _actionButton(
        l10n,
        L10nKey.settingsStorageRefreshFiles,
        BistreUiIcon.refresh,
        _loading ? null : _refresh,
      ),
      _actionButton(
        l10n,
        L10nKey.settingsDiagExportLog,
        BistreUiIcon.download,
        _loading ? null : _exportLog,
        key: const Key('diagnostic_log_export_btn'),
        confirmedKey: L10nKey.toastExported,
      ),
      BistreSettingAnchor(
        anchorKey: 'updates.diagnostic_log_clear',
        borderRadius: BistreRadius.control,
        child: BistreTwoPressConfirmButton.labeled(
          key: const Key('diagnostic_log_clear_btn'),
          label: l10n.t(L10nKey.settingsStorageAppLogClear),
          confirmLabel: l10n.t(L10nKey.settingsAgentShellAllowlistClearConfirm),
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
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    return bistreColumn([
      BistreSettingRow(
        anchorKey: 'updates.diagnostic_log',
        label: l10n.t(L10nKey.settingsStorageAppLogTitle),
        trailing: bistreWrap(
          [
            _actionButton(
              l10n,
              L10nKey.settingsStorageAppLogCopy,
              BistreUiIcon.copy,
              _copy,
              key: const Key('diagnostic_log_copy_btn'),
              confirmedKey: L10nKey.chatActionCopied,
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
        childBuilder: (_) {
          final parsed = _ensureParsed(l10n);
          final filtered = _entryIndex!.search(
            _query,
            where: (e) => matchesDiagnosticFilter(e, _filter),
          );
          final searchCtrl = _ensureSearchCtrl();
          final searchFocus = _ensureSearchFocus();
          return BistreSpacing.steb(
            BistreSpacing.s16,
            0,
            BistreSpacing.s16,
            14,
          ).pad(
            bistreColumn([
              const FolioDivider(),
              if (_loading)
                FolioProgressBar(
                  progress: -1,
                  height: 2.0,
                  borderless: true,
                  color: theme.accentBrass,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                ),
              DiagnosticLogLedger(
                metadata: parsed.metadata,
                entries: filtered,
                counts: diagnosticFilterCounts(parsed.entries),
                totalEntries: parsed.entries.length,
                filter: _filter,
                query: _query,
                loading: _loading,
                hasRawLog: _logText.isNotEmpty,
                searchController: searchCtrl,
                searchFocus: searchFocus,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onFilterChanged: (next) => setState(() => _filter = next),
                onQueryChanged: (q) => setState(() => _query = q),
                onClearSearch: () {
                  searchCtrl.clear();
                  setState(() => _query = '');
                  searchFocus.requestFocus();
                },
              ),
              const FolioDivider(),
              _buildFooterActions(l10n),
            ], spacing: 8),
          );
        },
      ),
    ]);
  }
}
