import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import 'provider_detail_panel.dart';
import 'provider_model_config_row.dart';
import 'provider_share_panel.dart';
import 'provider_subpages.dart';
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
  EngineProviderPreset? _createPreset;
  _ProviderSubpage _subpage = _ProviderSubpage.main;
  ProviderAdvancedConfig _advConfig = const ProviderAdvancedConfig();
  int _advLoadEpoch = 0, _lastAdvRevision = -1;
  String _syncedName = '', _syncedBaseUrl = '', _syncedModel = '';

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

  bool _isConfigDirty(EngineProvider p) =>
      _ctrl(ProviderFormField.name).text.trim() != p.name ||
      _ctrl(ProviderFormField.baseUrl).text.trim() != p.baseUrl ||
      _ctrl(ProviderFormField.model).text.trim() != p.defaultModel;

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

  void _clearDetailSelection() {
    _selectedId = _editingModelId = null;
    _subpage = _ProviderSubpage.main;
  }

  void _returnToProviderList() {
    _flushIfDirty();
    setState(_clearDetailSelection);
  }

  bool _handleSubpageBack() {
    if (!mounted) return false;
    if (_subpage != _ProviderSubpage.main) {
      setState(() {
        _subpage = _ProviderSubpage.main;
        _editingModelId = null;
      });
      return true;
    }
    if (_importing) {
      setState(() => _importing = false);
      return true;
    }
    if (_creating && widget.controller.providers.isNotEmpty) {
      setState(() => _creating = false);
      return true;
    }
    if (_selectedId == null) return false;
    _returnToProviderList();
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

  bool _isComposingAny() => const [
    ProviderFormField.name,
    ProviderFormField.baseUrl,
    ProviderFormField.model,
    ProviderFormField.apiKey,
  ].any((f) => isImeComposing(_ctrl(f).value));

  void _applyProviderFields(EngineProvider p) {
    _ctrl(ProviderFormField.name).text = _syncedName = p.name;
    _ctrl(ProviderFormField.baseUrl).text = _syncedBaseUrl = p.baseUrl;
    _ctrl(ProviderFormField.model).text = _syncedModel = p.defaultModel;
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
    final current = providers.where((p) => p.id == _selectedId).firstOrNull;
    if (current == null) {
      _clearDetailSelection();
      return true;
    }
    if (_isComposingAny()) return false;
    final externallyChanged =
        current.name != _syncedName ||
        current.baseUrl != _syncedBaseUrl ||
        current.defaultModel != _syncedModel;
    final cleanForm =
        _ctrl(ProviderFormField.name).text == _syncedName &&
        _ctrl(ProviderFormField.baseUrl).text == _syncedBaseUrl &&
        _ctrl(ProviderFormField.model).text == _syncedModel;
    if (externallyChanged && cleanForm) {
      _applyProviderFields(current);
      return true;
    }
    return false;
  }

  void _loadProviderIntoForm(EngineProvider p) {
    final epoch = ++_advLoadEpoch;
    _selectedId = p.id;
    _creating = _importing = _advLoaded = false;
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
        final headers = _ctrl(ProviderFormField.headers);
        final body = _ctrl(ProviderFormField.body);
        if (!isImeComposing(headers.value)) headers.text = pair.$1;
        if (!isImeComposing(body.value)) body.text = pair.$2;
      }),
    );
  }

  Future<void> _flushUnsavedConfig(EngineProvider p) async {
    final name = _ctrl(ProviderFormField.name).text.trim();
    final url = _ctrl(ProviderFormField.baseUrl).text.trim();
    final model = _ctrl(ProviderFormField.model).text.trim();
    if (!_isConfigDirty(p) || name.isEmpty || url.isEmpty) return;
    final ok = await widget.controller.providerCatalogController
        .saveProviderConfig(
          providerId: p.id,
          name: name,
          baseUrl: url,
          defaultModel: model,
        );
    if (ok && mounted && _selectedId == p.id) {
      setState(() {
        _syncedName = name;
        _syncedBaseUrl = url;
        _syncedModel = model;
      });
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
    ModelConfigOverride ov,
  ) {
    if (!_advLoaded) return;
    final nextCfg = _advConfig.copyWith(
      modelOverrides: {..._advConfig.modelOverrides, modelId: ov},
    );
    setState(() {
      _advConfig = nextCfg;
      _subpage = _ProviderSubpage.main;
    });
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
    EngineProvider? selected,
  ) {
    if (_importing) {
      return ProviderShareImportSubpage(
        controller: ctrl,
        onBack: () => setState(() => _importing = false),
        onImported: (created) => setState(() => _loadProviderIntoForm(created)),
      );
    }
    if (_creating) {
      return ProviderCreatePanel(
        controller: ctrl,
        initialPreset: _createPreset,
        onCreated: (created) => setState(() => _loadProviderIntoForm(created)),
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
        onAddProvider: () {
          _flushIfDirty();
          setState(() {
            _creating = true;
            _createPreset = ctrl.gateway.providerPresets().firstOrNull;
          });
        },
        onImportShareCode: () {
          _flushIfDirty();
          setState(() => _importing = true);
        },
        onSelectProvider: (p) {
          _flushIfDirty(exceptId: p.id);
          setState(() => _loadProviderIntoForm(p));
        },
      );
    }
    final backToMain = () => setState(() => _subpage = _ProviderSubpage.main);
    return switch (_subpage) {
      _ProviderSubpage.advanced => ProviderAdvancedSubpage(
        controller: ctrl,
        provider: selected,
        initialConfig: _advConfig,
        configLoaded: _advLoaded,
        headersCtrl: _ctrl(ProviderFormField.headers),
        headersFocus: _node(ProviderFormField.headers),
        bodyCtrl: _ctrl(ProviderFormField.body),
        bodyFocus: _node(ProviderFormField.body),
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
        ),
      _ProviderSubpage.main || _ProviderSubpage.model => ProviderDetailPanel(
        key: ValueKey<String>(selected.id),
        controller: ctrl,
        provider: selected,
        fields: _fields,
        isDirty: _isConfigDirty(selected),
        autoFetchModels: _advConfig.autoFetchModels,
        keysRevision: ctrl.catalog.providerKeysRevision,
        onBack: _returnToProviderList,
        onAdvanced: () {
          _flushIfDirty();
          setState(() => _subpage = _ProviderSubpage.advanced);
        },
        onSaveConfig: () => _flushUnsavedConfig(selected),
        onDiscardConfig: () => setState(() => _applyProviderFields(selected)),
        onFieldChanged: () => setState(() {}),
        onConfigureModel: (id) => setState(() {
          _editingModelId = id;
          _subpage = _ProviderSubpage.model;
        }),
        onDeleteConfirmed: () => _deleteSelected(selected),
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final ctrl = widget.controller;
    return SettingsScrollAnchorHost(
      controller: _detailScrollCtrl,
      child: ScrollEdgeFade(
        fadeColor: theme.bgCanvas,
        child: SingleChildScrollView(
          controller: _detailScrollCtrl,
          padding: settingsPagePadding(context, top: 22, bottom: 36),
          child: RepaintBoundary(
            child: FolioFadeSlide(
              key: ValueKey<Object>((
                _creating,
                _importing,
                _subpage,
                _selectedId,
                _editingModelId,
              )),
              beginOffset: const Offset(0, 0.014),
              fade: true,
              duration: BistreMotion.travelling,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              child: _buildActiveSurface(
                theme,
                BistreLocalizations.of(context),
                ctrl,
                _selectedProvider(),
              ).rail(),
            ),
          ),
        ),
      ),
    );
  }
}
