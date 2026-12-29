import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'global_search_hit_card.dart';

final RegExp _kCjkChar = RegExp(
  r'[\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF\uFF66-\uFF9F\u{20000}-\u{2CEAF}]',
  unicode: true,
);

/// Returns `true` when [query] meets minimum character length (2+ runes or 1 CJK rune).
bool canDispatchGlobalSearch(String query) =>
    query.runes.length >= 2 ||
    (query.runes.length == 1 && _kCjkChar.hasMatch(query));

/// Builds searchable vertical thread filter options across search hits and open chats.
List<(String?, String)> buildGlobalSearchThreadOptions(
  FolioController controller,
  List<EngineSearchHit> rawHits,
  BistreLocalizationController l10n,
) {
  final seen = <String, String>{};
  for (final h in rawHits) {
    seen.putIfAbsent(
      h.threadId,
      () => GlobalSearchHitCard.resolveHitTitle(controller, h, l10n),
    );
  }
  for (final th in controller.threads) {
    if (th.title.trim().isNotEmpty) {
      seen.putIfAbsent(th.id, th.title.trim);
    }
  }
  return <(String?, String)>[
    (null, l10n.t(L10nKey.sidebarScopeAll)),
    for (final e in seen.entries) (e.key, e.value),
  ];
}

/// Filter bar for [GlobalSearchModal] containing role, date-range, and
/// searchable thread pickers plus a live tabular match counter.
class GlobalSearchFilterBar extends StatelessWidget {
  const GlobalSearchFilterBar({
    super.key,
    required this.controller,
    required this.rawHits,
    required this.visibleHitCount,
    required this.clampedIndex,
    required this.showCount,
    required this.isRefreshing,
    required this.selectedRole,
    required this.selectedDays,
    required this.selectedThreadId,
    required this.hasActiveFilters,
    required this.onRoleChanged,
    required this.onDaysChanged,
    required this.onThreadChanged,
    required this.onClearFilters,
  });

  final FolioController controller;
  final List<EngineSearchHit> rawHits;
  final int visibleHitCount, clampedIndex;
  final bool showCount, isRefreshing, hasActiveFilters;
  final String? selectedRole, selectedThreadId;
  final int? selectedDays;
  final ValueChanged<String?> onRoleChanged, onThreadChanged;
  final ValueChanged<int?> onDaysChanged;
  final VoidCallback onClearFilters;

  Widget _filterDropdown<T>(
    String key,
    T? selected,
    List<(T?, String)> options,
    ValueChanged<T?> onChanged, {
    bool searchable = false,
    String? searchPlaceholder,
  }) => BistreDropdown<T?>(
    key: ValueKey(key),
    alignStart: true,
    quiet: true,
    active: selected != null,
    searchable: searchable,
    searchPlaceholder: searchPlaceholder,
    reduceMotionOverride: controller.reduceMotionOverride,
    semanticsLabel: options.first.$2,
    selected: selected,
    onSelected: onChanged,
    options: [
      for (final (v, label) in options)
        BistreDropdownOption(value: v, label: label),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final t = l10n.t;
    final threadOpts = buildGlobalSearchThreadOptions(
      controller,
      rawHits,
      l10n,
    );
    final counterLabel = isRefreshing
        ? t(L10nKey.asyncPanelLoading)
        : visibleHitCount == 0
        ? '0 / 0'
        : '${clampedIndex + 1} / $visibleHitCount';
    final barBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.02,
            darkDepth: 0.14,
          );
    final clearTone = BistreAccentOption.readableInk(
      theme.accentBrass,
      <Color>[barBg, theme.bgElevated],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return ColoredBox(
      color: barBg,
      child: BistreSpacing.steb(8, 6, 16, 6).pad(
        Row(
          key: const ValueKey('global_search_filter_bar'),
          spacing: BistreSpacing.s8,
          children: [
            bistreWrap(
              [
                _filterDropdown<String>(
                  'global_search_role_filter',
                  selectedRole,
                  [
                    (null, t(L10nKey.searchFilterAllRoles)),
                    ('user', t(L10nKey.shellRoleUser)),
                    ('assistant', t(L10nKey.shellRoleAssistant)),
                  ],
                  onRoleChanged,
                ),
                _filterDropdown<int>(
                  'global_search_date_filter',
                  selectedDays,
                  [
                    (null, t(L10nKey.searchFilterAnyTime)),
                    (7, t(L10nKey.searchFilterLast7Days)),
                    (30, t(L10nKey.searchFilterLast30Days)),
                    (90, t(L10nKey.searchFilterLast90Days)),
                  ],
                  onDaysChanged,
                ),
                if (threadOpts.length > 2)
                  _filterDropdown<String>(
                    'global_search_thread_filter',
                    selectedThreadId,
                    threadOpts,
                    onThreadChanged,
                    searchable: true,
                    searchPlaceholder: t(L10nKey.sidebarFilterPlaceholder),
                  ),
                if (hasActiveFilters)
                  BistreInteractive(
                    key: const ValueKey('global_search_clear_filters'),
                    semanticsLabel: t(L10nKey.searchFilterClear),
                    focusBorderRadius: BistreRadius.r6,
                    onTap: onClearFilters,
                    builder: (_, hovered, _) => DecoratedBox(
                      decoration: BoxDecoration(
                        color: hovered ? theme.hoverTint : null,
                        borderRadius: BorderRadius.circular(BistreRadius.r6),
                      ),
                      child: BistreSpacing.xy(8, 4).pad(
                        InkText.caption(
                          t(L10nKey.searchFilterClear),
                          color: clearTone,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
              ],
              spacing: 4,
              runSpacing: 4,
              center: true,
            ).exp,
            if (showCount)
              BistreLiveStatus(
                announcement: isRefreshing
                    ? t(L10nKey.asyncPanelLoading)
                    : t(L10nKey.shellSearchResults, {'count': visibleHitCount}),
                debounce: BistreLiveStatus.defaultDebounce,
                child: InkText.caption(
                  counterLabel,
                  color: theme.inkSecondary,
                  tabularFigures: true,
                  textDirection: isRefreshing ? null : TextDirection.ltr,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
