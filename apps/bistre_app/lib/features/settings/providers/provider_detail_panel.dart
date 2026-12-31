import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_layout_surface.dart';
import '../shared/settings_rows.dart';
import 'provider_api_keys_section.dart';
import 'provider_diagnostics_ledger.dart';
import 'provider_model_config_row.dart';
import 'provider_share_panel.dart';
import 'providers_settings_rows.dart';

/// Field indices shared between [ProvidersSettingsView] and [ProviderDetailPanel].
enum ProviderFormField {
  name,
  apiKey,
  baseUrl,
  model,
  modelFilter,
  providerSearch,
  headers,
  body,
}

/// Complete provider detail view: breadcrumb header, summary bar, vault, and config fields.
class ProviderDetailPanel extends StatefulWidget {
  const ProviderDetailPanel({
    super.key,
    required this.controller,
    required this.provider,
    required this.fields,
    required this.isDirty,
    required this.autoFetchModels,
    required this.keysRevision,
    required this.onBack,
    required this.onAdvanced,
    required this.onSaveConfig,
    required this.onDiscardConfig,
    required this.onFieldChanged,
    required this.onConfigureModel,
    required this.onDeleteConfirmed,
  });

  final FolioController controller;
  final EngineProvider provider;
  final SettingsTextFields fields;
  final bool isDirty, autoFetchModels;
  final int keysRevision;
  final Future<void> Function() onSaveConfig;
  final VoidCallback onBack,
      onAdvanced,
      onDiscardConfig,
      onFieldChanged,
      onDeleteConfirmed;
  final ValueChanged<String> onConfigureModel;

  @override
  State<ProviderDetailPanel> createState() => _ProviderDetailPanelState();
}

class _ProviderDetailPanelState extends State<ProviderDetailPanel> {
  bool _showKey = false, _iconPickerOpen = false;
  String _modelFilter = '';
  FuzzySearchIndex<EngineProviderModel>? _modelIndex;
  int _modelIndexSig = 0;
  List<String> _storedKeys = const <String>[];
  final Set<int> _revealedKeyIndices = <int>{};
  int _keysEpoch = 0;

  List<EngineProviderModel> _filterModels(List<EngineProviderModel> models) {
    if (_modelFilter.isEmpty) return models;
    final sig = Object.hashAll([for (final m in models) m.id]);
    if (_modelIndex == null || _modelIndexSig != sig) {
      _modelIndexSig = sig;
      _modelIndex = FuzzySearchIndex<EngineProviderModel>(
        models,
        fieldsOf: (m) => [
          m.displayName,
          m.id,
          ...capabilitySearchTokens(m.catalog),
        ],
      );
    }
    return _modelIndex!.search(_modelFilter);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_reloadStoredKeys());
  }

  @override
  void didUpdateWidget(covariant ProviderDetailPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider.id != widget.provider.id) {
      _showKey = _iconPickerOpen = false;
      _modelFilter = '';
      _storedKeys = const <String>[];
      _revealedKeyIndices.clear();
      unawaited(_reloadStoredKeys());
    } else if (oldWidget.keysRevision != widget.keysRevision) {
      unawaited(_reloadStoredKeys());
    }
  }

  Future<void> _reloadStoredKeys() async {
    final epoch = ++_keysEpoch;
    final pid = widget.provider.id;
    final keys = await widget.controller.providerCatalogController
        .loadProviderApiKeys(pid);
    if (!mounted || widget.provider.id != pid || _keysEpoch != epoch) return;
    setState(() {
      _storedKeys = keys;
      _revealedKeyIndices.removeWhere((i) => i >= keys.length);
    });
  }

  Future<void> _pickCustomIcon() async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreHostBridge.pickLocalFile(
      title: l10n.t(L10nKey.providerIconCustomUpload),
      filterLabel: l10n.t(L10nKey.settingsProvidersFileFilterImages),
      filterSpec: '*.png;*.webp;*.jpg;*.jpeg',
    );
    if (chosen == null || chosen.isEmpty) return;
    await widget.controller.providerCatalogController.saveProviderConfig(
      providerId: widget.provider.id,
      customIconPath: chosen,
    );
  }

  Widget _buildSummaryHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final ctrl = widget.controller;
    final p = widget.provider;
    final isActive = ctrl.activeProvider?.id == p.id && p.isReady;
    final loading = ctrl.loadingModelsProviderId == p.id;
    return bistrePanel(
      theme.bgElevated,
      radius: BistreRadius.card,
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      padding: BistreSpacing.xy(14, 12),
      child: LayoutBuilder(
        builder: (context, cardBox) {
          final identity = bistreRow(
            [
              SizedBox.square(
                dimension: 40,
                child: bistrePanel(
                  theme.recessedSurfaceOn(theme.bgElevated),
                  radius: BistreRadius.control,
                  child: providerLabIcon(p, size: 22).centered,
                ),
              ),
              bistreColumn(
                [
                  bistreWrap(
                    [
                      SettingsPageHeader(
                        title: p.name,
                        role: InkTextRole.titleMedium,
                        fontWeight: FontWeight.w600,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      SettingsStatusIndicator(
                        label: l10n.t(
                          BistreStatusMark.providerStatusKey(
                            isActiveGlobal: isActive,
                            isReady: p.isReady,
                          ),
                        ),
                        tone: p.isReady
                            ? SettingsStatusTone.ok
                            : SettingsStatusTone.warn,
                      ),
                    ],
                    spacing: 8,
                    runSpacing: 4,
                    center: true,
                  ),
                  bistreWrap(
                    [
                      if (p.defaultModel.isNotEmpty)
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: InkText.caption(
                            p.defaultModel,
                            color: theme.inkSecondary,
                            singleLine: true,
                          ),
                        ),
                      if (p.baseUrl.isNotEmpty)
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: InkText.caption(
                            p.baseUrl,
                            color: theme.inkMuted,
                            singleLine: true,
                          ),
                        ),
                    ],
                    spacing: 8,
                    runSpacing: 2,
                    center: true,
                  ),
                ],
                spacing: 2,
                start: true,
              ).exp,
            ],
            spacing: 14,
            max: true,
          );
          final actions = <Widget>[
            EngravedButton(
              key: const ValueKey('provider_header_test'),
              label: l10n.t(L10nKey.settingsProviderTestAction),
              compact: true,
              onPressed: loading || (p.requiresApiKey && !p.hasApiKey)
                  ? null
                  : () async {
                      await widget.onSaveConfig();
                      await ctrl.providerCatalogController
                          .testProviderConnection(p.id);
                    },
            ),
            EngravedButton(
              key: const ValueKey('provider_header_advanced'),
              label: l10n.t(L10nKey.settingsProviderAdvancedTitle),
              compact: true,
              onPressed: widget.onAdvanced,
            ),
            if (p.isReady && !isActive)
              EngravedButton(
                key: const ValueKey('provider_header_use'),
                label: l10n.t(L10nKey.providerActionUseProvider),
                compact: true,
                onPressed: () => unawaited(
                  ctrl.providerCatalogController.setActiveProviderAndModel(
                    p.id,
                    widget.fields.ctrl(ProviderFormField.model).text,
                  ),
                ),
              ),
          ];
          if (cardBox.maxWidth < BistreBreakpoints.compactPane) {
            return bistreColumn([
              identity,
              bistreWrap(actions, spacing: 6, runSpacing: 6, center: true),
            ], spacing: BistreSpacing.s12);
          }
          return LabelControlLayout(
            minLabelWidth: 220,
            stackGap: BistreSpacing.s12,
            label: identity,
            control: bistreWrap(actions, spacing: 6, center: true),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final p = widget.provider;
    final fields = widget.fields;
    final loadedModels = ctrl.modelsForProvider(p.id);
    final filteredModels = _filterModels(loadedModels);

    return bistreColumn([
      SettingsSubpageHeader(
        onBack: widget.onBack,
        backLabel: l10n.t(L10nKey.settingsTabProviders),
      ),
      _buildSummaryHeader(theme, l10n),
      if (widget.isDirty)
        SettingsDirtyBar(
          onSave: () => unawaited(widget.onSaveConfig()),
          onDiscard: widget.onDiscardConfig,
        ),
      RepaintBoundary(
        child: ProviderDiagnosticsLedger(
          controller: ctrl,
          provider: p,
          modelCount: loadedModels.length,
          resolvedEndpointUrl: ctrl
              .resolveProviderEndpoint(p.dialect, p.baseUrl)
              .chatUrl,
        ),
      ),
      ProviderApiKeyVaultCard(
        controller: ctrl,
        provider: p,
        storedKeys: _storedKeys,
        revealedIndices: _revealedKeyIndices,
        apiKeyCtrl: fields.ctrl(ProviderFormField.apiKey),
        apiKeyFocus: fields.node(ProviderFormField.apiKey),
        showKey: _showKey,
        autoFetchModels: widget.autoFetchModels,
        onToggleShowKey: () => setState(() => _showKey = !_showKey),
        onToggleRevealIndex: (i) => setState(() {
          if (!_revealedKeyIndices.add(i)) _revealedKeyIndices.remove(i);
        }),
        onFlushUnsavedConfig: widget.onSaveConfig,
        onReloadStoredKeys: _reloadStoredKeys,
        onClearRevealed: _revealedKeyIndices.clear,
      ),
      BistreSettingsSection(
        title: l10n.t(L10nKey.providerSectionTitle),
        children: [
          settingsToggleRow(
            anchorKey: 'providers.enabled',
            label: l10n.t(L10nKey.providerEnabledToggle),
            value: p.isEnabled,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (v) => unawaited(
              ctrl.providerCatalogController.saveProviderConfig(
                providerId: p.id,
                isEnabled: v,
              ),
            ),
          ),
          ProviderIconRow(
            searchFieldKey: const ValueKey('provider_icon_search'),
            iconSlug: p.iconSlug,
            customIconPath: p.customIconPath,
            dialect: p.dialect,
            providerName: p.name,
            open: _iconPickerOpen,
            maxHeight: 240,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onToggle: () => setState(() => _iconPickerOpen = !_iconPickerOpen),
            onUploadCustom: () => unawaited(_pickCustomIcon()),
            onClearCustom: () => unawaited(
              ctrl.providerCatalogController.saveProviderConfig(
                providerId: p.id,
                customIconPath: '',
              ),
            ),
            onSelected: (e) {
              setState(() => _iconPickerOpen = false);
              unawaited(
                ctrl.providerCatalogController.saveProviderConfig(
                  providerId: p.id,
                  iconSlug: e.slug,
                  customIconPath: '',
                ),
              );
            },
          ),
          SettingsInputRow(
            anchorKey: 'providers.name',
            label: l10n.t(L10nKey.providerFieldName),
            controller: fields.ctrl(ProviderFormField.name),
            focusNode: fields.node(ProviderFormField.name),
            placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder),
            technical: false,
            onChanged: (_) => widget.onFieldChanged(),
            onSubmitted: () => unawaited(widget.onSaveConfig()),
          ),
          SettingsInputRow(
            anchorKey: 'providers.base_url',
            label: l10n.t(L10nKey.providerFieldBaseUrl),
            controller: fields.ctrl(ProviderFormField.baseUrl),
            focusNode: fields.node(ProviderFormField.baseUrl),
            placeholder: l10n.t(L10nKey.placeholderServerUrl),
            technical: true,
            trailing: EngravedButton(
              label: l10n.t(L10nKey.settingsAppearanceFontReset),
              compact: true,
              onPressed: () {
                final catalog = ctrl.providerCatalogController;
                final def =
                    catalog.dialectDescriptor(p.dialect)?.defaultBaseUrl ?? '';
                fields.ctrl(ProviderFormField.baseUrl).text = def;
                widget.onFieldChanged();
                unawaited(
                  catalog.saveProviderConfig(providerId: p.id, baseUrl: def),
                );
              },
            ),
            onChanged: (_) => widget.onFieldChanged(),
            onSubmitted: () => unawaited(widget.onSaveConfig()),
          ),
          buildProviderModelConfigRow(
            l10n,
            providerId: p.id,
            isLocal: p.isLocal,
            loadingModels: ctrl.loadingModelsProviderId == p.id,
            loadedModels: loadedModels,
            filteredModels: filteredModels,
            modelCtrl: fields.ctrl(ProviderFormField.model),
            modelFocus: fields.node(ProviderFormField.model),
            modelFilterCtrl: fields.ctrl(ProviderFormField.modelFilter),
            modelFilterFocus: fields.node(ProviderFormField.modelFilter),
            onLoadModels: () async {
              await widget.onSaveConfig();
              await ctrl.fetchModelsForProvider(p.id, showErrorToast: true);
            },
            onChanged: widget.onFieldChanged,
            onSubmitted: () => unawaited(widget.onSaveConfig()),
            onFilterChanged: (q) => setState(() => _modelFilter = q.trim()),
            onSelectModel: (id) {
              fields.ctrl(ProviderFormField.model).text = id;
              widget.onFieldChanged();
              unawaited(
                ctrl.providerCatalogController.setActiveProviderAndModel(
                  p.id,
                  id,
                ),
              );
            },
            onConfigureModel: widget.onConfigureModel,
            onHideModel: (id) => unawaited(
              ctrl.modelCatalogController.removeModelForProvider(p.id, id),
            ),
          ),
          ...buildProviderFooterActions(
            l10n: l10n,
            provider: p,
            onSave: () => unawaited(widget.onSaveConfig()),
            onDeleteConfirmed: widget.onDeleteConfirmed,
          ),
        ],
      ),
      ProviderShareExportSection(controller: ctrl, provider: p),
    ], spacing: BistreSpacing.s16);
  }
}
