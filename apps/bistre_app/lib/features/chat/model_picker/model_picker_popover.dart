import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/bistre_scrollbar.dart';
import '../../../design/controls/bistre_search_field.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/bistre_searchable_ledger.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/bistre_bottom_sheet.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shared/settings_helpers.dart' show providerLabIcon;
import '../../shell/controller/folio_controller.dart';
import '../composer/thinking_control.dart';
import 'model_picker_metadata.dart';

export 'model_picker_metadata.dart' show providerMayStoreReplies;

part 'model_picker_header.dart';
part 'model_picker_unconfigured_footer.dart';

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
  final _emptyKey = GlobalKey();
  final _catalogIndex = ModelPickerCatalogIndex();
  String _providerFilter = '', _vendorFilter = '', _openFilterMenu = '';
  bool _unconfiguredOpen = false, _keyboardHighlight = false;
  int _highlightedOptionIdx = 0;

  FolioController get _ctrl => widget.controller;
  void _mutate(VoidCallback fn) => setState(fn);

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
      unawaited(
        _ctrl.modelCatalogController.recordRecentModel(
          opt.provider.id,
          opt.modelId,
        ),
      );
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
  ) => ColoredBox(
    color: folioRecessedFill(theme, host: theme.bgElevated),
    child: bistreColumn([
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
                onChanged: (v) =>
                    unawaited(_ctrl.settingsController.setReasoningEffort(v)),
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
                _ctrl.settingsController.openSettingsAt(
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
              _ctrl.settingsController.openSettings();
            },
          ),
        ]),
      ),
    ]),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    final maxDesktopH = MediaQuery.textScalerOf(context).scale(1) >= 1.5
        ? 656.0
        : 580.0;
    final usableHeight =
        (media.height -
                MediaQuery.viewInsetsOf(context).bottom -
                MediaQuery.paddingOf(context).vertical -
                84)
            .clamp(220.0, maxDesktopH);
    final body = ListenableBuilder(
      listenable: _ctrl.stores.modelPicker,
      builder: (ctx, _) => _buildBody(ctx, theme, l10n),
    );
    if (media.width < BistreBreakpoints.phone) {
      return BistreBottomSheet(
        debugLabel: 'model_picker_sheet',
        registerInPopoverRegistry: true,
        onDismiss: widget.onDismiss,
        maxHeight:
            (media.height -
                MediaQuery.paddingOf(context).top -
                MediaQuery.viewInsetsOf(context).bottom) *
            0.86,
        padding: EdgeInsetsDirectional.zero,
        reduceMotionOverride: _ctrl.reduceMotionOverride,
        child: body,
      );
    }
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
      child: body,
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
    final refreshId = _providerFilter.isNotEmpty
        ? _providerFilter
        : ready.any((p) => p.id == activeProvId)
        ? activeProvId
        : ready.firstOrNull?.id;
    final top = _buildHeader(
      theme,
      l10n,
      providerNames: providerNames,
      vendorCounts: _catalogIndex.vendorCountsFor(_providerFilter),
      matchedCount: matched.length,
      totalCount: allOptions.length,
      hasFilter: hasFilter,
      liveAnnouncement: _keyboardHighlight ? (hlOpt?.modelId ?? '') : '',
      refreshId: refreshId,
      highlightedOption: hlOpt,
    );
    final footer = _buildFooter(theme, l10n, unconfigured);
    final empty = KeyedSubtree(
      key: _emptyKey,
      child: buildModelPickerEmptyState(
        l10n,
        query: query,
        hasFilter: hasFilter,
        onClearFilters: _clearFilters,
      ),
    );
    final rowMinH = (isTouchViewport(context) || isCompactViewport(context))
        ? 44.0
        : 36.0;
    final scale = MediaQuery.textScalerOf(context).scale(1);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleKey(event, items, optIdx),
      child: LayoutBuilder(
        builder: (_, box) {
          final wideLedger = (box.maxWidth - 24) >= 320 && scale < 1.5;
          final scrollFooter =
              box.maxHeight < 380.0 * math.min(scale, 1.8) ||
              _openFilterMenu.isNotEmpty;
          final slivers = <Widget>[
            SliverToBoxAdapter(child: top),
            if (_openFilterMenu.isEmpty)
              if (items.isEmpty)
                SliverToBoxAdapter(child: empty)
              else
                _buildModelSliver(
                  theme,
                  l10n,
                  items: items,
                  optIdx: optIdx,
                  hlIdx: hlIdx,
                  wideLedger: wideLedger,
                  showProviderBadge: providerNames.length > 1,
                  rowMinHeight: rowMinH,
                  isActive: isActive,
                ),
            if (scrollFooter)
              SliverPadding(
                padding: BistreSpacing.only(b: BistreSpacing.s8),
                sliver: SliverToBoxAdapter(child: footer),
              ),
          ];
          final scrollView = BistreScrollbar(
            controller: _listScroll,
            thumbVisibility: true,
            child: ScrollEdgeFade(
              fadeColor: theme.bgElevated,
              child: CustomScrollView(
                key: const Key('model_picker_list'),
                controller: _listScroll,
                shrinkWrap: !scrollFooter && items.length <= 10,
                slivers: slivers,
              ),
            ),
          );
          if (scrollFooter) return scrollView;
          return bistreColumn([
            Flexible(
              child: KeyedSubtree(
                key: const Key('model_picker_list_bounds'),
                child: scrollView,
              ),
            ),
            footer,
          ]);
        },
      ),
    );
  }
}
