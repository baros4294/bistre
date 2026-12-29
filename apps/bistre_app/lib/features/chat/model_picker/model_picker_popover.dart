import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../composer/thinking_control.dart';
import 'model_picker_header.dart';
import 'model_picker_metadata.dart';
import 'model_picker_unconfigured_footer.dart';

export 'model_picker_metadata.dart' show providerMayStoreReplies;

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
  final _catalogIndex = ModelPickerCatalogIndex();
  String _providerFilter = '', _vendorFilter = '', _openFilterMenu = '';
  bool _unconfiguredOpen = false, _keyboardHighlight = false;
  int _highlightedOptionIdx = 0;

  FolioController get _ctrl => widget.controller;

  @override
  void initState() {
    super.initState();
    unawaited(_ctrl.modelCatalogController.loadCachedModelsForProviders());
    unawaited(_ctrl.modelCatalogController.loadModelPickerPrefs());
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

  void _selectOption(ModelPickerOption opt) {
    widget.onDismiss();
    if (widget.onModelSelected case final onSelected?) {
      unawaited(_ctrl.recordRecentModel(opt.provider.id, opt.modelId));
      onSelected(opt.provider.id, opt.modelId);
      return;
    }
    unawaited(
      _ctrl.providerCatalogController.setActiveProviderAndModel(
        opt.provider.id,
        opt.modelId,
        forOpenChat: true,
      ),
    );
  }

  void _clearFilters() => setState(() {
    _queryCtrl.clear();
    _providerFilter = _vendorFilter = _openFilterMenu = '';
    _highlightedOptionIdx = 0;
  });

  KeyEventResult _handleKey(
    KeyEvent event,
    List<ModelPickerListItem> listItems,
    List<int> optionIdx,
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
        optionIdx.isEmpty) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.enter &&
        !isImeComposing(_queryCtrl.value)) {
      final item =
          listItems[optionIdx[_highlightedOptionIdx.clamp(
            0,
            optionIdx.length - 1,
          )]];
      if (item is ModelPickerOptionItem) _selectOption(item.option);
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedOptionIdx,
      itemCount: optionIdx.length,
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
      index: optionIdx[next],
      itemCount: listItems.length,
      reduceMotionOverride: _ctrl.reduceMotionOverride,
    );
    return KeyEventResult.handled;
  }

  Widget _buildFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<EngineProvider> unconfigured,
  ) => bistreColumn([
    if (_openFilterMenu.isEmpty &&
        widget.onModelSelected == null &&
        supportsThinkingForModel(_ctrl.catalog.modelInfo)) ...[
      const FolioDivider(),
      BistreSpacing.xy(12, 8).pad(
        Focus(
          focusNode: _reasoningFocus,
          canRequestFocus: false,
          skipTraversal: true,
          child: KeyedSubtree(
            key: const Key('model_picker_reasoning_row'),
            child: ThinkingEffortPicker(
              value: _ctrl.settings.reasoningEffort,
              compact: true,
              reduceMotionOverride: _ctrl.reduceMotionOverride,
              disabledLevels: _ctrl.disabledThinkingLevels,
              onChanged: (v) => unawaited(_ctrl.setReasoningEffort(v)),
            ),
          ),
        ),
      ),
    ],
    const FolioDivider(),
    BistreSpacing.steb(12, 4, 12, 8).pad(
      bistreColumn([
        if (unconfigured.isNotEmpty) ...[
          buildModelPickerUnconfiguredFooter(
            theme,
            l10n,
            providers: unconfigured,
            open: _unconfiguredOpen,
            reduceMotionOverride: _ctrl.reduceMotionOverride,
            onToggle: () =>
                setState(() => _unconfiguredOpen = !_unconfiguredOpen),
            onSelectProvider: (p) {
              widget.onDismiss();
              _ctrl.openSettingsAt(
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
            _ctrl.openSettings();
          },
        ),
      ]),
    ),
  ]);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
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
      reduceMotionOverride: _ctrl.reduceMotionOverride,
      child: ListenableBuilder(
        listenable: _ctrl.stores.modelPicker,
        builder: (ctx, _) => _buildBody(ctx, theme, l10n),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final activeProvId = _ctrl.activeProvider?.id ?? '';
    final activeModelId = _ctrl.activeModelId;
    final ready = _ctrl.providers.where((p) => p.isReady).toList();
    final unconfigured = _ctrl.providers.where((p) => !p.isReady).toList();
    final allOptions = _catalogIndex.sync(
      readyProviders: ready,
      modelsForProvider: _ctrl.modelsForProvider,
      catalogInfoFor: _ctrl.catalog.catalogInfoFor,
    );
    final providerNames = {
      for (final o in allOptions) o.provider.id: o.provider.name,
    };
    final query = _queryCtrl.text.trim();
    final matched = _catalogIndex.search(
      query: query,
      providerFilter: _providerFilter,
      vendorFilter: _vendorFilter,
    );
    bool isActive(ModelPickerOption o) =>
        o.provider.id == activeProvId && o.modelId == activeModelId;
    final items = buildGroupedModelPickerItems(
      matched: matched,
      query: query,
      favorites: _ctrl.catalog.favoriteModels,
      recents: _ctrl.catalog.recentModels,
      isActive: isActive,
      l10n: l10n,
    );
    final optIdx = [
      for (var i = 0; i < items.length; i++)
        if (items[i] is ModelPickerOptionItem) i,
    ];
    final hlIdx = optIdx.isEmpty
        ? -1
        : optIdx[_highlightedOptionIdx.clamp(0, optIdx.length - 1)];
    final hlOpt = hlIdx >= 0
        ? (items[hlIdx] as ModelPickerOptionItem).option
        : null;
    final hasFilter =
        _queryCtrl.text.isNotEmpty ||
        _providerFilter.isNotEmpty ||
        _vendorFilter.isNotEmpty;
    final refreshId = ModelPickerCatalogIndex.refreshTargetId(
      ready,
      providerFilter: _providerFilter,
      activeProviderId: activeProvId,
    );
    final top = buildModelPickerHeader(
      theme,
      l10n,
      queryController: _queryCtrl,
      queryFocus: _queryFocus,
      providerNames: providerNames,
      vendorCounts: _catalogIndex.vendorCountsFor(_providerFilter),
      providerFilter: _providerFilter,
      vendorFilter: _vendorFilter,
      openFilterMenu: _openFilterMenu,
      matchedCount: matched.length,
      totalCount: allOptions.length,
      hasFilter: hasFilter,
      liveAnnouncement: _keyboardHighlight ? (hlOpt?.modelId ?? '') : '',
      reduceMotionOverride: _ctrl.reduceMotionOverride,
      showRefresh: refreshId != null,
      onRefresh: refreshId == null || _ctrl.loadingModelsProviderId == refreshId
          ? null
          : () => unawaited(
              _ctrl.fetchModelsForProvider(refreshId, showErrorToast: true),
            ),
      onQuerySubmitted: () {
        if (hlOpt != null) _selectOption(hlOpt);
      },
      onQueryChanged: (_) => setState(() {
        _highlightedOptionIdx = 0;
        _keyboardHighlight = true;
      }),
      onClearFilters: _clearFilters,
      onToggleFilterMenu: (id) =>
          setState(() => _openFilterMenu = _openFilterMenu == id ? '' : id),
      onSelectProviderFilter: (id) => setState(() {
        _providerFilter = id;
        _vendorFilter = _openFilterMenu = '';
        _highlightedOptionIdx = 0;
      }),
      onSelectVendorFilter: (id) => setState(() {
        _vendorFilter = id;
        _openFilterMenu = '';
        _highlightedOptionIdx = 0;
      }),
    );
    final footer = _buildFooter(theme, l10n, unconfigured);
    final empty = buildModelPickerEmptyState(
      l10n,
      query: query,
      hasFilter: hasFilter,
      onClearFilters: _clearFilters,
    );
    final rowMinH = (isTouchViewport(context) || isCompactViewport(context))
        ? 44.0
        : 36.0;
    Widget buildList(bool unified) => buildModelPickerList(
      theme,
      l10n,
      items: items,
      controller: _listScroll,
      unified: unified,
      highlightedListIdx: hlIdx,
      keyboardHighlight: _keyboardHighlight,
      showProviderBadge: providerNames.length > 1,
      rowMinHeight: rowMinH,
      isActive: isActive,
      isFavorite: (o) =>
          _ctrl.catalog.isFavoriteModel(o.provider.id, o.modelId),
      onHoverItemIndex: (i) {
        final pos = optIdx.indexOf(i);
        if (pos >= 0 && (_highlightedOptionIdx != pos || _keyboardHighlight)) {
          setState(() {
            _highlightedOptionIdx = pos;
            _keyboardHighlight = false;
          });
        }
      },
      onToggleFavorite: (o) => unawaited(
        _ctrl.modelCatalogController.toggleFavoriteModel(
          o.provider.id,
          o.modelId,
        ),
      ),
      onSelect: _selectOption,
    );
    final highScale = MediaQuery.textScalerOf(context).scale(1) >= 1.75;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleKey(event, items, optIdx),
      child: LayoutBuilder(
        builder: (_, box) {
          final unified =
              highScale || _openFilterMenu.isNotEmpty || box.maxHeight < 320;
          final list = buildList(unified);
          if (unified) {
            return SingleChildScrollView(
              controller: _listScroll,
              child: bistreColumn([
                top,
                if (_openFilterMenu.isEmpty) items.isEmpty ? empty : list,
                footer,
              ]),
            );
          }
          return bistreColumn([
            top,
            if (items.isEmpty)
              empty
            else
              Flexible(
                child: ConstrainedBox(
                  key: const Key('model_picker_list_bounds'),
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ScrollEdgeFade(
                    fadeColor: theme.bgElevated,
                    child: list,
                  ),
                ),
              ),
            footer,
          ]);
        },
      ),
    );
  }
}
