part of 'model_picker_popover.dart';

extension _ModelPickerHeaderAndList on _ModelPickerPopoverState {
  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required Map<String, String> providerNames,
    required List<MapEntry<String, int>> vendorCounts,
    required int matchedCount,
    required int totalCount,
    required bool hasFilter,
    required String liveAnnouncement,
    required String? refreshId,
    required ModelPickerOption? highlightedOption,
  }) {
    final tr = l10n.t;
    Widget filterBtn(
      String id,
      L10nKey labelKey,
      String name, {
      required bool active,
    }) => EngravedButton(
      key: ValueKey('model_picker_${id}_filter'),
      label: tr(labelKey, {'name': name}),
      compact: true,
      selected: active,
      expanded: _openFilterMenu == id,
      trailing: VSyncDisclosureChevron(
        open: _openFilterMenu == id,
        vertical: true,
        color: active ? theme.accentWax : theme.inkMuted,
        reduceMotionOverride: _ctrl.reduceMotionOverride,
      ),
      onPressed: () =>
          _mutate(() => _openFilterMenu = _openFilterMenu == id ? '' : id),
    ).flexible;

    Widget drawer(
      String id,
      List<(String, String, int)> Function() buildItems,
      L10nKey hint,
      bool Function((String, String, int)) selected,
    ) => DisclosureReveal(
      open: _openFilterMenu == id,
      reduceMotionOverride: _ctrl.reduceMotionOverride,
      childBuilder: (_) => BistreSpacing.only(t: 6).pad(
        BistreSearchableLedger<(String, String, int)>(
          searchFieldKey: ValueKey('model_picker_${id}_search'),
          items: buildItems(),
          maxHeight: 140,
          searchPlaceholder: tr(hint),
          labelOf: (item) => item.$2,
          searchFieldsOf: (item) => [item.$2],
          isSelected: selected,
          trailingOf: (item, isSelected) {
            final countText = InkText.caption(
              '${item.$3}',
              key: ValueKey(
                'model_picker_${id}_count_${item.$1.isEmpty ? 'all' : item.$1}',
              ),
              color: isSelected ? theme.accentWax : theme.inkMuted,
              tabularFigures: true,
              singleLine: true,
              textDirection: TextDirection.ltr,
            );
            if (!isSelected) return countText;
            return bistreRow([
              countText,
              BistreUiIcon.check.glyph(13, theme.accentWax),
            ], spacing: 6);
          },
          onSelected: (item) => _mutate(() {
            if (id == 'provider') {
              _providerFilter = item.$1;
              _vendorFilter = '';
            } else {
              _vendorFilter = item.$1;
            }
            _openFilterMenu = '';
            _highlightedOptionIdx = 0;
          }),
        ),
      ),
    );

    final multiProv = providerNames.length > 1;
    final multiFam = vendorCounts.length >= 2;
    return ColoredBox(
      color: folioRecessedFill(theme, host: theme.bgElevated),
      child: bistreColumn([
        BistreSpacing.steb(12, 10, 12, 8).pad(
          bistreColumn([
            BistreListboxLiveAnnouncement(announcement: liveAnnouncement),
            bistreRow(
              [
                BistreSearchField(
                  inputKey: const Key('model_picker_search'),
                  controller: _queryCtrl,
                  focusNode: _queryFocus,
                  placeholder: tr(L10nKey.chatModelSearch),
                  compact: true,
                  canvasBase: false,
                  submitOnEnter: false,
                  clearOnEscape: false,
                  counterText: totalCount > 0
                      ? (hasFilter
                            ? '$matchedCount / $totalCount'
                            : '$totalCount')
                      : null,
                  onClear: _clearFilters,
                  onSubmitted: () {
                    if (highlightedOption != null)
                      _selectOption(highlightedOption);
                  },
                  onChanged: (_) => _mutate(() {
                    _highlightedOptionIdx = 0;
                    _keyboardHighlight = true;
                  }),
                ).exp,
                if (hasFilter && _queryCtrl.text.isEmpty)
                  bistreCloseButton(
                    tr(L10nKey.settingsClearSearch),
                    _clearFilters,
                    dimension: 30,
                  ),
                if (refreshId != null)
                  BistreIconButton(
                    key: const Key('model_picker_refresh'),
                    icon: BistreUiIcon.refresh,
                    size: 13,
                    dimension: 30,
                    semanticsLabel: tr(L10nKey.chatModelRefresh),
                    onPressed: _ctrl.loadingModelsProviderId == refreshId
                        ? null
                        : () => unawaited(
                            _ctrl.providerCatalogController
                                .fetchModelsForProvider(
                                  refreshId,
                                  showErrorToast: true,
                                ),
                          ),
                  ),
              ],
              spacing: 6,
              max: true,
            ),
            if (multiProv || multiFam) ...[
              const SizedBox(height: 6),
              bistreRow(
                [
                  if (multiProv)
                    filterBtn(
                      'provider',
                      L10nKey.modelsFilterProviderLabel,
                      providerNames[_providerFilter] ??
                          tr(L10nKey.chatModelAllProviders),
                      active: _providerFilter.isNotEmpty,
                    ),
                  if (multiFam)
                    filterBtn(
                      'family',
                      L10nKey.modelsFilterFamilyLabel,
                      _vendorFilter.isEmpty
                          ? tr(L10nKey.chatModelAllFamilies)
                          : _vendorFilter,
                      active: _vendorFilter.isNotEmpty,
                    ),
                ],
                spacing: 6,
                max: true,
              ),
              if (multiProv)
                drawer(
                  'provider',
                  () {
                    final live = _catalogIndex.providerMatchCounts(
                      query: _queryCtrl.text.trim(),
                    );
                    return [
                      ('', tr(L10nKey.chatModelAllProviders), live.total),
                      for (final e in providerNames.entries)
                        (e.key, e.value, live.byProvider[e.key] ?? 0),
                    ];
                  },
                  L10nKey.modelsSearchProviders,
                  (i) => _providerFilter == i.$1,
                ),
              if (multiFam)
                drawer(
                  'family',
                  () {
                    final live = _catalogIndex.vendorMatchCounts(
                      query: _queryCtrl.text.trim(),
                      providerFilter: _providerFilter,
                    );
                    return [
                      ('', tr(L10nKey.chatModelAllFamilies), live.total),
                      for (final e in vendorCounts)
                        (e.key, e.key, live.byVendor[e.key.toLowerCase()] ?? 0),
                    ];
                  },
                  L10nKey.modelsSearchFamilies,
                  (i) => _vendorFilter.toLowerCase() == i.$1.toLowerCase(),
                ),
            ],
          ]),
        ),
        const FolioDivider(),
      ]),
    );
  }

  Widget _buildModelSliver(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required List<ModelPickerListItem> items,
    required List<int> optIdx,
    required int hlIdx,
    required bool wideLedger,
    required bool showProviderBadge,
    required double rowMinHeight,
    required bool Function(ModelPickerOption) isActive,
  }) => SliverPadding(
    padding: BistreSpacing.steb(12, 2, 12, 8),
    sliver: SliverList.separated(
      itemCount: items.length,
      separatorBuilder: (_, _) => const FolioDivider(),
      itemBuilder: (_, i) => switch (items[i]) {
        ModelPickerSectionItem(
          :final title,
          :final sectionKey,
          :final provider,
          :final count,
        ) =>
          buildModelPickerSectionHeader(
            theme,
            title,
            key: ValueKey('model_picker_section_$sectionKey'),
            provider: provider,
            count: count,
          ),
        ModelPickerOptionItem(:final option) => buildModelPickerOptionRow(
          theme,
          l10n,
          option,
          selected: isActive(option),
          highlighted: _keyboardHighlight && i == hlIdx,
          wideLedger: wideLedger,
          showProviderBadge: showProviderBadge,
          minHeight: rowMinHeight,
          isFavorite: _ctrl.catalog.isFavoriteModel(
            option.provider.id,
            option.modelId,
          ),
          onHoverChanged: (inside) {
            if (!inside) return;
            final pos = optIdx.indexOf(i);
            if (pos >= 0 &&
                (_highlightedOptionIdx != pos || _keyboardHighlight)) {
              _mutate(() {
                _highlightedOptionIdx = pos;
                _keyboardHighlight = false;
              });
            }
          },
          onToggleFavorite: () => unawaited(
            _ctrl.modelCatalogController.toggleFavoriteModel(
              option.provider.id,
              option.modelId,
            ),
          ),
          onSelect: () => _selectOption(option),
        ),
      },
    ),
  );
}
