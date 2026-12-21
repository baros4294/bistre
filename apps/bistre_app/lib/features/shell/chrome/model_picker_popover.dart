import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';
import 'inline_title_editor.dart' show ManageProvidersRow;
import 'model_picker_unconfigured_footer.dart';

class _ModelOption {
  const _ModelOption({
    required this.provider,
    required this.modelId,
    required this.vendorGroup,
  });

  final EngineProvider provider;
  final String modelId;
  final String vendorGroup;
}

/// Cross-provider searchable model picker popover for ready providers, with inline refresh
/// and a collapsed disclosure footer for unconfigured providers.
class ModelPickerPopover extends StatefulWidget {
  const ModelPickerPopover({
    super.key,
    required this.controller,
    required this.link,
    required this.onDismiss,
    this.anchorKey,
    this.onModelSelected,
  });

  final FolioController controller;
  final LayerLink link;
  final GlobalKey? anchorKey;
  final VoidCallback onDismiss;
  final void Function(String providerId, String modelId)? onModelSelected;

  @override
  State<ModelPickerPopover> createState() => _ModelPickerPopoverState();
}

class _ModelPickerPopoverState extends State<ModelPickerPopover> {
  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
  String _providerFilter = '';
  String _vendorFilter = '';
  String _openFilterMenu = ''; // '' | 'provider' | 'family'
  bool _unconfiguredOpen = false;
  List<_ModelOption> _cachedOptions = const <_ModelOption>[];
  FuzzySearchIndex<_ModelOption>? _cachedIndex;
  String _cachedOptionsKey = '';

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.loadCachedModelsForProviders());
  }

  @override
  void dispose() {
    _queryCtrl.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  List<_ModelOption> _ensureOptionsAndIndex(FolioController ctrl) {
    final keyBuf = StringBuffer();
    for (final p in ctrl.providers) {
      if (!p.isReady) continue;
      final loaded = ctrl.modelsForProvider(p.id);
      keyBuf.write('${p.id}:${p.defaultModel}:${loaded.length}:');
      for (final m in loaded) {
        keyBuf.write('${m.id},');
      }
      keyBuf.write('|');
    }
    final sig = keyBuf.toString();
    if (_cachedIndex != null && _cachedOptionsKey == sig) return _cachedOptions;
    final out = <_ModelOption>[];
    for (final p in ctrl.providers) {
      if (!p.isReady) continue;
      final loaded = ctrl.modelsForProvider(p.id);
      final ids = loaded.isNotEmpty
          ? loaded.map((m) => m.id).toList(growable: false)
          : p.defaultModel.trim().isNotEmpty
          ? <String>[p.defaultModel.trim()]
          : const <String>[];
      for (final id in ids) {
        final vendor = id.contains('/') ? id.split('/').first.trim() : '';
        out.add(_ModelOption(provider: p, modelId: id, vendorGroup: vendor));
      }
    }
    _cachedOptions = out;
    _cachedOptionsKey = sig;
    _cachedIndex = FuzzySearchIndex<_ModelOption>(
      out,
      fieldsOf: (o) => <String>[o.modelId, o.provider.name, o.vendorGroup],
    );
    return out;
  }

  void _selectOption(_ModelOption opt) {
    widget.onDismiss();
    if (widget.onModelSelected case final onSelected?) {
      onSelected(opt.provider.id, opt.modelId);
      return;
    }
    unawaited(
      widget.controller.setActiveProviderAndModel(
        opt.provider.id,
        opt.modelId,
        forOpenChat: true,
      ),
    );
  }

  Widget _refreshButton(
    BistreLocalizationController l10n,
    String targetId,
    bool refreshing,
  ) => BistreIconButton(
    key: const Key('model_picker_refresh'),
    icon: BistreUiIcon.refresh,
    size: 13,
    dimension: 30,
    semanticsLabel: l10n.t(L10nKey.chatModelRefresh),
    onPressed: refreshing
        ? null
        : () => unawaited(
            widget.controller.fetchModelsForProvider(
              targetId,
              showErrorToast: true,
            ),
          ),
  );

  Widget _filterButton(
    String keyName,
    String menuId,
    String label,
    BistreThemeData theme,
  ) => EngravedButton(
    key: ValueKey<String>(keyName),
    label: label,
    compact: true,
    trailing: BistreIcon(
      _openFilterMenu == menuId
          ? BistreUiIcon.chevronUp
          : BistreUiIcon.chevronDown,
      size: 11,
      color: theme.inkMuted,
    ),
    onPressed: () => setState(() {
      _openFilterMenu = _openFilterMenu == menuId ? '' : menuId;
    }),
  );

  Widget _filterDrawer(
    bool open,
    String searchKey,
    List<(String, String)> items,
    String placeholder,
    bool Function((String, String)) isSelected,
    ValueChanged<(String, String)> onSelected,
  ) => DisclosureReveal(
    open: open,
    child: Padding(
      padding: const EdgeInsetsDirectional.only(top: 6),
      child: VerticalFuzzyPicker<(String, String)>(
        searchFieldKey: ValueKey<String>(searchKey),
        items: items,
        maxHeight: 180,
        searchPlaceholder: placeholder,
        labelOf: (item) => item.$2,
        searchFieldsOf: (item) => <String>[item.$2],
        isSelected: isSelected,
        onSelected: onSelected,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final height = MediaQuery.sizeOf(context).height;
    final insetB = MediaQuery.viewInsetsOf(context).bottom;
    final padTop = MediaQuery.paddingOf(context).top;
    final usableHeight = (height - insetB - padTop - 96).clamp(180.0, 520.0);
    return BistreAnchoredPopover(
      anchorContext: widget.anchorKey?.currentContext ?? context,
      link: widget.link,
      onDismiss: widget.onDismiss,
      preferredWidth: 460,
      preferredMaxHeight: usableHeight,
      preferBelow: true,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: ListenableBuilder(
        listenable: ctrl.catalog,
        builder: (_, _) => _buildPopoverBody(theme, l10n, ctrl),
      ),
    );
  }

  Widget _buildPopoverBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final activeProvId = ctrl.activeProvider?.id ?? '';
    final activeModelId = ctrl.activeModelId;
    final allOptions = _ensureOptionsAndIndex(ctrl);
    final readyProviders = ctrl.providers.where((p) => p.isReady).toList();
    final unconfigured = ctrl.providers.where((p) => !p.isReady).toList();
    final providerNames = <String, String>{
      for (final opt in allOptions) opt.provider.id: opt.provider.name,
    };
    final vendorMap = <String, int>{};
    for (final opt in allOptions) {
      if (_providerFilter.isNotEmpty && opt.provider.id != _providerFilter) {
        continue;
      }
      if (opt.vendorGroup.isNotEmpty) {
        vendorMap[opt.vendorGroup] = (vendorMap[opt.vendorGroup] ?? 0) + 1;
      }
    }
    final vendorCounts = vendorMap.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final query = _queryCtrl.text.trim();
    final vendorLower = _vendorFilter.toLowerCase();
    final matched = _cachedIndex!.search(
      query,
      where: (opt) =>
          (_providerFilter.isEmpty || opt.provider.id == _providerFilter) &&
          (vendorLower.isEmpty || opt.vendorGroup.toLowerCase() == vendorLower),
    );
    final filtered = query.isEmpty
        ? <_ModelOption>[
            for (final o in matched)
              if (o.provider.id == activeProvId && o.modelId == activeModelId)
                o,
            for (final o in matched)
              if (!(o.provider.id == activeProvId &&
                  o.modelId == activeModelId))
                o,
          ]
        : matched;
    final hasActiveFilter =
        _queryCtrl.text.isNotEmpty ||
        _providerFilter.isNotEmpty ||
        _vendorFilter.isNotEmpty;
    final showSearchRow = allOptions.length > 4 || hasActiveFilter;
    final showFilters = providerNames.length > 1 || vendorCounts.length >= 2;
    final refreshTargetId = _providerFilter.isNotEmpty
        ? _providerFilter
        : (activeProvId.isNotEmpty &&
              readyProviders.any((p) => p.id == activeProvId))
        ? activeProvId
        : readyProviders.firstOrNull?.id;
    final isRefreshing =
        refreshTargetId != null &&
        ctrl.loadingModelsProviderId == refreshTargetId;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showSearchRow) ...[
          Row(
            children: [
              Expanded(
                child: QuillInput(
                  controller: _queryCtrl,
                  focusNode: _queryFocus,
                  placeholder: l10n.t(L10nKey.chatModelSearch),
                  semanticsLabel: l10n.t(L10nKey.chatModelSearch),
                  maxLines: 1,
                  compact: true,
                  submitOnEnter: false,
                  onSubmitted: () {
                    if (filtered.isNotEmpty) _selectOption(filtered.first);
                  },
                  onChanged: (_) => setState(() {}),
                ),
              ),
              if (hasActiveFilter) ...[
                const SizedBox(width: 6),
                BistreIconButton(
                  icon: BistreUiIcon.close,
                  size: 13,
                  dimension: 30,
                  semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                  onPressed: () => setState(() {
                    _queryCtrl.clear();
                    _providerFilter = '';
                    _vendorFilter = '';
                    _openFilterMenu = '';
                  }),
                ),
              ],
              if (refreshTargetId != null) ...[
                const SizedBox(width: 4),
                _refreshButton(l10n, refreshTargetId, isRefreshing),
              ],
            ],
          ),
          const SizedBox(height: BistreSpacing.s8),
        ] else if (refreshTargetId != null && !showFilters) ...[
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: _refreshButton(l10n, refreshTargetId, isRefreshing),
          ),
          const SizedBox(height: BistreSpacing.s4),
        ],
        if (showFilters) ...[
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (providerNames.length > 1)
                      _filterButton(
                        'model_picker_provider_filter',
                        'provider',
                        l10n.t(
                          L10nKey.modelsFilterProviderLabel,
                          <String, Object?>{
                            'name': _providerFilter.isEmpty
                                ? l10n.t(L10nKey.chatModelAllProviders)
                                : (providerNames[_providerFilter] ??
                                      l10n.t(L10nKey.chatModelAllProviders)),
                          },
                        ),
                        theme,
                      ),
                    if (vendorCounts.length >= 2)
                      _filterButton(
                        'model_picker_family_filter',
                        'family',
                        l10n.t(
                          L10nKey.modelsFilterFamilyLabel,
                          <String, Object?>{
                            'name': _vendorFilter.isEmpty
                                ? l10n.t(L10nKey.chatModelAllFamilies)
                                : _vendorFilter,
                          },
                        ),
                        theme,
                      ),
                  ],
                ),
              ),
              if (!showSearchRow && refreshTargetId != null)
                _refreshButton(l10n, refreshTargetId, isRefreshing),
            ],
          ),
          _filterDrawer(
            _openFilterMenu == 'provider' && providerNames.length > 1,
            'model_picker_provider_search',
            <(String, String)>[
              ('', l10n.t(L10nKey.chatModelAllProviders)),
              for (final e in providerNames.entries) (e.key, e.value),
            ],
            l10n.t(L10nKey.modelsSearchProviders),
            (item) => _providerFilter == item.$1,
            (item) => setState(() {
              _providerFilter = item.$1;
              _vendorFilter = '';
              _openFilterMenu = '';
            }),
          ),
          _filterDrawer(
            _openFilterMenu == 'family' && vendorCounts.length >= 2,
            'model_picker_family_search',
            <(String, String)>[
              ('', l10n.t(L10nKey.chatModelAllFamilies)),
              for (final entry in vendorCounts) (entry.key, entry.key),
            ],
            l10n.t(L10nKey.modelsSearchFamilies),
            (item) => _vendorFilter.toLowerCase() == item.$1.toLowerCase(),
            (item) => setState(() {
              _vendorFilter = item.$1;
              _openFilterMenu = '';
            }),
          ),
          const SizedBox(height: BistreSpacing.s8),
        ],
        if (filtered.isEmpty)
          BistreLiveStatus.text(
            query.isEmpty
                ? l10n.t(L10nKey.providerStatusNotConnected)
                : l10n.t(L10nKey.chatModelNoMatches, <String, Object?>{
                    'query': query,
                  }),
            role: InkTextRole.bodyCompact,
            color: theme.inkMuted,
            padding: const EdgeInsetsDirectional.symmetric(
              vertical: BistreSpacing.s12,
            ),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: ScrollEdgeFade(
                fadeColor: theme.bgElevated,
                child: ListView.separated(
                  shrinkWrap: filtered.length <= 6,
                  padding: EdgeInsetsDirectional.zero,
                  itemCount: filtered.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (_, i) {
                    final opt = filtered[i];
                    return buildModelPickerOptionRow(
                      theme,
                      l10n,
                      provider: opt.provider,
                      modelId: opt.modelId,
                      selected:
                          opt.provider.id == activeProvId &&
                          opt.modelId == activeModelId,
                      showProviderBadge: providerNames.length > 1,
                      storesReplies:
                          providerMayStoreReplies(opt.provider) &&
                          opt.provider.useServerStateCache,
                      onSelect: () => _selectOption(opt),
                    );
                  },
                ),
              ),
            ),
          ),
        const SizedBox(height: BistreSpacing.s8),
        const FolioDivider(),
        const SizedBox(height: BistreSpacing.s4),
        if (unconfigured.isNotEmpty) ...[
          buildModelPickerUnconfiguredFooter(
            theme,
            l10n,
            providers: unconfigured,
            open: _unconfiguredOpen,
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
        ManageProvidersRow(
          label: l10n.t(L10nKey.settingsTabProviders),
          onTap: () {
            widget.onDismiss();
            ctrl.openSettings();
          },
        ),
      ],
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
