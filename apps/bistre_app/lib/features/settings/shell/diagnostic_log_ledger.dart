import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/folio_loading_shimmer.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../shared/settings_ledger_widgets.dart';
import 'diagnostic_log_parser.dart';

/// Filter controls, metadata strip, and virtualized entry ledger for
/// [DiagnosticLogCard].
class DiagnosticLogLedger extends StatelessWidget {
  const DiagnosticLogLedger({
    super.key,
    required this.metadata,
    required this.entries,
    required this.counts,
    required this.totalEntries,
    required this.filter,
    required this.query,
    required this.loading,
    required this.hasRawLog,
    required this.searchController,
    required this.searchFocus,
    required this.reduceMotionOverride,
    required this.onFilterChanged,
    required this.onQueryChanged,
    required this.onClearSearch,
  });

  final Map<String, String> metadata;
  final List<DiagnosticLogEntry> entries;
  final Map<DiagnosticLogFilter, int> counts;
  final int totalEntries;
  final DiagnosticLogFilter filter;
  final String query;
  final bool loading;
  final bool hasRawLog;
  final TextEditingController searchController;
  final FocusNode searchFocus;
  final bool reduceMotionOverride;
  final ValueChanged<DiagnosticLogFilter> onFilterChanged;
  final ValueChanged<String> onQueryChanged;
  final VoidCallback onClearSearch;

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
    BistreLocalizationController l10n,
  ) => Padding(
    key: const Key('diagnostic_log_rubric'),
    padding: const EdgeInsetsDirectional.fromSTEB(0, 6, 0, 6),
    child: metadata.isEmpty
        ? InkText.caption(
            l10n.t(L10nKey.settingsDiagEmptyLog),
            color: theme.inkMuted,
          )
        : bistreWrap(
            [
              for (final e in metadata.entries)
                SettingsLtrMetricText(
                  '${e.key}=${e.value}',
                  color: theme.inkSecondary,
                ),
            ],
            spacing: 12,
            runSpacing: 4,
            center: true,
          ),
  );

  Widget _buildSearchField(BistreLocalizationController l10n) {
    final placeholder = l10n.t(L10nKey.settingsDiagSearchPlaceholder);
    return BistreSearchField(
      inputKey: const Key('diagnostic_log_search'),
      counterKey: const Key('diagnostic_log_count'),
      controller: searchController,
      focusNode: searchFocus,
      placeholder: placeholder,
      semanticsLabel: placeholder,
      clearSemanticsLabel: l10n.t(L10nKey.settingsClearSearch),
      counterText: '${entries.length} / $totalEntries',
      compact: true,
      onChanged: onQueryChanged,
      onClear: onClearSearch,
    );
  }

  Widget _buildFilterControls(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final dropdown = BistreDropdown<DiagnosticLogFilter>(
      key: const Key('diagnostic_log_filter'),
      selected: filter,
      searchable: true,
      expand: true,
      quiet: true,
      reduceMotionOverride: reduceMotionOverride,
      semanticsLabel: l10n.t(L10nKey.settingsDiagFilterLabel),
      searchPlaceholder: l10n.t(L10nKey.settingsDiagSearchPlaceholder),
      onSelected: onFilterChanged,
      options: [
        for (final f in DiagnosticLogFilter.values)
          BistreDropdownOption<DiagnosticLogFilter>(
            value: f,
            label: diagnosticFilterLabel(l10n, f),
            badge: '${counts[f] ?? 0}',
          ),
      ],
    );
    final searchField = _buildSearchField(l10n);
    if (isPhoneWidth(context) ||
        MediaQuery.textScalerOf(context).scale(1.0) >= 1.3) {
      return bistreColumn([dropdown, searchField], spacing: BistreSpacing.s8);
    }
    return bistreRow(
      [SizedBox(width: 196, child: dropdown), searchField.exp],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  Widget _buildEntryRow(BistreThemeData theme, DiagnosticLogEntry entry) {
    final railColor = _severityColor(theme, entry.severity);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(0, 6, 4, 6),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: bistreColumn(
          [
            bistreWrap(
              [
                if (entry.timestamp.isNotEmpty)
                  SettingsLtrMetricText(entry.timestamp, color: theme.inkMuted),
                InkText.caption(
                  entry.subsystem,
                  color: theme.reducedEffects ? theme.inkPrimary : railColor,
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
    );
  }

  Widget _buildBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    if (loading && !hasRawLog) {
      return FolioLoadingShimmer(reduceMotionOverride: reduceMotionOverride);
    }
    if (entries.isEmpty) {
      final hasFilter =
          query.trim().isNotEmpty || filter != DiagnosticLogFilter.all;
      return BistreSpacing.xy(4, 12).pad(
        InkText.caption(
          l10n.t(
            hasFilter ? L10nKey.commonNoMatches : L10nKey.settingsDiagEmptyLog,
          ),
          color: theme.inkMuted,
        ),
      );
    }
    final listHeight =
        (entries.length * 56.0 * MediaQuery.textScalerOf(context).scale(1.0))
            .clamp(64.0, 260.0);
    return RepaintBoundary(
      child: SizedBox(
        height: listHeight,
        child: ScrollEdgeFade(
          fadeColor: theme.bgCanvas,
          child: BistreSelectableRegion(
            child: ListView.separated(
              padding: EdgeInsets.zero,
              itemCount: entries.length,
              separatorBuilder: (_, _) => const FolioDivider(),
              itemBuilder: (_, i) => _buildEntryRow(theme, entries[i]),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return bistreColumn([
      _buildMetadataStrip(theme, l10n),
      const FolioDivider(),
      _buildFilterControls(context, theme, l10n),
      const FolioDivider(),
      _buildBody(context, theme, l10n),
    ], spacing: 8);
  }
}
