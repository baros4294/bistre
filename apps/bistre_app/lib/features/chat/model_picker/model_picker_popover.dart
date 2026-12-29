import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../composer/thinking_control.dart';
import 'model_picker_metadata.dart';
import 'model_picker_unconfigured_footer.dart';

/// Cross-provider searchable model picker popover for ready providers, with
/// virtualized hairline-separated rows, keyboard navigation, and tabular match counts.
class ModelPickerPopover extends StatefulWidget {
  const ModelPickerPopover({
    super.key,
    required this.controller,
    required this.link,
    required this.onDismiss,
    this.anchorKey,
    this.verticalAnchorContext,
    this.onModelSelected,
    this.preferBelow = true,
  });

  final FolioController controller;
  final LayerLink link;
  final GlobalKey? anchorKey;
  final BuildContext? verticalAnchorContext;
  final VoidCallback onDismiss;
  final void Function(String providerId, String modelId)? onModelSelected;
  final bool preferBelow;

  @override
  State<ModelPickerPopover> createState() => _ModelPickerPopoverState();
}

class _ModelPickerPopoverState extends State<ModelPickerPopover> {
  final _queryCtrl = TextEditingController();
  final _queryFocus = FocusNode(debugLabel: 'model_picker_search');
  final _reasoningFocus = FocusNode(debugLabel: 'model_picker_reasoning');
  final _listScroll = ScrollController();
  String _providerFilter = '', _vendorFilter = '', _openFilterMenu = '';
  String _cachedOptionsKey = '';
  bool _unconfiguredOpen = false, _keyboardHighlight = false;
  int _highlightedOptionIdx = 0;
  List<ModelPickerOption> _cachedOptions = const [];
  FuzzySearchIndex<ModelPickerOption>? _cachedIndex;

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.controller.modelCatalogController.loadCachedModelsForProviders(),
    );
    unawaited(widget.controller.modelCatalogController.loadModelPickerPrefs());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _openFilterMenu.isEmpty && _queryFocus.canRequestFocus) {
        _queryFocus.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    _queryFocus.dispose();
    _reasoningFocus.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  List<ModelPickerOption> _ensureOptionsAndIndex(FolioController ctrl) {
    final keyBuf = StringBuffer();
    final ready = [
      for (final p in ctrl.providers)
        if (p.isReady) (p, ctrl.modelsForProvider(p.id)),
    ];
    for (final (p, loaded) in ready) {
      final def = p.defaultModel.trim();
      final defCat = loaded.isEmpty && def.isNotEmpty
          ? ctrl.catalog.catalogInfoFor(p.id, def)
          : null;
      keyBuf
        ..write(
          '${p.id}:$def:${modelCatalogSignature(defCat)}:${loaded.length}:',
        )
        ..writeAll(
          loaded.map(
            (m) =>
                '${m.id}=${modelCatalogSignature(m.catalog ?? ctrl.catalog.catalogInfoFor(p.id, m.id))}',
          ),
          ',',
        )
        ..write('|');
    }
    final sig = keyBuf.toString();
    if (_cachedIndex != null && _cachedOptionsKey == sig) return _cachedOptions;
    ModelPickerOption makeOpt(
      EngineProvider p,
      String id,
      EngineModelCatalogInfo? c,
    ) => (
      provider: p,
      modelId: id,
      vendorGroup: id.contains('/') ? id.split('/').first.trim() : '',
      catalog: c,
    );
    final out = <ModelPickerOption>[
      for (final (p, loaded) in ready)
        if (loaded.isNotEmpty)
          for (final m in loaded)
            makeOpt(
              p,
              m.id,
              m.catalog ?? ctrl.catalog.catalogInfoFor(p.id, m.id),
            )
        else if (p.defaultModel.trim() case final def when def.isNotEmpty)
          makeOpt(p, def, ctrl.catalog.catalogInfoFor(p.id, def)),
    ];
    _cachedOptions = out;
    _cachedOptionsKey = sig;
    _cachedIndex = FuzzySearchIndex<ModelPickerOption>(
      out,
      fieldsOf: (o) => <String>[
        o.modelId,
        o.provider.name,
        o.vendorGroup,
        ...capabilitySearchTokens(o.catalog),
      ],
    );
    return out;
  }

  void _selectOption(ModelPickerOption opt) {
    widget.onDismiss();
    if (widget.onModelSelected case final onSelected?) {
      unawaited(
        widget.controller.recordRecentModel(opt.provider.id, opt.modelId),
      );
      onSelected(opt.provider.id, opt.modelId);
      return;
    }
    unawaited(
      widget.controller.providerCatalogController.setActiveProviderAndModel(
        opt.provider.id,
        opt.modelId,
        forOpenChat: true,
      ),
    );
  }

  KeyEventResult _handleKey(
    KeyEvent event,
    List<ModelPickerListItem> listItems,
    List<int> optionItemIndices,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_openFilterMenu.isNotEmpty) {
        setState(() => _openFilterMenu = '');
      } else {
        widget.onDismiss();
      }
      return KeyEventResult.handled;
    }
    if (_openFilterMenu.isNotEmpty ||
        _reasoningFocus.hasFocus ||
        optionItemIndices.isEmpty) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.enter &&
        !isImeComposing(_queryCtrl.value)) {
      final safe = _highlightedOptionIdx.clamp(0, optionItemIndices.length - 1);
      final item = listItems[optionItemIndices[safe]];
      if (item is ModelPickerOptionItem) _selectOption(item.option);
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedOptionIdx,
      itemCount: optionItemIndices.length,
      allowHomeEnd: _queryCtrl.text.isEmpty,
      allowRepeat: true,
      composingValue: _queryCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    setState(() {
      _highlightedOptionIdx = next;
      _keyboardHighlight = true;
    });
    BistreListboxScroll.revealScrollIndex(
      context,
      _listScroll,
      index: optionItemIndices[next],
      itemCount: listItems.length,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    return KeyEventResult.handled;
  }

  Widget _filterButton(String menuId, String label, BistreThemeData theme) =>
      EngravedButton(
        key: ValueKey('model_picker_${menuId}_filter'),
        label: label,
        compact: true,
        expanded: _openFilterMenu == menuId,
        trailing: VSyncDisclosureChevron(
          open: _openFilterMenu == menuId,
          vertical: true,
          color: theme.inkMuted,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        ),
        onPressed: () => setState(
          () => _openFilterMenu = _openFilterMenu == menuId ? '' : menuId,
        ),
      );

  Widget _filterDrawer(
    String menuId,
    bool enabled,
    List<(String, String)> items,
    String placeholder,
    bool Function((String, String)) isSelected,
    ValueChanged<(String, String)> onSelected,
  ) {
    if (_openFilterMenu != menuId || !enabled) return const SizedBox.shrink();
    return Padding(
      padding: BistreSpacing.only(t: 6),
      child: VerticalFuzzyPicker<(String, String)>(
        searchFieldKey: ValueKey('model_picker_${menuId}_search'),
        items: items,
        maxHeight: 140,
        searchPlaceholder: placeholder,
        labelOf: (item) => item.$2,
        searchFieldsOf: (item) => <String>[item.$2],
        isSelected: isSelected,
        onSelected: onSelected,
      ),
    );
  }

  void _clearFilters() => setState(() {
    _queryCtrl.clear();
    _providerFilter = _vendorFilter = _openFilterMenu = '';
    _highlightedOptionIdx = 0;
  });

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        ctrl = widget.controller;
    final usableHeight =
        (MediaQuery.sizeOf(context).height -
                MediaQuery.viewInsetsOf(context).bottom -
                MediaQuery.paddingOf(context).top -
                96)
            .clamp(180.0, 520.0);
    return BistreAnchoredPopover(
      anchorContext: widget.anchorKey?.currentContext ?? context,
      verticalAnchorContext: widget.verticalAnchorContext,
      link: widget.link,
      onDismiss: widget.onDismiss,
      preferredWidth: 460,
      borderRadius: BistreRadius.r10,
      preferredMaxHeight: usableHeight,
      preferBelow: widget.preferBelow,
      padding: EdgeInsetsDirectional.zero,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: ListenableBuilder(
        listenable: ctrl.stores.modelPicker,
        builder: (ctx, _) => _buildPopoverBody(ctx, theme, l10n, ctrl),
      ),
    );
  }

  Widget _buildPopoverBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t,
        activeProvId = ctrl.activeProvider?.id ?? '',
        activeModelId = ctrl.activeModelId;
    final allOptions = _ensureOptionsAndIndex(ctrl),
        readyProviders = ctrl.providers.where((p) => p.isReady).toList(),
        unconfigured = ctrl.providers.where((p) => !p.isReady).toList();
    final providerNames = {
      for (final o in allOptions) o.provider.id: o.provider.name,
    };
    final vendorMap = <String, int>{};
    for (final o in allOptions) {
      if ((_providerFilter.isEmpty || o.provider.id == _providerFilter) &&
          o.vendorGroup.isNotEmpty) {
        vendorMap[o.vendorGroup] = (vendorMap[o.vendorGroup] ?? 0) + 1;
      }
    }
    final vendorCounts = vendorMap.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final query = _queryCtrl.text.trim(),
        vendorLower = _vendorFilter.toLowerCase();
    final matched = _cachedIndex!.search(
      query,
      where: (o) =>
          (_providerFilter.isEmpty || o.provider.id == _providerFilter) &&
          (vendorLower.isEmpty || o.vendorGroup.toLowerCase() == vendorLower),
    );
    bool isActive(ModelPickerOption o) =>
        o.provider.id == activeProvId && o.modelId == activeModelId;
    final listItems = buildGroupedModelPickerItems(
      matched: matched,
      query: query,
      favorites: ctrl.catalog.favoriteModels,
      recents: ctrl.catalog.recentModels,
      isActive: isActive,
      l10n: l10n,
    );
    final optionItemIndices = <int>[
      for (var i = 0; i < listItems.length; i++)
        if (listItems[i] is ModelPickerOptionItem) i,
    ];
    final safeOptIdx = optionItemIndices.isEmpty
        ? 0
        : _highlightedOptionIdx.clamp(0, optionItemIndices.length - 1);
    final highlightedListIdx = optionItemIndices.isEmpty
        ? -1
        : optionItemIndices[safeOptIdx];
    final highlightedOption = highlightedListIdx >= 0
        ? (listItems[highlightedListIdx] as ModelPickerOptionItem).option
        : null;
    final hasActiveFilter =
        _queryCtrl.text.isNotEmpty ||
        _providerFilter.isNotEmpty ||
        _vendorFilter.isNotEmpty;
    final showFilters = providerNames.length > 1 || vendorCounts.length >= 2;
    final rowMinHeight =
        (isTouchViewport(context) || isCompactViewport(context)) ? 44.0 : 36.0;
    final refreshTargetId = _providerFilter.isNotEmpty
        ? _providerFilter
        : (activeProvId.isNotEmpty &&
              readyProviders.any((p) => p.id == activeProvId))
        ? activeProvId
        : readyProviders.firstOrNull?.id;
    final refreshBtn = refreshTargetId == null
        ? null
        : AdaptiveTapTarget(
            child: BistreIconButton(
              key: const Key('model_picker_refresh'),
              icon: BistreUiIcon.refresh,
              size: 13,
              dimension: 30,
              semanticsLabel: tr(L10nKey.chatModelRefresh),
              onPressed: ctrl.loadingModelsProviderId == refreshTargetId
                  ? null
                  : () => unawaited(
                      ctrl.fetchModelsForProvider(
                        refreshTargetId,
                        showErrorToast: true,
                      ),
                    ),
            ),
          );

    final topControls = Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 6),
      child: bistreColumn([
        BistreListboxLiveAnnouncement(
          announcement: _keyboardHighlight
              ? (highlightedOption?.modelId ?? '')
              : '',
        ),
        bistreRow(
          [
            QuillInput(
              key: const Key('model_picker_search'),
              controller: _queryCtrl,
              focusNode: _queryFocus,
              placeholder: tr(L10nKey.chatModelSearch),
              semanticsLabel: tr(L10nKey.chatModelSearch),
              maxLines: 1,
              compact: true,
              submitOnEnter: false,
              leading: BistreUiIcon.search.glyph(13, theme.inkMuted),
              trailing: allOptions.isNotEmpty
                  ? Padding(
                      padding: BistreSpacing.only(e: 4),
                      child: buildMatchCountReadout(
                        theme,
                        matched: matched.length,
                        total: allOptions.length,
                        filtered: hasActiveFilter,
                      ),
                    )
                  : null,
              onSubmitted: () {
                if (highlightedOption != null) {
                  _selectOption(highlightedOption);
                }
              },
              onChanged: (_) => setState(() {
                _highlightedOptionIdx = 0;
                _keyboardHighlight = true;
              }),
            ).exp,
            if (hasActiveFilter)
              AdaptiveTapTarget(
                child: bistreCloseButton(
                  tr(L10nKey.settingsClearSearch),
                  _clearFilters,
                  dimension: 30,
                ),
              ),
            ?refreshBtn,
          ],
          spacing: 6,
          max: true,
        ),
        if (showFilters) ...[
          const SizedBox(height: 6),
          bistreRow([
            if (providerNames.length > 1)
              _filterButton(
                'provider',
                tr(L10nKey.modelsFilterProviderLabel, {
                  'name':
                      providerNames[_providerFilter] ??
                      tr(L10nKey.chatModelAllProviders),
                }),
                theme,
              ).flexible,
            if (vendorCounts.length >= 2)
              _filterButton(
                'family',
                tr(L10nKey.modelsFilterFamilyLabel, {
                  'name': _vendorFilter.isEmpty
                      ? tr(L10nKey.chatModelAllFamilies)
                      : _vendorFilter,
                }),
                theme,
              ).flexible,
          ], spacing: 6),
          _filterDrawer(
            'provider',
            providerNames.length > 1,
            [
              ('', tr(L10nKey.chatModelAllProviders)),
              for (final e in providerNames.entries) (e.key, e.value),
            ],
            tr(L10nKey.modelsSearchProviders),
            (item) => _providerFilter == item.$1,
            (item) => setState(() {
              _providerFilter = item.$1;
              _vendorFilter = _openFilterMenu = '';
              _highlightedOptionIdx = 0;
            }),
          ),
          _filterDrawer(
            'family',
            vendorCounts.length >= 2,
            [
              ('', tr(L10nKey.chatModelAllFamilies)),
              for (final e in vendorCounts) (e.key, e.key),
            ],
            tr(L10nKey.modelsSearchFamilies),
            (item) => _vendorFilter.toLowerCase() == item.$1.toLowerCase(),
            (item) => setState(() {
              _vendorFilter = item.$1;
              _openFilterMenu = '';
              _highlightedOptionIdx = 0;
            }),
          ),
        ],
      ]),
    );

    final footerControls = bistreColumn([
      if (_openFilterMenu.isEmpty &&
          widget.onModelSelected == null &&
          supportsThinkingForModel(ctrl.catalog.modelInfo)) ...[
        const FolioDivider(),
        Padding(
          padding: BistreSpacing.xy(12, 8),
          child: Focus(
            focusNode: _reasoningFocus,
            canRequestFocus: false,
            skipTraversal: true,
            child: KeyedSubtree(
              key: const Key('model_picker_reasoning_row'),
              child: ThinkingEffortPicker(
                value: ctrl.settings.reasoningEffort,
                compact: true,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                disabledLevels: ctrl.disabledThinkingLevels,
                onChanged: (v) => unawaited(ctrl.setReasoningEffort(v)),
              ),
            ),
          ),
        ),
      ],
      const FolioDivider(),
      Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 12, 8),
        child: bistreColumn([
          if (unconfigured.isNotEmpty) ...[
            buildModelPickerUnconfiguredFooter(
              theme,
              l10n,
              providers: unconfigured,
              open: _unconfiguredOpen,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              onToggle: () =>
                  setState(() => _unconfiguredOpen = !_unconfiguredOpen),
              onSelectProvider: (p) {
                widget.onDismiss();
                ctrl.openSettingsAt(
                  SettingsTab.providers,
                  sectionKey: 'provider',
                  providerId: p.id,
                );
              },
            ),
            const SizedBox(height: BistreSpacing.s4),
          ],
          buildManageProvidersRow(
            theme,
            label: l10n.t(L10nKey.settingsTabProviders),
            onTap: () {
              widget.onDismiss();
              ctrl.openSettings();
            },
          ),
        ]),
      ),
    ]);

    final emptyState = Padding(
      padding: BistreSpacing.xy(12, 4),
      child: FolioEmptyState.compact(
        icon: query.isEmpty ? BistreUiIcon.server : BistreUiIcon.search,
        title: query.isEmpty
            ? tr(L10nKey.providerStatusNotConnected)
            : tr(L10nKey.chatModelNoMatches, {'query': query}),
        actionLabel: hasActiveFilter ? tr(L10nKey.settingsClearSearch) : null,
        actionKey: hasActiveFilter
            ? const ValueKey<String>('model_picker_empty_clear')
            : null,
        onAction: hasActiveFilter ? _clearFilters : null,
        announce: true,
        padding: BistreSpacing.xy(2, 10),
      ),
    );
    Widget buildList(bool unified) => ListView.separated(
      key: const Key('model_picker_list'),
      controller: unified ? null : _listScroll,
      shrinkWrap: unified || listItems.length <= 12,
      physics: unified ? const NeverScrollableScrollPhysics() : null,
      padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 12, 4),
      itemCount: listItems.length,
      separatorBuilder: (_, _) => const FolioDivider(),
      itemBuilder: (_, i) => switch (listItems[i]) {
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
          provider: option.provider,
          modelId: option.modelId,
          selected: isActive(option),
          highlighted: _keyboardHighlight && i == highlightedListIdx,
          showProviderBadge: providerNames.length > 1,
          storesReplies:
              providerMayStoreReplies(option.provider) &&
              option.provider.useServerStateCache,
          catalog: option.catalog,
          minHeight: rowMinHeight,
          isFavorite: ctrl.catalog.isFavoriteModel(
            option.provider.id,
            option.modelId,
          ),
          onHoverChanged: (inside) {
            if (!inside) return;
            final pos = optionItemIndices.indexOf(i);
            if (pos >= 0 &&
                (_highlightedOptionIdx != pos || _keyboardHighlight)) {
              setState(() {
                _highlightedOptionIdx = pos;
                _keyboardHighlight = false;
              });
            }
          },
          onToggleFavorite: () => unawaited(
            ctrl.modelCatalogController.toggleFavoriteModel(
              option.provider.id,
              option.modelId,
            ),
          ),
          onSelect: () => _selectOption(option),
        ),
      },
    );
    final highScale = MediaQuery.textScalerOf(context).scale(1) >= 1.75;
    final body = LayoutBuilder(
      builder: (_, box) {
        final useUnifiedScroll =
            highScale || _openFilterMenu.isNotEmpty || box.maxHeight < 320;
        final listWidget = buildList(useUnifiedScroll);
        if (useUnifiedScroll) {
          return SingleChildScrollView(
            controller: _listScroll,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                topControls,
                if (_openFilterMenu.isEmpty)
                  if (listItems.isEmpty) emptyState else listWidget,
                footerControls,
              ],
            ),
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            topControls,
            if (listItems.isEmpty)
              emptyState
            else
              Flexible(
                child: ConstrainedBox(
                  key: const Key('model_picker_list_bounds'),
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ScrollEdgeFade(
                    fadeColor: theme.bgElevated,
                    child: listWidget,
                  ),
                ),
              ),
            footerControls,
          ],
        );
      },
    );

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleKey(event, listItems, optionItemIndices),
      child: body,
    );
  }
}

/// Whether a provider may keep replies on its servers (the picker's storage badge). Dialect
/// ids are core's (`google_gemini`, never `gemini`: the badge never showed for Gemini).
bool providerMayStoreReplies(EngineProvider p) =>
    !p.isLocal &&
    (p.dialect == 'openai' ||
        p.dialect == 'google_gemini' ||
        p.useServerStateCache);
