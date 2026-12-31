import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import 'provider_api_keys_section.dart' show ProviderVaultRecoveryStrip;
import 'provider_detail_panel.dart';
import 'provider_model_config_row.dart';
import 'provider_share_panel.dart';
import 'provider_subpages.dart';
import 'provider_verify_helper.dart';
import 'providers_settings_rows.dart';

/// Full-window Providers Studio with single-column drill-down subpages.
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

enum _ProviderSubpage { main, advanced, model }

class _ProvidersSettingsViewState extends State<ProvidersSettingsView>
    with SettingsControllerListenerMixin<ProvidersSettingsView> {
  String? _selectedId, _editingModelId;
  bool _creating = false, _importing = false, _advLoaded = false;
  bool _overridesLoaded = false;
  String _savedHeadersJson = '', _savedBodyJson = '';
  EngineProviderPreset? _createPreset;
  _ProviderSubpage _subpage = _ProviderSubpage.main;
  ProviderAdvancedConfig _advConfig = const ProviderAdvancedConfig();
  int _advLoadEpoch = 0, _lastAdvRevision = -1, _lastDepth = 0;
  double _drillSign = 1.0;
  (String, String, String) _synced = ('', '', '');

  final ScrollController _detailScrollCtrl = ScrollController();
  final SettingsTextFields _fields = SettingsTextFields(
    ProviderFormField.values.length,
  );

  TextEditingController _ctrl(ProviderFormField f) => _fields.ctrl(f);
  FocusNode _node(ProviderFormField f) => _fields.node(f);

  @override
  Listenable get listenedController => widget.controller.stores.settings;
  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;
  @override
  bool Function()? get registeredBackHandler => _handleSubpageBack;

  @override
  void initState() {
    super.initState();
    _lastAdvRevision = widget.controller.catalog.providerAdvancedRevision;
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

  @override
  void dispose() {
    _detailScrollCtrl.dispose();
    _fields.dispose();
    super.dispose();
  }

  EngineProvider? _selectedProvider() =>
      widget.controller.providers.where((p) => p.id == _selectedId).firstOrNull;

  (String, String, String) _trimmedFields() => (
    _ctrl(ProviderFormField.name).text.trim(),
    _ctrl(ProviderFormField.baseUrl).text.trim(),
    _ctrl(ProviderFormField.model).text.trim(),
  );

  bool _isConfigDirty(EngineProvider p) =>
      _trimmedFields() != (p.name, p.baseUrl, p.defaultModel);

  void _flushIfDirty({String? exceptId}) {
    final p = _selectedProvider();
    if (p != null && p.id != exceptId && !_creating && _isConfigDirty(p)) {
      unawaited(_flushUnsavedConfig(p));
    }
  }

  void _maybeScrollToPendingSection({bool fromBuildPhase = false}) {
    if (widget.controller.pendingSettingsSectionKey != 'provider') return;
    final providers = widget.controller.providers;
    final needSelect = _selectedId == null && providers.isNotEmpty;
    if (!_creating && _subpage == _ProviderSubpage.main && !needSelect) return;
    void apply() {
      _creating = false;
      _subpage = _ProviderSubpage.main;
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

  void _transition(VoidCallback fn, {String? exceptId}) {
    _flushIfDirty(exceptId: exceptId);
    setState(fn);
  }

  void _clearDetailSelection() {
    _selectedId = null;
    _editingModelId = null;
    _subpage = _ProviderSubpage.main;
  }

  void _setSubpage(_ProviderSubpage next, {String? modelId}) => setState(() {
    _subpage = next;
    _editingModelId = modelId;
  });

  bool _isOverridesDirty() =>
      _ctrl(ProviderFormField.headers).text != _savedHeadersJson ||
      _ctrl(ProviderFormField.body).text != _savedBodyJson;

  bool _guardAdvancedBack() {
    if (!_advLoaded || !_overridesLoaded || !_isOverridesDirty()) return true;
    final l10n = BistreLocalizations.of(context);
    final headers = _ctrl(ProviderFormField.headers).text;
    final body = _ctrl(ProviderFormField.body).text;
    if (validateProviderHeadersJson(headers, l10n) != null) {
      _node(ProviderFormField.headers).requestFocus();
      setState(() {});
      return false;
    }
    if (validateProviderBodyJson(body, l10n) != null) {
      _node(ProviderFormField.body).requestFocus();
      setState(() {});
      return false;
    }
    final selected = _selectedProvider();
    if (selected != null) {
      unawaited(_flushOverrides(selected.id, headers, body));
    }
    return true;
  }

  Future<void> _flushOverrides(
    String providerId,
    String headers,
    String body,
  ) async {
    final ok = await widget.controller.providerCatalogController
        .saveProviderOverrides(
          providerId: providerId,
          headersJson: headers,
          bodyJson: body,
        );
    if (ok && mounted && _selectedId == providerId) {
      setState(() {
        _savedHeadersJson = headers;
        _savedBodyJson = body;
      });
    }
  }

  bool _handleSubpageBack() {
    if (!mounted) return false;
    if (_subpage != _ProviderSubpage.main) {
      if (_subpage == _ProviderSubpage.advanced && !_guardAdvancedBack()) {
        return true;
      }
      _setSubpage(_ProviderSubpage.main);
      return true;
    }
    if (_importing || (_creating && widget.controller.providers.isNotEmpty)) {
      setState(() => _importing = _creating = false);
      return true;
    }
    if (_selectedId == null) return false;
    _transition(_clearDetailSelection);
    return true;
  }

  @override
  void onListenedControllerChanged() {
    if (!mounted) return;
    _maybeScrollToPendingSection();
    final changed = _syncSelection();
    final advRev = widget.controller.catalog.providerAdvancedRevision;
    if (advRev != _lastAdvRevision) {
      _lastAdvRevision = advRev;
      if (_selectedId != null) {
        unawaited(_reloadProviderAdvanced(_selectedId!, epoch: _advLoadEpoch));
      }
    }
    if (changed) setState(() {});
  }

  void _applyProviderFields(EngineProvider p) {
    _synced = (p.name, p.baseUrl, p.defaultModel);
    _ctrl(ProviderFormField.name).text = p.name;
    _ctrl(ProviderFormField.baseUrl).text = p.baseUrl;
    _ctrl(ProviderFormField.model).text = p.defaultModel;
  }

  bool _syncSelection() {
    final providers = widget.controller.providers;
    if (providers.isEmpty) {
      final had = _selectedId != null;
      _selectedId = null;
      return had;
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
    if (_selectedId == null) return false;
    final current = _selectedProvider();
    if (current == null) {
      _clearDetailSelection();
      return true;
    }
    const editingFields = [
      ProviderFormField.name,
      ProviderFormField.baseUrl,
      ProviderFormField.model,
      ProviderFormField.apiKey,
    ];
    if (editingFields.any((f) => isImeComposing(_ctrl(f).value))) return false;
    final raw = (
      _ctrl(ProviderFormField.name).text,
      _ctrl(ProviderFormField.baseUrl).text,
      _ctrl(ProviderFormField.model).text,
    );
    if (raw != _synced ||
        (current.name, current.baseUrl, current.defaultModel) == _synced) {
      return false;
    }
    _applyProviderFields(current);
    return true;
  }

  void _loadProviderIntoForm(EngineProvider p) {
    final epoch = ++_advLoadEpoch;
    _selectedId = p.id;
    _creating = _importing = _advLoaded = _overridesLoaded = false;
    _savedHeadersJson = '';
    _savedBodyJson = '';
    _subpage = _ProviderSubpage.main;
    _editingModelId = null;
    _advConfig = const ProviderAdvancedConfig();
    _lastAdvRevision = widget.controller.catalog.providerAdvancedRevision;
    _applyProviderFields(p);
    for (final f in const [
      ProviderFormField.apiKey,
      ProviderFormField.modelFilter,
      ProviderFormField.headers,
      ProviderFormField.body,
    ]) {
      _ctrl(f).clear();
    }
    final ctrl = widget.controller;
    unawaited(ctrl.modelCatalogController.ensureCachedModelsLoaded(p.id));
    unawaited(_reloadProviderAdvanced(p.id, epoch: epoch));
    unawaited(
      ctrl.providerCatalogController.loadProviderOverrides(p.id).then((pair) {
        if (!mounted || _selectedId != p.id || _advLoadEpoch != epoch) return;
        final h = _ctrl(ProviderFormField.headers),
            b = _ctrl(ProviderFormField.body);
        if (!isImeComposing(h.value)) h.text = pair.$1;
        if (!isImeComposing(b.value)) b.text = pair.$2;
        setState(() {
          _savedHeadersJson = pair.$1;
          _savedBodyJson = pair.$2;
          _overridesLoaded = true;
        });
      }),
    );
  }

  Future<void> _flushUnsavedConfig(EngineProvider p) async {
    final (name, url, model) = _trimmedFields();
    if (!_isConfigDirty(p) || name.isEmpty || url.isEmpty) return;
    final ok = await widget.controller.providerCatalogController
        .saveProviderConfig(
          providerId: p.id,
          name: name,
          baseUrl: url,
          defaultModel: model,
        );
    if (ok && mounted && _selectedId == p.id) {
      setState(() => _synced = (name, url, model));
    }
  }

  Future<void> _reloadProviderAdvanced(
    String providerId, {
    required int epoch,
  }) async {
    final cfg = await widget.controller.loadProviderAdvanced(providerId);
    if (mounted && _selectedId == providerId && _advLoadEpoch == epoch) {
      setState(() {
        _advConfig = cfg;
        _advLoaded = true;
      });
    }
  }

  void _deleteSelected(EngineProvider selected) => unawaited(() async {
    await widget.controller.providerCatalogController.deleteProvider(
      selected.id,
    );
    if (!mounted) return;
    setState(() {
      _clearDetailSelection();
      _syncSelection();
    });
  }());

  void _saveModelOverride(
    EngineProvider selected,
    String modelId,
    ModelConfigOverride ov, {
    bool closeSubpage = true,
    bool fromDeactivate = false,
  }) {
    if (!_advLoaded) return;
    final nextCfg = _advConfig.copyWith(
      modelOverrides: {..._advConfig.modelOverrides, modelId: ov},
    );
    if (fromDeactivate) {
      _advConfig = nextCfg;
    } else {
      setState(() {
        _advConfig = nextCfg;
        if (closeSubpage) _subpage = _ProviderSubpage.main;
      });
    }
    unawaited(
      widget.controller.providerCatalogController.saveProviderAdvanced(
        selected.id,
        nextCfg,
      ),
    );
  }

  Widget _buildActiveSurface(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    EngineProvider? selected, {
    required bool vaultUnavailable,
  }) {
    void onReady(EngineProvider c) => setState(() => _loadProviderIntoForm(c));
    if (_importing) {
      return ProviderShareImportSubpage(
        controller: ctrl,
        onBack: () => setState(() => _importing = false),
        onImported: onReady,
      );
    }
    if (_creating) {
      return ProviderCreatePanel(
        controller: ctrl,
        initialPreset: _createPreset,
        onCreated: onReady,
        onCancel: () => setState(() => _creating = false),
      );
    }
    if (ctrl.providers.isEmpty) {
      return buildProviderEmptyState(
        theme,
        l10n,
        onOpenCreate: (tpl) => setState(() {
          _creating = true;
          _createPreset = tpl;
        }),
      );
    }
    if (selected == null) {
      return ProviderListOverview(
        providers: ctrl.providers,
        activeProviderId: ctrl.activeProvider?.id,
        searchCtrl: _ctrl(ProviderFormField.providerSearch),
        searchFocus: _node(ProviderFormField.providerSearch),
        onSearchChanged: () => setState(() {}),
        onAddProvider: () => _transition(() {
          _creating = true;
          _createPreset = ctrl.gateway.providerPresets().firstOrNull;
        }),
        onImportShareCode: () => _transition(() => _importing = true),
        onSelectProvider: (p) =>
            _transition(() => _loadProviderIntoForm(p), exceptId: p.id),
      );
    }
    final backToMain = () => _setSubpage(_ProviderSubpage.main);
    return switch (_subpage) {
      _ProviderSubpage.advanced => ProviderAdvancedSubpage(
        controller: ctrl,
        provider: selected,
        initialConfig: _advConfig,
        configLoaded: _advLoaded && _overridesLoaded,
        headersCtrl: _ctrl(ProviderFormField.headers),
        headersFocus: _node(ProviderFormField.headers),
        bodyCtrl: _ctrl(ProviderFormField.body),
        bodyFocus: _node(ProviderFormField.body),
        savedHeadersJson: _savedHeadersJson,
        savedBodyJson: _savedBodyJson,
        onOverridesSaved: (headers, body) {
          if (!mounted || _selectedId != selected.id) return;
          setState(() {
            _savedHeadersJson = headers;
            _savedBodyJson = body;
          });
        },
        onBack: backToMain,
        onSaved: (next) => setState(() => _advConfig = next),
      ),
      _ProviderSubpage.model when _editingModelId != null =>
        ProviderModelConfigSubpage(
          controller: ctrl,
          provider: selected,
          modelId: _editingModelId!,
          config:
              _advConfig.modelOverrides[_editingModelId!] ??
              const ModelConfigOverride(),
          configLoaded: _advLoaded,
          onBack: backToMain,
          onSaveOverride: (ov) =>
              _saveModelOverride(selected, _editingModelId!, ov),
          onAutoSaveOverride: (ov, {fromDeactivate = false}) =>
              _saveModelOverride(
                selected,
                _editingModelId!,
                ov,
                closeSubpage: false,
                fromDeactivate: fromDeactivate,
              ),
        ),
      _ProviderSubpage.main || _ProviderSubpage.model => ProviderDetailPanel(
        key: ValueKey<String>(selected.id),
        controller: ctrl,
        provider: selected,
        fields: _fields,
        isDirty: _isConfigDirty(selected),
        autoFetchModels: _advConfig.autoFetchModels,
        keysRevision: ctrl.catalog.providerKeysRevision,
        suppressEnabledAnchor: vaultUnavailable,
        onBack: () => _transition(_clearDetailSelection),
        onAdvanced: () => _transition(() {
          _subpage = _ProviderSubpage.advanced;
          _editingModelId = null;
        }),
        onSaveConfig: () => _flushUnsavedConfig(selected),
        onDiscardConfig: () => setState(() => _applyProviderFields(selected)),
        onFieldChanged: () => setState(() {}),
        onConfigureModel: (id) =>
            _setSubpage(_ProviderSubpage.model, modelId: id),
        onDeleteConfirmed: () => _deleteSelected(selected),
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller, selected = _selectedProvider();
    final vaultUnavailable = ProviderVaultRecoveryStrip.isVaultUnavailable(
      ctrl,
    );
    final depth = _subpage != _ProviderSubpage.main
        ? 2
        : (_creating || _importing || selected != null ? 1 : 0);
    if (depth != _lastDepth) {
      _drillSign = depth >= _lastDepth ? 1.0 : -1.0;
      _lastDepth = depth;
    }
    return settingsScrollPage(
      context,
      controller: _detailScrollCtrl,
      bottom: 36,
      child: bistreColumn([
        if (vaultUnavailable) ProviderVaultRecoveryStrip(controller: ctrl),
        RepaintBoundary(
          child: FolioSwitchTransition(
            transitionKey: (
              _creating,
              _importing,
              _subpage,
              _selectedId,
              _editingModelId,
            ),
            beginOffset: Offset(0.03 * _drillSign, 0),
            duration: BistreMotion.travelling,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: _buildActiveSurface(
              theme,
              l10n,
              ctrl,
              selected,
              vaultUnavailable: vaultUnavailable,
            ),
          ),
        ),
      ], spacing: BistreSpacing.s16),
    );
  }
}
