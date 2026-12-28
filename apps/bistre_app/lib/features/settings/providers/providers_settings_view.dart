import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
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
import 'provider_subpages.dart';
import 'providers_settings_rows.dart';

/// Full-window Providers Studio:
/// - Every provider (including starter OpenAI/Gemini/Anthropic) is freely editable & deletable.
/// - Authentic full-color offline LabIcon catalog + custom local PNG/WebP icon upload.
/// - Unified "+ Add provider" templates + custom OpenAI-compatible endpoints.
class ProvidersSettingsView extends StatefulWidget {
  const ProvidersSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<ProvidersSettingsView> createState() => _ProvidersSettingsViewState();
}

enum _ProviderField {
  name,
  apiKey,
  baseUrl,
  model,
  modelFilter,
  providerSearch,
  headers,
  body,
}

class _ProvidersSettingsViewState extends State<ProvidersSettingsView>
    with SettingsControllerListenerMixin<ProvidersSettingsView> {
  String? _selectedId;
  bool _creating = false;
  bool _showKey = false;
  bool _iconPickerOpen = false;
  EngineProviderPreset? _createPreset;
  String _subpage = 'main'; // main | advanced | model
  String? _editingModelId;
  ProviderAdvancedConfig _advConfig = const ProviderAdvancedConfig();
  int _advLoadEpoch = 0;
  bool _advLoaded = false;
  List<String> _storedKeys = const [];
  int _lastKeysRevision = -1;
  final Set<int> _revealedKeyIndices = {};
  String _syncedName = '';
  String _syncedBaseUrl = '';
  String _syncedModel = '';

  final ScrollController _detailScrollCtrl = ScrollController();

  final SettingsTextFields _fields = SettingsTextFields(
    _ProviderField.values.length,
  );
  TextEditingController _ctrl(_ProviderField f) => _fields.ctrl(f);
  FocusNode _node(_ProviderField f) => _fields.node(f);
  String _modelFilter = '';

  @override
  Listenable get listenedController => widget.controller;

  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;

  @override
  bool Function()? get registeredBackHandler => _handleSubpageBack;

  @override
  void initState() {
    super.initState();
    _syncSelection();
    _maybeScrollToPendingSection(fromBuildPhase: true);
  }

  @override
  void didUpdateWidget(covariant ProvidersSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSelection();
    _maybeScrollToPendingSection(fromBuildPhase: true);
  }

  @override
  void deactivate() {
    _flushIfDirty();
    super.deactivate();
  }

  EngineProvider? _selectedProvider() =>
      widget.controller.providers.where((p) => p.id == _selectedId).firstOrNull;

  bool _isConfigDirty(EngineProvider p) =>
      _ctrl(_ProviderField.name).text.trim() != p.name ||
      _ctrl(_ProviderField.baseUrl).text.trim() != p.baseUrl ||
      _ctrl(_ProviderField.model).text.trim() != p.defaultModel;

  void _flushIfDirty({String? exceptId}) {
    final selected = _selectedProvider();
    if (selected != null &&
        selected.id != exceptId &&
        !_creating &&
        _isConfigDirty(selected)) {
      unawaited(_flushUnsavedConfig(selected));
    }
  }

  void _maybeScrollToPendingSection({bool fromBuildPhase = false}) {
    if (widget.controller.pendingSettingsSectionKey != 'provider') return;
    final providers = widget.controller.providers;
    final needSelect = _selectedId == null && providers.isNotEmpty;
    if (_creating || _subpage != 'main' || needSelect) {
      void apply() {
        _creating = false;
        _subpage = 'main';
        if (needSelect) {
          _loadProviderIntoForm(
            widget.controller.activeProvider ?? providers.first,
          );
        }
      }

      if (fromBuildPhase) {
        apply();
      } else if (mounted) {
        setState(apply);
      }
    }
  }

  void _scrollToTop() {
    if (_detailScrollCtrl.hasClients && _detailScrollCtrl.position.pixels > 0) {
      _detailScrollCtrl.jumpTo(0.0);
    }
  }

  void _openProviderDetail(EngineProvider p) {
    _flushIfDirty(exceptId: p.id);
    setState(() => _loadProviderIntoForm(p));
    _scrollToTop();
  }

  void _returnToProviderList() {
    _flushIfDirty();
    setState(() {
      _selectedId = null;
      _subpage = 'main';
      _editingModelId = null;
      _iconPickerOpen = false;
    });
    _scrollToTop();
  }

  bool _handleSubpageBack() {
    if (!mounted) return false;
    if (_subpage != 'main') {
      setState(() {
        _subpage = 'main';
        _editingModelId = null;
      });
      _scrollToTop();
      return true;
    }
    if (_creating && widget.controller.providers.isNotEmpty) {
      setState(() => _creating = false);
      _scrollToTop();
      return true;
    }
    if (_selectedId != null) {
      _returnToProviderList();
      return true;
    }
    return false;
  }

  @override
  void onListenedControllerChanged() {
    if (!mounted) return;
    _maybeScrollToPendingSection();
    final changed = _syncSelection();
    final rev = widget.controller.catalog.providerKeysRevision;
    if (rev != _lastKeysRevision) {
      _lastKeysRevision = rev;
      if (_selectedId != null) unawaited(_reloadStoredKeys(_selectedId!));
    }
    if (changed) setState(() {});
  }

  @override
  void dispose() {
    _detailScrollCtrl.dispose();
    _fields.dispose();
    super.dispose();
  }

  bool _isComposingAny() =>
      isImeComposing(_ctrl(_ProviderField.name).value) ||
      isImeComposing(_ctrl(_ProviderField.baseUrl).value) ||
      isImeComposing(_ctrl(_ProviderField.model).value) ||
      isImeComposing(_ctrl(_ProviderField.apiKey).value);

  void _applyProviderFields(EngineProvider p) {
    _ctrl(_ProviderField.name).text = _syncedName = p.name;
    _ctrl(_ProviderField.baseUrl).text = _syncedBaseUrl = p.baseUrl;
    _ctrl(_ProviderField.model).text = _syncedModel = p.defaultModel;
  }

  bool _syncSelection() {
    final providers = widget.controller.providers;
    if (providers.isEmpty) {
      if (_selectedId == null) return false;
      _selectedId = null;
      return true;
    }
    final requestedId = widget.controller.prefs.pendingSettingsProviderId;
    if (requestedId != null) {
      widget.controller.prefs.pendingSettingsProviderId = null;
      final match = providers.where((p) => p.id == requestedId).firstOrNull;
      if (match != null) {
        _flushIfDirty(exceptId: match.id);
        _loadProviderIntoForm(match);
        return true;
      }
    }
    if (_selectedId != null) {
      if (!providers.any((p) => p.id == _selectedId)) {
        _selectedId = null;
        _subpage = 'main';
        _editingModelId = null;
        return true;
      }
      if (_isComposingAny()) return false;
      final current = providers.firstWhere((p) => p.id == _selectedId);
      final externallyChanged =
          current.name != _syncedName ||
          current.baseUrl != _syncedBaseUrl ||
          current.defaultModel != _syncedModel;
      final cleanForm =
          _ctrl(_ProviderField.name).text == _syncedName &&
          _ctrl(_ProviderField.baseUrl).text == _syncedBaseUrl &&
          _ctrl(_ProviderField.model).text == _syncedModel;
      if (externallyChanged && cleanForm) {
        _applyProviderFields(current);
        return true;
      }
      return false;
    }
    const detailAnchors = <String>{
      'providers.enabled',
      'providers.name',
      'providers.base_url',
      'providers.model',
    };
    final pendingAnchor = widget.controller.prefs.pendingSettingsAnchorKey;
    if (pendingAnchor != null && detailAnchors.contains(pendingAnchor)) {
      if (_isComposingAny()) return false;
      final active = widget.controller.activeProvider ?? providers.first;
      _loadProviderIntoForm(active);
      return true;
    }
    return false;
  }

  void _loadProviderIntoForm(EngineProvider p) {
    final epoch = ++_advLoadEpoch;
    _selectedId = p.id;
    _creating = false;
    _iconPickerOpen = false;
    _showKey = false;
    _subpage = 'main';
    _editingModelId = null;
    _advConfig = const ProviderAdvancedConfig();
    _advLoaded = false;
    _applyProviderFields(p);
    for (final f in const [
      _ProviderField.apiKey,
      _ProviderField.modelFilter,
      _ProviderField.headers,
      _ProviderField.body,
    ]) {
      _ctrl(f).clear();
    }
    _modelFilter = '';
    _storedKeys = const <String>[];
    _revealedKeyIndices.clear();
    unawaited(
      widget.controller.modelCatalogController.ensureCachedModelsLoaded(p.id),
    );
    unawaited(_reloadStoredKeys(p.id, epoch: epoch));
    unawaited(
      widget.controller.loadProviderAdvanced(p.id).then((cfg) {
        if (mounted && _selectedId == p.id && _advLoadEpoch == epoch) {
          setState(() {
            _advConfig = cfg;
            _advLoaded = true;
          });
        }
      }),
    );
    unawaited(
      widget.controller.providerCatalogController
          .loadProviderOverrides(p.id)
          .then((pair) {
            if (!mounted || _selectedId != p.id || _advLoadEpoch != epoch)
              return;
            final headers = _ctrl(_ProviderField.headers);
            final body = _ctrl(_ProviderField.body);
            if (!isImeComposing(headers.value)) headers.text = pair.$1;
            if (!isImeComposing(body.value)) body.text = pair.$2;
          }),
    );
  }

  Future<void> _flushUnsavedConfig(EngineProvider p) async {
    final nextName = _ctrl(_ProviderField.name).text.trim();
    final nextUrl = _ctrl(_ProviderField.baseUrl).text.trim();
    final nextModel = _ctrl(_ProviderField.model).text.trim();
    if (nextName == p.name &&
        nextUrl == p.baseUrl &&
        nextModel == p.defaultModel) {
      return;
    }
    if (nextName.isEmpty || nextUrl.isEmpty) return;
    final ok = await widget.controller.providerCatalogController
        .saveProviderConfig(
          providerId: p.id,
          name: nextName,
          baseUrl: nextUrl,
          defaultModel: nextModel,
        );
    if (ok && mounted && _selectedId == p.id) {
      setState(() {
        _syncedName = nextName;
        _syncedBaseUrl = nextUrl;
        _syncedModel = nextModel;
      });
    }
  }

  Future<void> _reloadStoredKeys(String providerId, {int? epoch}) async {
    final keys = await widget.controller.providerCatalogController
        .loadProviderApiKeys(providerId);
    if (mounted &&
        _selectedId == providerId &&
        (epoch == null || _advLoadEpoch == epoch)) {
      setState(() {
        _storedKeys = keys;
        _revealedKeyIndices.removeWhere((i) => i >= keys.length);
      });
    }
  }

  void _openCreateFlow([EngineProviderPreset? tpl]) {
    setState(() {
      _creating = true;
      _createPreset = tpl;
    });
  }

  Future<void> _pickCustomProviderIcon(EngineProvider p) async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreHostBridge.pickLocalFile(
      title: l10n.t(L10nKey.providerIconCustomUpload),
      filterLabel: l10n.t(L10nKey.settingsProvidersFileFilterImages),
      filterSpec: '*.png;*.webp;*.jpg;*.jpeg',
    );
    if (chosen == null || chosen.isEmpty) return;
    await widget.controller.providerCatalogController.saveProviderConfig(
      providerId: p.id,
      customIconPath: chosen,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    final selected = ctrl.providers
        .where((p) => p.id == _selectedId)
        .firstOrNull;

    Widget buildRightPane() {
      if (_creating) {
        return ProviderCreatePanel(
          controller: ctrl,
          initialPreset: _createPreset,
          onCreated: (created) =>
              setState(() => _loadProviderIntoForm(created)),
          onCancel: () => setState(() => _creating = false),
        );
      }
      if (selected == null) {
        return buildProviderEmptyState(
          theme,
          l10n,
          onOpenCreate: _openCreateFlow,
        );
      }
      if (_subpage == 'advanced') {
        return ProviderAdvancedSubpage(
          controller: ctrl,
          provider: selected,
          initialConfig: _advConfig,
          configLoaded: _advLoaded,
          headersCtrl: _ctrl(_ProviderField.headers),
          headersFocus: _node(_ProviderField.headers),
          bodyCtrl: _ctrl(_ProviderField.body),
          bodyFocus: _node(_ProviderField.body),
          onBack: () => setState(() => _subpage = 'main'),
          onSaved: (next) => setState(() => _advConfig = next),
        );
      }
      if (_subpage == 'model' && _editingModelId != null) {
        final mid = _editingModelId!;
        return ProviderModelConfigSubpage(
          controller: ctrl,
          provider: selected,
          modelId: mid,
          config: _advConfig.modelOverrides[mid] ?? const ModelConfigOverride(),
          configLoaded: _advLoaded,
          onBack: () => setState(() => _subpage = 'main'),
          onSaveOverride: (ov) {
            if (!_advLoaded) return;
            final nextMap = Map<String, ModelConfigOverride>.from(
              _advConfig.modelOverrides,
            )..[mid] = ov;
            final nextCfg = _advConfig.copyWith(modelOverrides: nextMap);
            setState(() {
              _advConfig = nextCfg;
              _subpage = 'main';
            });
            unawaited(
              ctrl.providerCatalogController.saveProviderAdvanced(
                selected.id,
                nextCfg,
              ),
            );
          },
        );
      }
      return _buildDetailPanel(theme, l10n, ctrl, selected);
    }

    final spacing = isPhoneWidth(context) || textScaleOf(context) >= 1.5
        ? 14.0
        : 20.0;
    final activeId = ctrl.activeProvider?.id;
    final searchCtrl = _ctrl(_ProviderField.providerSearch);
    final showSearch = ctrl.providers.length > 3 || searchCtrl.text.isNotEmpty;
    final shown = fuzzyFilter<EngineProvider>(
      ctrl.providers,
      showSearch ? searchCtrl.text : '',
      (p) => <String>[p.name, p.defaultModel, p.dialect, p.baseUrl],
    );

    final List<Widget> bodyChildren;
    if (ctrl.providers.isEmpty || _creating || selected != null) {
      final subpageContent =
          !_creating && selected != null && _subpage == 'main'
          ? bistreColumn([
              SettingsSubpageHeader(
                onBack: _returnToProviderList,
                backLabel: l10n.t(L10nKey.settingsTabProviders),
              ),
              _buildProviderHeader(theme, l10n, ctrl, selected),
              buildRightPane(),
            ], spacing: BistreSpacing.s16)
          : buildRightPane();
      bodyChildren = <Widget>[
        RepaintBoundary(
          child: FolioFadeSlide(
            key: ValueKey<Object>((
              _creating,
              _subpage,
              _selectedId,
              _editingModelId,
            )),
            beginOffset: const Offset(0, 0.014),
            fade: true,
            duration: BistreMotion.travelling,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: subpageContent,
          ),
        ),
      ];
    } else {
      bodyChildren = <Widget>[
        SettingsPageHeader(title: l10n.t(L10nKey.settingsTabProviders)),
        bistreWrap(
          [
            EngravedButton(
              label: l10n.t(L10nKey.providerAddButton),
              compact: true,
              icon: BistreUiIcon.plus,
              iconColor: theme.accentBrass,
              onPressed: () {
                _flushIfDirty();
                _openCreateFlow(ctrl.gateway.providerPresets().firstOrNull);
              },
            ),
            if (showSearch)
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 320),
                child: buildSettingsSearchField(
                  l10n,
                  fieldKey: const ValueKey('providers_sidebar_search'),
                  controller: searchCtrl,
                  focusNode: _node(_ProviderField.providerSearch),
                  placeholder: l10n.t(L10nKey.settingsProvidersSearchProviders),
                  onChanged: () => setState(() {}),
                ),
              ),
          ],
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s8,
          center: true,
        ),
        if (shown.isEmpty)
          BistreLiveStatus.text(
            l10n.t(L10nKey.commonNoMatches),
            padding: BistreSpacing.xy(BistreSpacing.s4, 12),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          BistreSettingsSection(
            children: [
              for (final p in shown)
                ProviderListRow(
                  provider: p,
                  selected: false,
                  cardRow: true,
                  isActiveGlobal: activeId == p.id && p.isReady,
                  onTap: () => _openProviderDetail(p),
                ),
            ],
          ),
      ];
    }

    return SettingsScrollAnchorHost(
      controller: _detailScrollCtrl,
      child: ScrollEdgeFade(
        fadeColor: theme.bgCanvas,
        child: SingleChildScrollView(
          controller: _detailScrollCtrl,
          padding: settingsPagePadding(context, top: 22, bottom: 36),
          child: bistreColumn(bodyChildren, spacing: spacing, max: true),
        ),
      ),
    );
  }

  Widget _buildProviderHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineProvider p,
  ) {
    final isActiveGlobal = ctrl.activeProvider?.id == p.id && p.isReady;
    final loadingModels = ctrl.loadingModelsProviderId == p.id;
    final subtitle = p.defaultModel.isNotEmpty
        ? '${p.defaultModel} · ${p.baseUrl}'
        : p.baseUrl;

    return bistrePanel(
      theme.bgElevated,
      radius: BistreRadius.card,
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      padding: BistreSpacing.xy(14, 12),
      child: LayoutBuilder(
        builder: (context, cardBox) {
          final identityHeader = bistreRow(
            [
              SizedBox.square(
                dimension: 40,
                child: bistrePanel(
                  theme.bgSurface,
                  radius: BistreRadius.card,
                  border: theme.reducedEffects ? theme.borderControl : null,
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
                            isActiveGlobal: isActiveGlobal,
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
                  InkText.caption(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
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
            // Local keyless endpoints can be tested without an API key; keyed providers need a key first.
            EngravedButton(
              label: l10n.t(L10nKey.settingsProviderTestAction),
              compact: true,
              onPressed: loadingModels || (p.requiresApiKey && !p.hasApiKey)
                  ? null
                  : () async {
                      await _flushUnsavedConfig(p);
                      await ctrl.providerCatalogController
                          .testProviderConnection(p.id);
                    },
            ),
            EngravedButton(
              label: l10n.t(L10nKey.settingsProviderAdvancedTitle),
              compact: true,
              onPressed: () {
                _flushIfDirty();
                setState(() => _subpage = 'advanced');
              },
            ),
            if (p.isReady && !isActiveGlobal)
              EngravedButton(
                label: l10n.t(L10nKey.providerActionUseProvider),
                compact: true,
                onPressed: () => unawaited(
                  ctrl.providerCatalogController.setActiveProviderAndModel(
                    p.id,
                    _ctrl(_ProviderField.model).text,
                  ),
                ),
              ),
          ];
          if (cardBox.maxWidth < BistreBreakpoints.compactPane) {
            return bistreColumn([
              identityHeader,
              bistreWrap(actions, spacing: 6, runSpacing: 6, center: true),
            ], spacing: BistreSpacing.s12);
          }
          return LabelControlLayout(
            minLabelWidth: 220,
            stackGap: BistreSpacing.s12,
            label: identityHeader,
            control: bistreWrap(actions, spacing: 6, center: true),
          );
        },
      ),
    );
  }

  Widget _buildDetailPanel(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineProvider p,
  ) {
    final loadedModels = ctrl.modelsForProvider(p.id);
    final loadingModels = ctrl.loadingModelsProviderId == p.id;
    final filteredModels = fuzzyFilter<EngineProviderModel>(
      loadedModels,
      _modelFilter,
      (m) => [m.displayName, m.id, ...capabilitySearchTokens(m.catalog)],
    );

    return bistreColumn([
      if (_isConfigDirty(p))
        SettingsDirtyBar(
          onSave: () => unawaited(_flushUnsavedConfig(p)),
          onDiscard: () => setState(() => _applyProviderFields(p)),
        ),
      ProviderDiagnosticsLedger(
        controller: ctrl,
        provider: p,
        modelCount: loadedModels.length,
        resolvedEndpointUrl: ctrl
            .resolveProviderEndpoint(p.dialect, p.baseUrl)
            .chatUrl,
      ),
      const SizedBox(height: BistreSpacing.s16),

      // API Key Vault Card (per-key list with reveal, promote to primary, remove, and + Add key)
      ProviderApiKeyVaultCard(
        controller: ctrl,
        provider: p,
        storedKeys: _storedKeys,
        revealedIndices: _revealedKeyIndices,
        apiKeyCtrl: _ctrl(_ProviderField.apiKey),
        apiKeyFocus: _node(_ProviderField.apiKey),
        showKey: _showKey,
        autoFetchModels: _advConfig.autoFetchModels,
        onToggleShowKey: () => setState(() => _showKey = !_showKey),
        onToggleRevealIndex: (i) => setState(() {
          if (!_revealedKeyIndices.add(i)) _revealedKeyIndices.remove(i);
        }),
        onFlushUnsavedConfig: () => _flushUnsavedConfig(p),
        onReloadStoredKeys: () => _reloadStoredKeys(p.id),
        onClearRevealed: _revealedKeyIndices.clear,
      ),
      const SizedBox(height: BistreSpacing.s16),

      // The provider itself: on or off, icon, name, address.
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
            onUploadCustom: () => unawaited(_pickCustomProviderIcon(p)),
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
            controller: _ctrl(_ProviderField.name),
            focusNode: _node(_ProviderField.name),
            placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder),
            onChanged: (_) => setState(() {}),
            onSubmitted: () => unawaited(_flushUnsavedConfig(p)),
          ),
          SettingsInputRow(
            anchorKey: 'providers.base_url',
            label: l10n.t(L10nKey.providerFieldBaseUrl),
            controller: _ctrl(_ProviderField.baseUrl),
            focusNode: _node(_ProviderField.baseUrl),
            placeholder: l10n.t(L10nKey.placeholderServerUrl),
            technical: true,
            trailing: buildProviderBaseUrlResetButton(l10n, () {
              final def =
                  ctrl.providerCatalogController
                      .dialectDescriptor(p.dialect)
                      ?.defaultBaseUrl ??
                  '';
              _ctrl(_ProviderField.baseUrl).text = _syncedBaseUrl = def;
              setState(() {});
              unawaited(
                ctrl.providerCatalogController.saveProviderConfig(
                  providerId: p.id,
                  baseUrl: def,
                ),
              );
            }),
            onChanged: (_) => setState(() {}),
            onSubmitted: () => unawaited(_flushUnsavedConfig(p)),
          ),
          buildProviderModelConfigRow(
            l10n,
            providerId: p.id,
            isLocal: p.isLocal,
            loadingModels: loadingModels,
            loadedModels: loadedModels,
            filteredModels: filteredModels,
            modelCtrl: _ctrl(_ProviderField.model),
            modelFocus: _node(_ProviderField.model),
            modelFilterCtrl: _ctrl(_ProviderField.modelFilter),
            modelFilterFocus: _node(_ProviderField.modelFilter),
            onLoadModels: () async {
              await _flushUnsavedConfig(p);
              await ctrl.fetchModelsForProvider(p.id, showErrorToast: true);
            },
            onChanged: () => setState(() {}),
            onSubmitted: () => unawaited(_flushUnsavedConfig(p)),
            onFilterChanged: (q) => setState(() => _modelFilter = q.trim()),
            onSelectModel: (id) {
              setState(() => _ctrl(_ProviderField.model).text = id);
              unawaited(
                ctrl.providerCatalogController.setActiveProviderAndModel(
                  p.id,
                  id,
                ),
              );
            },
            onConfigureModel: (id) => setState(() {
              _editingModelId = id;
              _subpage = 'model';
            }),
            onHideModel: (id) => unawaited(
              ctrl.modelCatalogController.removeModelForProvider(p.id, id),
            ),
          ),
          ...buildProviderFooterActions(
            l10n: l10n,
            provider: p,
            onSave: () => unawaited(_flushUnsavedConfig(p)),
            onDeleteConfirmed: () => unawaited(() async {
              await ctrl.providerCatalogController.deleteProvider(p.id);
              if (!mounted) return;
              setState(() {
                _selectedId = null;
                _syncSelection();
              });
            }()),
          ),
        ],
      ),
    ]);
  }
}
