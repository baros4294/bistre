import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_rows.dart';
import 'providers_settings_rows.dart';

/// Sidebar list of providers with search and "+ Add provider" action.
Widget buildProviderSidebarList({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required FolioController ctrl,
  required TextEditingController searchCtrl,
  required FocusNode searchFocus,
  required bool creating,
  required String? selectedId,
  required bool phone,
  required VoidCallback onSearchChanged,
  required void Function(EngineProviderPreset? tpl) onOpenCreate,
  required ValueChanged<EngineProvider> onSelectProvider,
}) {
  final activeId = ctrl.activeProvider?.id;
  final showSearch = !phone || ctrl.providers.length > 3;
  final addBtn = EngravedButton(
    label: l10n.t(L10nKey.providerAddButton),
    primary: !creating && ctrl.providers.isEmpty,
    compact: phone,
    icon: BistreUiIcon.plus,
    iconColor: (!creating && ctrl.providers.isEmpty)
        ? theme.onAccentWax
        : theme.accentBrass,
    onPressed: () => onOpenCreate(ctrl.gateway.providerPresets().firstOrNull),
  );
  final shown = fuzzyFilter<EngineProvider>(
    ctrl.providers,
    showSearch ? searchCtrl.text : '',
    (p) => <String>[p.name, p.defaultModel, p.dialect, p.baseUrl],
  );
  return bistreColumn([
    addBtn,
    if (showSearch) ...[
      const SizedBox(height: BistreSpacing.s8),
      buildSettingsSearchField(
        l10n,
        fieldKey: const ValueKey('providers_sidebar_search'),
        controller: searchCtrl,
        focusNode: searchFocus,
        placeholder: l10n.t(L10nKey.settingsProvidersSearchProviders),
        onChanged: onSearchChanged,
      ),
    ],
    const SizedBox(height: BistreSpacing.s12),
    if (shown.isEmpty && ctrl.providers.isNotEmpty)
      BistreLiveStatus.text(
        l10n.t(L10nKey.commonNoMatches),
        padding: BistreSpacing.xy(8, 10),
        debounce: BistreLiveStatus.defaultDebounce,
      )
    else if (shown.isNotEmpty && phone)
      ...buildSettingsEntityList<EngineProvider>(
        shown,
        phone: true,
        itemBuilder: (p, cardRow) => ProviderListRow(
          provider: p,
          selected: false,
          isActiveGlobal: activeId == p.id && p.isReady,
          cardRow: cardRow,
          onTap: () => onSelectProvider(p),
        ),
      )
    else if (shown.isNotEmpty)
      SlidingRubricSelectionRail<String>(
        selected: !creating && shown.any((p) => p.id == selectedId)
            ? selectedId
            : null,
        itemIds: [for (final p in shown) p.id],
        reduceMotionOverride: ctrl.reduceMotionOverride,
        barStartInset: 10,
        builder: (_, keyFor, gliding) => bistreColumn([
          for (final p in shown) ...[
            KeyedSubtree(
              key: keyFor(p.id),
              child: ProviderListRow(
                provider: p,
                selected: !creating && selectedId == p.id,
                isActiveGlobal: activeId == p.id && p.isReady,
                suppressActiveChrome:
                    gliding && !creating && selectedId == p.id,
                onTap: () => onSelectProvider(p),
              ),
            ),
            const SizedBox(height: 4),
          ],
        ]),
      ),
  ]);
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
    final rowH = 44.0 * textScaleOf(context);
    final listH = math.min(240.0, math.max(rowH, widget.models.length * rowH));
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
  });

  final String label, placeholder;
  final TextEditingController ctrl;
  final FocusNode focus;
  final String? errorText;
  final bool hasError;
  final ValueChanged<String>? onChanged;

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
        hasError: invalid,
        onChanged: onChanged,
        onSubmitted: () {},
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

/// Compact "Reset" trailing button for the provider Base URL input row.
Widget buildProviderBaseUrlResetButton(
  BistreLocalizationController l10n,
  VoidCallback onReset,
) => EngravedButton(
  label: l10n.t(L10nKey.settingsAppearanceFontReset),
  compact: true,
  onPressed: onReset,
);
