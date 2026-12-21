import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import 'default_models_settings_view.dart';
import 'provider_api_keys_section.dart';
import 'provider_presets.dart';
import 'provider_share_import.dart';
import 'provider_subpages.dart';
import 'providers_settings_rows.dart';

/// Full-window Providers & Keys Studio:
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

class _ProvidersSettingsViewState extends State<ProvidersSettingsView> {
  String? _selectedId;
  bool _creating = false;
  bool _mobileShowingDetail = false;
  bool _lastWide = true;
  bool _showKey = false;
  bool _iconPickerOpen = false;
  bool _confirmDelete = false;
  bool _shareWithKey = false;
  ProviderPreset? _createPreset;
  String _subpage = 'main'; // main | advanced | model
  String? _editingModelId;
  ProviderAdvancedConfig _advConfig = const ProviderAdvancedConfig();
  int _advLoadEpoch = 0;
  bool _advLoaded = false;
  List<String> _storedKeys = const <String>[];
  final Set<int> _revealedKeyIndices = <int>{};
  String _syncedName = '';
  String _syncedBaseUrl = '';
  String _syncedModel = '';

  final ScrollController _masterScrollCtrl = ScrollController();
  final ScrollController _detailScrollCtrl = ScrollController();
  final GlobalKey _defaultModelsKey = GlobalKey();

  // Edit form controllers.
  final List<TextEditingController> _ctrls =
      List<TextEditingController>.generate(
        _ProviderField.values.length,
        (_) => TextEditingController(),
        growable: false,
      );
  final List<FocusNode> _focus = List<FocusNode>.generate(
    _ProviderField.values.length,
    (_) => FocusNode(),
    growable: false,
  );
  TextEditingController _ctrl(_ProviderField f) => _ctrls[f.index];
  FocusNode _node(_ProviderField f) => _focus[f.index];
  String _modelFilter = '';

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    widget.onRegisterBackHandler?.call(_handleSubpageBack);
    _syncSelection();
    _maybeScrollToPendingSection(fromBuildPhase: true);
  }

  @override
  void didUpdateWidget(covariant ProvidersSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    if (oldWidget.onRegisterBackHandler != widget.onRegisterBackHandler) {
      oldWidget.onRegisterBackHandler?.call(null);
      widget.onRegisterBackHandler?.call(_handleSubpageBack);
    }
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
    if (widget.controller.pendingSettingsSectionKey != 'default_models') return;
    if (_creating ||
        _subpage != 'main' ||
        (!_lastWide && _mobileShowingDetail)) {
      void reset() {
        _creating = false;
        _subpage = 'main';
        _mobileShowingDetail = false;
      }

      if (fromBuildPhase) {
        reset();
      } else if (mounted) {
        setState(reset);
      }
    }
    scrollToPendingSettingsSection(
      contextOf: () => context,
      isMounted: () => mounted,
      pendingKey: () => widget.controller.pendingSettingsSectionKey,
      expectedKey: 'default_models',
      targetKey: _defaultModelsKey,
      scrollController: () => _lastWide ? _detailScrollCtrl : _masterScrollCtrl,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      clearPending: widget.controller.clearPendingSettingsSectionKey,
    );
  }

  bool _handleSubpageBack() {
    if (!mounted) return false;
    if (_subpage != 'main') {
      setState(() {
        _subpage = 'main';
        _editingModelId = null;
      });
      return true;
    }
    if (!_lastWide && (_mobileShowingDetail || _creating)) {
      if (widget.controller.providers.isNotEmpty) {
        setState(() {
          _creating = false;
          _mobileShowingDetail = false;
        });
        return true;
      }
    }
    return false;
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _maybeScrollToPendingSection();
    if (_syncSelection()) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    widget.controller.removeListener(_onControllerChanged);
    disposeNotifiers(<ChangeNotifier>[
      _masterScrollCtrl,
      _detailScrollCtrl,
      ..._ctrls,
      ..._focus,
    ]);
    super.dispose();
  }

  bool _isComposingAny() =>
      isImeComposing(_ctrl(_ProviderField.name).value) ||
      isImeComposing(_ctrl(_ProviderField.baseUrl).value) ||
      isImeComposing(_ctrl(_ProviderField.model).value) ||
      isImeComposing(_ctrl(_ProviderField.apiKey).value);

  void _applyProviderFields(EngineProvider p) {
    _syncedName = p.name;
    _syncedBaseUrl = p.baseUrl;
    _syncedModel = p.defaultModel;
    _ctrl(_ProviderField.name).text = p.name;
    _ctrl(_ProviderField.baseUrl).text = p.baseUrl;
    _ctrl(_ProviderField.model).text = p.defaultModel;
  }

  bool _syncSelection() {
    final providers = widget.controller.providers;
    if (providers.isEmpty) {
      if (_selectedId == null) return false;
      _selectedId = null;
      return true;
    }
    if (_selectedId != null && providers.any((p) => p.id == _selectedId)) {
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
    if (_isComposingAny()) return false;
    final active = widget.controller.activeProvider ?? providers.first;
    _loadProviderIntoForm(active);
    return true;
  }

  void _loadProviderIntoForm(EngineProvider p) {
    final epoch = ++_advLoadEpoch;
    _selectedId = p.id;
    _creating = false;
    _confirmDelete = false;
    _shareWithKey = false;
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
    unawaited(widget.controller.ensureCachedModelsLoaded(p.id));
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
      widget.controller.loadProviderOverrides(p.id).then((pair) {
        if (!mounted || _selectedId != p.id || _advLoadEpoch != epoch) return;
        final headers = _ctrl(_ProviderField.headers);
        final body = _ctrl(_ProviderField.body);
        if (!isImeComposing(headers.value)) headers.text = pair.$1;
        if (!isImeComposing(body.value)) body.text = pair.$2;
      }),
    );
  }

  void _openImportFlow() {
    _flushIfDirty();
    setState(() {
      _creating = false;
      _confirmDelete = false;
      _subpage = 'import';
      _mobileShowingDetail = true;
    });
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
    final ok = await widget.controller.saveProviderConfig(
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
    final keys = await widget.controller.loadProviderApiKeys(providerId);
    if (mounted &&
        _selectedId == providerId &&
        (epoch == null || _advLoadEpoch == epoch)) {
      setState(() {
        _storedKeys = keys;
        _revealedKeyIndices.removeWhere((i) => i >= keys.length);
      });
    }
  }

  void _openCreateFlow([ProviderPreset? tpl]) {
    setState(() {
      _creating = true;
      _mobileShowingDetail = true;
      _confirmDelete = false;
      _createPreset = tpl;
    });
  }

  Future<void> _pickCustomProviderIcon(EngineProvider p) async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.providerIconCustomUpload),
      filterLabel: l10n.t(L10nKey.settingsProvidersFileFilterImages),
      filterSpec: '*.png;*.webp;*.jpg;*.jpeg',
    );
    if (chosen == null || chosen.isEmpty) return;
    await widget.controller.saveProviderConfig(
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
      if (_subpage == 'import') {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsSubpageHeader(
              onBack: () => setState(() => _subpage = 'main'),
            ),
            const SizedBox(height: BistreSpacing.s16),
            ProviderShareImportCard(
              controller: ctrl,
              autofocus: true,
              onImported: (created) =>
                  setState(() => _loadProviderIntoForm(created)),
            ),
          ],
        );
      }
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
          onOpenImport: _openImportFlow,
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
            unawaited(ctrl.saveProviderAdvanced(selected.id, nextCfg));
          },
        );
      }
      return _buildDetailPanel(theme, l10n, ctrl, selected);
    }

    final showDefaults = !_creating && _subpage == 'main';
    final showDetailOnly =
        ctrl.providers.isEmpty ||
        _creating ||
        _subpage != 'main' ||
        _mobileShowingDetail;
    final showMobileBack = ctrl.providers.isNotEmpty && _subpage == 'main';

    return SettingsMasterDetailPane(
      showingDetail: showDetailOnly,
      desktopRailWidth: 264,
      masterScrollController: _masterScrollCtrl,
      detailScrollController: _detailScrollCtrl,
      onWideChanged: (wide) => _lastWide = wide,
      mobileBackLabel: showMobileBack
          ? l10n.t(L10nKey.settingsTabProviders)
          : null,
      onMobileBack: showMobileBack
          ? () {
              _flushIfDirty();
              setState(() {
                _creating = false;
                _mobileShowingDetail = false;
              });
            }
          : null,
      masterChildrenBuilder: (context, wide) => <Widget>[
        buildProviderSidebarList(
          theme: theme,
          l10n: l10n,
          ctrl: ctrl,
          searchCtrl: _ctrl(_ProviderField.providerSearch),
          searchFocus: _node(_ProviderField.providerSearch),
          creating: _creating,
          subpage: _subpage,
          selectedId: _selectedId,
          phone: !wide,
          onSearchChanged: () => setState(() {}),
          onOpenCreate: (tpl) {
            _flushIfDirty();
            _openCreateFlow(tpl);
          },
          onOpenImport: _openImportFlow,
          onSelectProvider: (p) {
            _flushIfDirty(exceptId: p.id);
            setState(() {
              _loadProviderIntoForm(p);
              if (!wide) _mobileShowingDetail = true;
            });
          },
        ),
        if (!wide) ...[
          const SizedBox(height: BistreSpacing.s24),
          DefaultModelsSettingsView(
            key: _defaultModelsKey,
            controller: ctrl,
            embedded: true,
          ),
        ],
      ],
      detailChildrenBuilder: (context, wide) => <Widget>[
        buildRightPane(),
        if (wide && showDefaults) ...[
          const SizedBox(height: BistreSpacing.s24),
          const FolioDivider(),
          const SizedBox(height: BistreSpacing.s24),
          DefaultModelsSettingsView(
            key: _defaultModelsKey,
            controller: ctrl,
            embedded: true,
          ),
        ],
      ],
    );
  }

  Widget _buildDetailPanel(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineProvider p,
  ) {
    final isActiveGlobal = ctrl.activeProvider?.id == p.id && p.isReady;
    final loadedModels = ctrl.modelsForProvider(p.id);
    final loadingModels = ctrl.loadingModelsProviderId == p.id;
    final filteredModels = _modelFilter.isEmpty
        ? loadedModels
        : loadedModels
              .where(
                (m) =>
                    m.id.toLowerCase().contains(_modelFilter) ||
                    m.displayName.toLowerCase().contains(_modelFilter),
              )
              .toList(growable: false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_isConfigDirty(p))
          SettingsDirtyBar(
            onSave: () => unawaited(_flushUnsavedConfig(p)),
            onDiscard: () => setState(() => _applyProviderFields(p)),
          ),
        // Top Identity Card
        FolioSurface(
          tone: FolioTone.elevated,
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
          borderRadius: 12,
          boxShadow: theme.cardShadow,
          child: LayoutBuilder(
            builder: (context, cardBox) {
              final identityHeader = Row(
                children: [
                  LabIcon(
                    iconSlug: p.iconSlug,
                    customIconPath: p.customIconPath,
                    dialect: p.dialect,
                    providerName: p.name,
                    size: 24,
                    framed: true,
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            InkText(
                              p.name,
                              role: InkTextRole.titleMedium,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            WaxSealBadge(
                              label: isActiveGlobal
                                  ? l10n.t(L10nKey.providerStatusActive)
                                  : (p.isReady
                                        ? l10n.t(
                                            L10nKey.providerStatusConnected,
                                          )
                                        : l10n.t(
                                            L10nKey.providerStatusNotConnected,
                                          )),
                              status: p.isReady
                                  ? WaxSealStatus.ok
                                  : WaxSealStatus.warn,
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        InkText(
                          p.baseUrl,
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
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
                          await ctrl.testProviderConnection(p.id);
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
                      ctrl.setActiveProviderAndModel(
                        p.id,
                        _ctrl(_ProviderField.model).text,
                      ),
                    ),
                  ),
              ];
              if (cardBox.maxWidth < BistreBreakpoints.compactPane) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    identityHeader,
                    const SizedBox(height: BistreSpacing.s12),
                    BistreActionBar(secondary: actions, breakpoint: 460),
                  ],
                );
              }
              return LabelControlLayout(
                minLabelWidth: 220,
                stackGap: BistreSpacing.s12,
                label: identityHeader,
                control: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: actions,
                ),
              );
            },
          ),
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
            SettingsToggleRow(
              label: l10n.t(L10nKey.providerEnabledToggle),
              value: p.isEnabled,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              onChanged: (v) => unawaited(
                ctrl.saveProviderConfig(providerId: p.id, isEnabled: v),
              ),
            ),
            ProviderIconRow(
              searchFieldKey: const ValueKey<String>('provider_icon_search'),
              iconSlug: p.iconSlug,
              customIconPath: p.customIconPath,
              dialect: p.dialect,
              providerName: p.name,
              open: _iconPickerOpen,
              maxHeight: 240,
              onToggle: () =>
                  setState(() => _iconPickerOpen = !_iconPickerOpen),
              onUploadCustom: () => unawaited(_pickCustomProviderIcon(p)),
              onClearCustom: () => unawaited(
                ctrl.saveProviderConfig(providerId: p.id, customIconPath: ''),
              ),
              onSelected: (e) {
                setState(() => _iconPickerOpen = false);
                unawaited(
                  ctrl.saveProviderConfig(
                    providerId: p.id,
                    iconSlug: e.slug,
                    customIconPath: '',
                  ),
                );
              },
            ),
            SettingsInputRow(
              label: l10n.t(L10nKey.providerFieldName),
              controller: _ctrl(_ProviderField.name),
              focusNode: _node(_ProviderField.name),
              placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder),
              onChanged: (_) => setState(() {}),
              onSubmitted: () => unawaited(_flushUnsavedConfig(p)),
            ),
            SettingsInputRow(
              label: l10n.t(L10nKey.providerFieldBaseUrl),
              controller: _ctrl(_ProviderField.baseUrl),
              focusNode: _node(_ProviderField.baseUrl),
              placeholder: l10n.t(L10nKey.placeholderServerUrl),
              trailing: EngravedButton(
                label: l10n.t(L10nKey.settingsAppearanceFontReset),
                compact: true,
                onPressed: () {
                  final def =
                      ctrl.dialectDescriptor(p.dialect)?.defaultBaseUrl ?? '';
                  setState(() {
                    _ctrl(_ProviderField.baseUrl).text = def;
                    _syncedBaseUrl = def;
                  });
                  unawaited(
                    ctrl.saveProviderConfig(providerId: p.id, baseUrl: def),
                  );
                },
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: () => unawaited(_flushUnsavedConfig(p)),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.providerFieldModel),
              trailing: EngravedButton(
                label: loadingModels
                    ? l10n.t(L10nKey.providerActionLoadingModels)
                    : l10n.t(L10nKey.providerActionLoadModels),
                compact: true,
                onPressed: loadingModels
                    ? null
                    : () async {
                        await _flushUnsavedConfig(p);
                        await ctrl.fetchModelsForProvider(
                          p.id,
                          showErrorToast: true,
                        );
                      },
              ),
              bottom: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: QuillInput(
                          controller: _ctrl(_ProviderField.model),
                          focusNode: _node(_ProviderField.model),
                          placeholder: l10n.t(
                            L10nKey.providerFieldModelPlaceholder,
                          ),
                          maxLines: 1,
                          submitOnEnter: false,
                          onChanged: (_) => setState(() {}),
                          onSubmitted: () => unawaited(_flushUnsavedConfig(p)),
                        ),
                      ),
                      const SizedBox(width: 6),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _ctrl(_ProviderField.model),
                        builder: (context, value, _) {
                          final activeModel = value.text.trim();
                          return BistreIconButton(
                            icon: BistreUiIcon.settings,
                            semanticsLabel: l10n.t(
                              L10nKey.providerModelSettings,
                            ),
                            onPressed: activeModel.isEmpty
                                ? null
                                : () => setState(() {
                                    _editingModelId = activeModel;
                                    _subpage = 'model';
                                  }),
                          );
                        },
                      ),
                    ],
                  ),
                  if (loadedModels.isNotEmpty)
                    ProviderModelsList(
                      providerId: p.id,
                      selectedModelId: _ctrl(_ProviderField.model).text.trim(),
                      models: filteredModels,
                      filterCtrl: _ctrl(_ProviderField.modelFilter),
                      filterFocus: _node(_ProviderField.modelFilter),
                      onFilterChanged: (q) =>
                          setState(() => _modelFilter = q.trim().toLowerCase()),
                      onSelectModel: (id) {
                        setState(() => _ctrl(_ProviderField.model).text = id);
                        unawaited(ctrl.setActiveProviderAndModel(p.id, id));
                      },
                      onConfigureModel: (id) => setState(() {
                        _editingModelId = id;
                        _subpage = 'model';
                      }),
                      onHideModel: (id) =>
                          unawaited(ctrl.removeModelForProvider(p.id, id)),
                    ),
                ],
              ),
            ),
            ...buildProviderFooterActions(
              theme: theme,
              l10n: l10n,
              ctrl: ctrl,
              provider: p,
              shareWithKey: _shareWithKey,
              onShareWithKeyChanged: (v) => setState(() => _shareWithKey = v),
              confirmDelete: _confirmDelete,
              onSave: () => unawaited(_flushUnsavedConfig(p)),
              onDeletePressed: () async {
                if (!_confirmDelete) {
                  setState(() => _confirmDelete = true);
                  return;
                }
                await ctrl.deleteProvider(p.id);
                if (mounted) {
                  setState(() {
                    _confirmDelete = false;
                    _selectedId = null;
                    _mobileShowingDetail = false;
                    _syncSelection();
                  });
                }
              },
            ),
          ],
        ),
      ],
    );
  }
}
