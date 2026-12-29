import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'model_picker_metadata.dart';

/// Builds the search bar, provider/family filter buttons, and animated fuzzy filter drawers
/// rendered at the top of [ModelPickerPopover].
Widget buildModelPickerHeader(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required TextEditingController queryController,
  required FocusNode queryFocus,
  required Map<String, String> providerNames,
  required List<MapEntry<String, int>> vendorCounts,
  required String providerFilter,
  required String vendorFilter,
  required String openFilterMenu,
  required int matchedCount,
  required int totalCount,
  required bool hasFilter,
  required String liveAnnouncement,
  required bool reduceMotionOverride,
  required bool showRefresh,
  required VoidCallback? onRefresh,
  required ValueChanged<String> onQueryChanged,
  required VoidCallback onQuerySubmitted,
  required VoidCallback onClearFilters,
  required ValueChanged<String> onToggleFilterMenu,
  required ValueChanged<String> onSelectProviderFilter,
  required ValueChanged<String> onSelectVendorFilter,
}) {
  final tr = l10n.t;
  Widget filterBtn(String id, String label) => EngravedButton(
    key: ValueKey('model_picker_${id}_filter'),
    label: label,
    compact: true,
    expanded: openFilterMenu == id,
    trailing: VSyncDisclosureChevron(
      open: openFilterMenu == id,
      vertical: true,
      color: theme.inkMuted,
      reduceMotionOverride: reduceMotionOverride,
    ),
    onPressed: () => onToggleFilterMenu(id),
  );

  Widget filterDrawer(
    String id,
    bool enabled,
    List<(String, String)> items,
    L10nKey placeholderKey,
    bool Function((String, String)) isSelected,
    ValueChanged<String> onSelect,
  ) => !enabled
      ? const SizedBox.shrink()
      : DisclosureReveal(
          open: openFilterMenu == id,
          reduceMotionOverride: reduceMotionOverride,
          childBuilder: (_) => BistreSpacing.only(t: 6).pad(
            VerticalFuzzyPicker<(String, String)>(
              searchFieldKey: ValueKey('model_picker_${id}_search'),
              items: items,
              maxHeight: 140,
              searchPlaceholder: tr(placeholderKey),
              labelOf: (item) => item.$2,
              searchFieldsOf: (item) => [item.$2],
              isSelected: isSelected,
              onSelected: (item) => onSelect(item.$1),
            ),
          ),
        );

  final showFilters = providerNames.length > 1 || vendorCounts.length >= 2;
  return BistreSpacing.steb(12, 10, 12, 6).pad(
    bistreColumn([
      BistreListboxLiveAnnouncement(announcement: liveAnnouncement),
      bistreRow(
        [
          QuillInput(
            key: const Key('model_picker_search'),
            controller: queryController,
            focusNode: queryFocus,
            placeholder: tr(L10nKey.chatModelSearch),
            semanticsLabel: tr(L10nKey.chatModelSearch),
            maxLines: 1,
            compact: true,
            submitOnEnter: false,
            leading: BistreUiIcon.search.glyph(13, theme.inkMuted),
            trailing: totalCount > 0
                ? BistreSpacing.only(e: 4).pad(
                    buildMatchCountReadout(
                      theme,
                      matched: matchedCount,
                      total: totalCount,
                      filtered: hasFilter,
                    ),
                  )
                : null,
            onSubmitted: onQuerySubmitted,
            onChanged: onQueryChanged,
          ).exp,
          if (hasFilter)
            AdaptiveTapTarget(
              child: bistreCloseButton(
                tr(L10nKey.settingsClearSearch),
                onClearFilters,
                dimension: 30,
              ),
            ),
          if (showRefresh)
            AdaptiveTapTarget(
              child: BistreIconButton(
                key: const Key('model_picker_refresh'),
                icon: BistreUiIcon.refresh,
                size: 13,
                dimension: 30,
                semanticsLabel: tr(L10nKey.chatModelRefresh),
                onPressed: onRefresh,
              ),
            ),
        ],
        spacing: 6,
        max: true,
      ),
      if (showFilters) ...[
        const SizedBox(height: 6),
        bistreRow([
          if (providerNames.length > 1)
            filterBtn(
              'provider',
              tr(L10nKey.modelsFilterProviderLabel, {
                'name':
                    providerNames[providerFilter] ??
                    tr(L10nKey.chatModelAllProviders),
              }),
            ).flexible,
          if (vendorCounts.length >= 2)
            filterBtn(
              'family',
              tr(L10nKey.modelsFilterFamilyLabel, {
                'name': vendorFilter.isEmpty
                    ? tr(L10nKey.chatModelAllFamilies)
                    : vendorFilter,
              }),
            ).flexible,
        ], spacing: 6),
        filterDrawer(
          'provider',
          providerNames.length > 1,
          [
            ('', tr(L10nKey.chatModelAllProviders)),
            for (final e in providerNames.entries) (e.key, e.value),
          ],
          L10nKey.modelsSearchProviders,
          (item) => providerFilter == item.$1,
          onSelectProviderFilter,
        ),
        filterDrawer(
          'family',
          vendorCounts.length >= 2,
          [
            ('', tr(L10nKey.chatModelAllFamilies)),
            for (final e in vendorCounts) (e.key, e.key),
          ],
          L10nKey.modelsSearchFamilies,
          (item) => vendorFilter.toLowerCase() == item.$1.toLowerCase(),
          onSelectVendorFilter,
        ),
      ],
    ]),
  );
}
