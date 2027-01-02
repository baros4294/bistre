import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../shared/settings_ledger_widgets.dart' show SettingsLedgerToolbar;
import 'providers_settings_rows.dart';

/// Top-level single-column list of configured providers with fuzzy search.
class ProviderListOverview extends StatelessWidget {
  const ProviderListOverview({
    super.key,
    required this.providers,
    required this.activeProviderId,
    required this.searchCtrl,
    required this.searchFocus,
    required this.onSearchChanged,
    required this.onAddProvider,
    required this.onSelectProvider,
    this.onImportShareCode,
  });

  final List<EngineProvider> providers;
  final String? activeProviderId;
  final TextEditingController searchCtrl;
  final FocusNode searchFocus;
  final VoidCallback onSearchChanged, onAddProvider;
  final VoidCallback? onImportShareCode;
  final ValueChanged<EngineProvider> onSelectProvider;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final query = searchCtrl.text.trim();
    final showSearch = providers.length > 3 || query.isNotEmpty;
    final shown = fuzzyFilter<EngineProvider>(
      providers,
      showSearch ? searchCtrl.text : '',
      (p) => <String>[p.name, p.defaultModel, p.dialect, p.baseUrl],
    );
    final spacing = isPhoneWidth(context) || textScaleOf(context) >= 1.5
        ? 14.0
        : 20.0;

    return bistreColumn(
      [
        SettingsLedgerToolbar(
          primaryAction: EngravedButton(
            key: const ValueKey('providers_add_button'),
            label: l10n.t(L10nKey.providerAddButton),
            primary: true,
            compact: true,
            icon: BistreUiIcon.plus,
            iconColor: theme.onAccentWax,
            onPressed: onAddProvider,
          ),
          secondaryActions: [
            if (onImportShareCode != null)
              EngravedButton(
                key: const ValueKey('providers_import_share_button'),
                label: l10n.t(L10nKey.providerImportShareCode),
                compact: true,
                onPressed: onImportShareCode,
              ),
          ],
          showSearch: showSearch,
          searchController: searchCtrl,
          searchFocusNode: searchFocus,
          searchInputKey: const ValueKey('providers_sidebar_search'),
          searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchProviders),
          visibleCount: shown.length,
          totalCount: providers.length,
          isFiltered: query.isNotEmpty,
          onSearchChanged: (_) => onSearchChanged(),
          onSearchClear: () {
            searchCtrl.clear();
            onSearchChanged();
          },
        ),
        if (shown.isEmpty)
          FolioEmptyState.compact(
            icon: BistreUiIcon.search,
            title: l10n.t(L10nKey.commonNoMatches),
            actionLabel: query.isNotEmpty
                ? l10n.t(L10nKey.settingsClearSearch)
                : null,
            onAction: query.isNotEmpty
                ? () {
                    searchCtrl.clear();
                    onSearchChanged();
                  }
                : null,
            announce: true,
          )
        else
          bistreColumn(
            [
              for (final p in shown)
                folioLiftedFrame(
                  theme,
                  radius: BistreRadius.r12,
                  borderColor: activeProviderId == p.id && p.isReady
                      ? (theme.reducedEffects
                            ? theme.borderControl
                            : theme.accentWax.withValues(
                                alpha: theme.isDark ? 0.36 : 0.28,
                              ))
                      : folioBorderColor(theme),
                  child: ProviderListRow(
                    provider: p,
                    selected: false,
                    cardRow: true,
                    isActiveGlobal: activeProviderId == p.id && p.isReady,
                    onTap: () => onSelectProvider(p),
                  ),
                ),
            ],
            spacing: 10,
            max: true,
          ),
      ],
      spacing: spacing,
      max: true,
    );
  }
}

/// Renders the filterable loaded-models ledger inside provider detail settings.
class ProviderModelsList extends StatefulWidget {
  const ProviderModelsList({
    super.key,
    required this.providerId,
    required this.selectedModelId,
    required this.models,
    required this.filterCtrl,
    required this.filterFocus,
    required this.onFilterChanged,
    required this.onSelectModel,
    required this.onConfigureModel,
    required this.onHideModel,
    this.totalCount,
    this.isLocal = false,
  });

  final String providerId, selectedModelId;
  final List<EngineProviderModel> models;
  final TextEditingController filterCtrl;
  final FocusNode filterFocus;
  final ValueChanged<String> onFilterChanged, onSelectModel, onConfigureModel;
  final ValueChanged<String> onHideModel;
  final int? totalCount;
  final bool isLocal;

  @override
  State<ProviderModelsList> createState() => _ProviderModelsListState();
}

class _ProviderModelsListState extends State<ProviderModelsList> {
  final ScrollController _scrollCtrl = ScrollController();
  int _highlightedIndex = 0;
  bool _keyboardFocus = false;

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(FocusNode _, KeyEvent event) {
    if (widget.models.isEmpty) return KeyEventResult.ignored;
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex,
      itemCount: widget.models.length,
      allowHomeEnd: widget.filterCtrl.text.isEmpty,
      allowRepeat: true,
      composingValue: widget.filterCtrl.value,
    );
    if (next != null) {
      setState(() {
        _highlightedIndex = next;
        _keyboardFocus = true;
      });
      BistreListboxScroll.revealScrollIndex(
        context,
        _scrollCtrl,
        index: next,
        itemCount: widget.models.length,
      );
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.enter) {
      final safe = _highlightedIndex.clamp(0, widget.models.length - 1);
      widget.onSelectModel(widget.models[safe].id);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final total = widget.totalCount ?? widget.models.length;
    final filtered = widget.filterCtrl.text.trim().isNotEmpty;
    final safeIdx = widget.models.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, widget.models.length - 1);
    final scale = textScaleOf(context);
    final rowH = 68.0 * scale;
    final dividerH = math.max(0, widget.models.length - 1).toDouble();
    final maxH = 340.0 * scale.clamp(1.0, 1.5);
    final listH = math.min(
      maxH,
      math.max(rowH + 4.0, widget.models.length * rowH + dividerH + 4.0),
    );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _handleKey,
      child: bistreColumn([
        const SizedBox(height: 10),
        QuillInput(
          controller: widget.filterCtrl,
          focusNode: widget.filterFocus,
          placeholder: l10n.t(L10nKey.settingsProviderFilterModels),
          semanticsLabel: l10n.t(L10nKey.settingsProviderFilterModels),
          maxLines: 1,
          compact: true,
          inset: true,
          submitOnEnter: false,
          leading: BistreUiIcon.search.glyph(13, theme.inkMuted),
          trailing: total > 0
              ? Padding(
                  padding: BistreSpacing.only(e: 4),
                  child: buildMatchCountReadout(
                    theme,
                    matched: widget.models.length,
                    total: total,
                    filtered: filtered,
                  ),
                )
              : null,
          onSubmitted: () {
            if (widget.models.isNotEmpty) {
              widget.onSelectModel(widget.models[safeIdx].id);
            }
          },
          onChanged: (q) {
            setState(() => _highlightedIndex = 0);
            widget.onFilterChanged(q);
          },
        ),
        const SizedBox(height: 8),
        if (widget.models.isEmpty)
          BistreLiveStatus.text(
            l10n.t(L10nKey.commonNoMatches),
            color: theme.inkMuted,
            padding: BistreSpacing.xy(8, 8),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          SizedBox(
            height: listH,
            child: ScrollEdgeFade(
              fadeColor: theme.bgElevated,
              child: ListView.separated(
                controller: _scrollCtrl,
                padding: EdgeInsetsDirectional.zero,
                itemCount: widget.models.length,
                separatorBuilder: (_, _) => const FolioDivider(),
                itemBuilder: (_, index) {
                  final m = widget.models[index];
                  return SelectableModelRow(
                    model: m,
                    selected: widget.selectedModelId == m.id,
                    highlighted: _keyboardFocus && index == safeIdx,
                    isLocal: widget.isLocal,
                    onTap: () => widget.onSelectModel(m.id),
                    onConfigure: () => widget.onConfigureModel(m.id),
                    onHide: () => widget.onHideModel(m.id),
                  );
                },
              ),
            ),
          ),
      ]),
    );
  }
}

/// Compact labeled input row used in per-model provider configuration.
class ProviderFieldRow extends StatelessWidget {
  const ProviderFieldRow({
    super.key,
    required this.label,
    required this.ctrl,
    required this.focus,
    required this.placeholder,
    this.errorText,
    this.hasError = false,
    this.onChanged,
    this.onSubmitted,
  });

  final String label, placeholder;
  final TextEditingController ctrl;
  final FocusNode focus;
  final String? errorText;
  final bool hasError;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final err = errorText;
    final invalid = hasError || (err != null && err.isNotEmpty);
    return BistreSettingRow(
      label: label,
      trailing: QuillInput(
        controller: ctrl,
        focusNode: focus,
        placeholder: placeholder,
        semanticsLabel: label,
        errorText: err,
        maxLines: 1,
        compact: true,
        submitOnEnter: false,
        technical: true,
        hasError: invalid,
        onChanged: onChanged,
        onSubmitted: onSubmitted ?? () {},
      ).constrain(maxWidth: textScaledWidth(context, 148)),
    );
  }
}

/// Default model input + fetch + filterable model list row for a provider.
Widget buildProviderModelConfigRow(
  BistreLocalizationController l10n, {
  required String providerId,
  required bool loadingModels,
  required List<EngineProviderModel> loadedModels,
  required List<EngineProviderModel> filteredModels,
  required TextEditingController modelCtrl,
  required FocusNode modelFocus,
  required TextEditingController modelFilterCtrl,
  required FocusNode modelFilterFocus,
  required VoidCallback onLoadModels,
  required VoidCallback onChanged,
  required VoidCallback onSubmitted,
  required ValueChanged<String> onFilterChanged,
  required ValueChanged<String> onSelectModel,
  required ValueChanged<String> onConfigureModel,
  required ValueChanged<String> onHideModel,
  bool isLocal = false,
}) => BistreSettingRow(
  anchorKey: 'providers.model',
  label: l10n.t(L10nKey.providerFieldModel),
  trailing: EngravedButton(
    label: loadingModels
        ? l10n.t(L10nKey.providerActionLoadingModels)
        : l10n.t(L10nKey.providerActionLoadModels),
    compact: true,
    onPressed: loadingModels ? null : onLoadModels,
  ),
  bottom: bistreColumn([
    bistreRow(
      [
        QuillInput(
          controller: modelCtrl,
          focusNode: modelFocus,
          placeholder: l10n.t(L10nKey.providerFieldModelPlaceholder),
          semanticsLabel: l10n.t(L10nKey.providerFieldModel),
          maxLines: 1,
          submitOnEnter: false,
          textDirection: TextDirection.ltr,
          onChanged: (_) => onChanged(),
          onSubmitted: onSubmitted,
        ).exp,
        ValueListenableBuilder(
          valueListenable: modelCtrl,
          builder: (context, value, _) {
            final activeModel = value.text.trim();
            return BistreIconButton(
              icon: BistreUiIcon.settings,
              semanticsLabel: l10n.t(L10nKey.providerModelSettings),
              onPressed: activeModel.isEmpty
                  ? null
                  : () => onConfigureModel(activeModel),
            );
          },
        ),
      ],
      spacing: 6,
      max: true,
    ),
    if (loadedModels.isNotEmpty)
      ProviderModelsList(
        providerId: providerId,
        selectedModelId: modelCtrl.text.trim(),
        models: filteredModels,
        totalCount: loadedModels.length,
        isLocal: isLocal,
        filterCtrl: modelFilterCtrl,
        filterFocus: modelFilterFocus,
        onFilterChanged: onFilterChanged,
        onSelectModel: onSelectModel,
        onConfigureModel: onConfigureModel,
        onHideModel: onHideModel,
      ),
  ]),
);
