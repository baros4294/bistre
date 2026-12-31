import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/providers/provider_verify_helper.dart';
import '../shell/controller/folio_controller.dart';
import 'onboarding_setup_parts.dart';

/// First-run onboarding and provider setup surface. Renders one single-column
/// rounded-rectangle card with searchable vertical provider selection and
/// critically damped step transitions (`0 ms` under reduced motion).
class ProviderQuickSetupCard extends StatefulWidget {
  const ProviderQuickSetupCard({
    super.key,
    required this.controller,
    required this.onOpenProviders,
  });

  final FolioController controller;
  final VoidCallback onOpenProviders;

  @override
  State<ProviderQuickSetupCard> createState() => _ProviderQuickSetupCardState();
}

enum _SetupFormMode { keyedStarter, keylessStarter, customServer }

class _ProviderQuickSetupCardState extends State<ProviderQuickSetupCard> {
  static const _kCustomId = '__custom_local__';
  static const _kStarterOrder = [
    'openai',
    'google_gemini',
    'anthropic',
    'openrouter',
  ];

  final _ctrls = List.generate(4, (_) => TextEditingController());
  final _focus = List.generate(4, (_) => FocusNode());
  late String _selectedId;
  bool _userSelected = false;
  bool _showKey = false, _showCustomKey = false;
  bool _saving = false, _verificationFailed = false;
  (int, String)? _fieldError;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    widget.controller.catalog.addListener(_onCatalogChanged);
    final starters = _starterProviders();
    _selectedId = starters.isNotEmpty ? starters.first.id : _kCustomId;
    _syncFieldsForSelection(null, _resolveSelected(starters));
  }

  @override
  void didUpdateWidget(covariant ProviderQuickSetupCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.catalog.removeListener(_onCatalogChanged);
      widget.controller.catalog.addListener(_onCatalogChanged);
    }
    _reconcileSelection(notify: false);
  }

  @override
  void dispose() {
    widget.controller.catalog.removeListener(_onCatalogChanged);
    for (final n in [..._ctrls, ..._focus]) {
      n.dispose();
    }
    super.dispose();
  }

  void _onCatalogChanged() {
    if (!mounted) return;
    _reconcileSelection(notify: true);
  }

  List<EngineProvider> _starterProviders() {
    final all = widget.controller.providers;
    final byId = {for (final p in all) p.id: p};
    final seen = <String>{};
    return [
      for (final id in _kStarterOrder)
        if (byId[id] case final p? when seen.add(p.id)) p,
      for (final p in all)
        if (seen.add(p.id)) p,
    ];
  }

  EngineProvider? _resolveSelected(List<EngineProvider> starters) =>
      _selectedId == _kCustomId
      ? null
      : starters.where((p) => p.id == _selectedId).firstOrNull ??
            starters.firstOrNull;

  _SetupFormMode _resolveMode(EngineProvider? selected) {
    if (selected == null) return _SetupFormMode.customServer;
    return selected.requiresApiKey
        ? _SetupFormMode.keyedStarter
        : _SetupFormMode.keylessStarter;
  }

  void _reconcileSelection({required bool notify}) {
    final starters = _starterProviders();
    final prevId = _selectedId;
    final prevSelected = _resolveSelected(starters);
    final nextId = _nextSelectedId(starters);
    if (nextId != prevId) {
      _selectedId = nextId;
      _syncFieldsForSelection(prevSelected, _resolveSelected(starters));
      _resetError();
    }
    if (notify) setState(() {});
  }

  String _nextSelectedId(List<EngineProvider> starters) {
    if (!_userSelected) {
      return starters.isNotEmpty ? starters.first.id : _kCustomId;
    }
    if (_selectedId == _kCustomId) return _kCustomId;
    if (starters.any((p) => p.id == _selectedId)) return _selectedId;
    return starters.isNotEmpty ? starters.first.id : _kCustomId;
  }

  void _syncFieldsForSelection(EngineProvider? prev, EngineProvider? next) {
    if (next != null && !next.requiresApiKey) {
      _ctrls[1].text = next.baseUrl;
      _ctrls[2].text = next.defaultModel;
      _ctrls[3].clear();
      return;
    }
    if (next == null && prev != null && !prev.requiresApiKey) {
      _ctrls[1].clear();
      _ctrls[2].clear();
      _ctrls[3].clear();
    }
  }

  void _resetError() {
    _fieldError = _errorMessage = null;
    _verificationFailed = false;
  }

  void _handleEscape() {
    if (_fieldError != null || _errorMessage != null || _verificationFailed) {
      setState(_resetError);
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
  }

  void _selectOption(String id) {
    if (_saving) return;
    _userSelected = true;
    if (_selectedId == id) return;
    final starters = _starterProviders();
    final prev = _resolveSelected(starters);
    setState(() {
      _selectedId = id;
      _syncFieldsForSelection(prev, _resolveSelected(starters));
      _resetError();
    });
  }

  void _onFieldChanged(int index) {
    if (index > 0 && _selectedId == _kCustomId) _userSelected = true;
    setState(() {
      if (_fieldError?.$1 == index) _fieldError = null;
      _errorMessage = null;
      _verificationFailed = false;
    });
  }

  bool _failField(String message, int focusIndex) {
    setState(() {
      _fieldError = (focusIndex, message);
      _errorMessage = null;
      _verificationFailed = false;
    });
    focusProviderField(_focus, focusIndex);
    return true;
  }

  Future<void> _submit({bool verify = true}) async {
    if (_saving) return;
    final l10n = BistreLocalizations.of(context);
    final selected = _resolveSelected(_starterProviders());
    return switch (_resolveMode(selected)) {
      _SetupFormMode.keyedStarter => _submitKeyedStarter(
        l10n,
        selected!,
        verify: verify,
      ),
      _SetupFormMode.keylessStarter => _submitKeylessStarter(
        l10n,
        selected!,
        verify: verify,
      ),
      _SetupFormMode.customServer => _submitCustomServer(l10n, verify: verify),
    };
  }

  Future<void> _submitKeyedStarter(
    BistreLocalizationController l10n,
    EngineProvider selected, {
    required bool verify,
  }) async {
    final key = _ctrls[0].text.trim();
    if (key.isEmpty && _failField(l10n.t(L10nKey.providerSetupErrorKey), 0)) {
      return;
    }
    await _runSave(
      l10n,
      verify: verify,
      action: () => verify
          ? widget.controller.providerCatalogController
                .verifyAndSaveProviderApiKey(selected.id, key)
          : widget.controller.saveProviderApiKey(selected.id, key),
    );
  }

  Future<void> _submitKeylessStarter(
    BistreLocalizationController l10n,
    EngineProvider selected, {
    required bool verify,
  }) async {
    final url = _ctrls[1].text.trim();
    if (validateProviderSetupFields(l10n: l10n, baseUrl: url) case (
      final idx,
      final msg,
    )) {
      _failField(msg, idx);
      return;
    }
    final model = _ctrls[2].text.trim();
    final key = _ctrls[3].text.trim();
    await _runSave(
      l10n,
      verify: verify,
      localName: selected.name,
      localHost: displayServerHost(url),
      action: () async {
        final catalog = widget.controller.providerCatalogController;
        if (verify) {
          return catalog.verifyAndSaveProviderConfig(
            provider: selected,
            baseUrl: url,
            defaultModel: model,
            apiKey: key,
          );
        }
        if (key.isNotEmpty &&
            !(await catalog.saveProviderApiKey(selected.id, key))) {
          return false;
        }
        return catalog.saveProviderConfig(
          providerId: selected.id,
          baseUrl: url,
          defaultModel: model,
          isEnabled: true,
          activate: true,
        );
      },
    );
  }

  Future<void> _submitCustomServer(
    BistreLocalizationController l10n, {
    required bool verify,
  }) async {
    final url = _ctrls[1].text.trim();
    if (validateProviderSetupFields(l10n: l10n, baseUrl: url) case (
      final idx,
      final msg,
    )) {
      _failField(msg, idx);
      return;
    }
    final host = Uri.tryParse(url)?.host.trim() ?? '';
    final name = host.isNotEmpty
        ? host
        : l10n.t(L10nKey.providerSetupLocalOption);
    await _runSave(
      l10n,
      verify: verify,
      localName: name,
      localHost: displayServerHost(url),
      action: () async {
        final catalog = widget.controller.providerCatalogController;
        final create = verify
            ? catalog.verifyAndCreateCustomProvider
            : catalog.createProvider;
        return (await create(
              name: name,
              baseUrl: url,
              defaultModel: _ctrls[2].text.trim(),
              dialect: 'custom_openai',
              iconSlug: 'server',
              apiKey: _ctrls[3].text.trim(),
            )) !=
            null;
      },
    );
  }

  Future<void> _runSave(
    BistreLocalizationController l10n, {
    required bool verify,
    required Future<bool> Function() action,
    String? localName,
    String? localHost,
  }) async {
    setState(() {
      _saving = true;
      _fieldError = _errorMessage = null;
    });
    final ok = await action();
    if (!mounted) return;
    setState(() {
      _saving = false;
      _verificationFailed = !ok && verify;
      if (!ok) {
        _errorMessage = resolveProviderVerifyError(
          l10n,
          widget.controller.lastDiagnosticKey,
          verify: verify,
          providerName: localName,
          serverHost: localHost,
        );
      }
    });
  }

  Widget _field(
    int i,
    String keyName,
    L10nKey labelKey,
    String ph, {
    bool? revealed,
    String? toggleKey,
    VoidCallback? onToggle,
  }) => buildQuickSetupField(
    context,
    controller: _ctrls[i],
    focusNode: _focus[i],
    keyName: keyName,
    labelKey: labelKey,
    placeholder: ph,
    errorText: _fieldError?.$1 == i ? _fieldError!.$2 : null,
    onChanged: (_) => _onFieldChanged(i),
    onSubmitted: () => unawaited(_submit()),
    revealed: revealed,
    toggleKey: toggleKey,
    onToggle: onToggle,
  );

  List<Widget> _buildFields(
    BistreLocalizationController l10n,
    _SetupFormMode mode,
    EngineProvider? selected,
  ) {
    final tr = l10n.t;
    return switch (mode) {
      _SetupFormMode.keyedStarter => [
        _field(
          0,
          'quick_setup_api_key_input',
          L10nKey.providerFieldApiKey,
          tr(L10nKey.providerSetupKeyPlaceholder, {'provider': selected!.name}),
          revealed: _showKey,
          toggleKey: 'quick_setup_toggle_key',
          onToggle: () => setState(() => _showKey = !_showKey),
        ),
      ],
      _SetupFormMode.keylessStarter => _buildEndpointFields(
        tr,
        urlPlaceholder: selected!.baseUrl.isNotEmpty
            ? selected.baseUrl
            : tr(L10nKey.providerSetupServerUrlPlaceholder),
        modelPlaceholder: selected.defaultModel.isNotEmpty
            ? selected.defaultModel
            : tr(L10nKey.providerFieldModelPlaceholder),
      ),
      _SetupFormMode.customServer => _buildEndpointFields(
        tr,
        urlPlaceholder: tr(L10nKey.providerSetupServerUrlPlaceholder),
        modelPlaceholder: tr(L10nKey.providerFieldModelPlaceholder),
      ),
    };
  }

  List<Widget> _buildEndpointFields(
    String Function(L10nKey, [Map<String, Object?>]) tr, {
    required String urlPlaceholder,
    required String modelPlaceholder,
  }) => [
    _field(
      1,
      'quick_setup_server_url_input',
      L10nKey.providerFieldBaseUrl,
      urlPlaceholder,
    ),
    _field(
      2,
      'quick_setup_model_input',
      L10nKey.providerFieldModel,
      modelPlaceholder,
    ),
    _field(
      3,
      'quick_setup_custom_api_key_input',
      L10nKey.providerSetupOptionalApiKey,
      tr(L10nKey.providerFieldApiKeyPlaceholder),
      revealed: _showCustomKey,
      toggleKey: 'quick_setup_toggle_custom_key',
      onToggle: () => setState(() => _showCustomKey = !_showCustomKey),
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final starters = _starterProviders();
    final selected = _resolveSelected(starters);
    final mode = _resolveMode(selected);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    final border = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): _handleEscape,
      },
      child: FocusTraversalGroup(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact =
                constraints.maxWidth < 600 || textScaleOf(context) >= 1.5;
            final hPad = compact ? 16.0 : 24.0;
            final card = RepaintBoundary(
              child: FolioFadeSlide(
                beginOffset: const Offset(0, 0.03),
                fade: true,
                reduceMotionOverride: reduce,
                child: bistrePanel(
                  theme.bgElevated,
                  key: const Key('quick_setup_card_surface'),
                  radius: BistreRadius.sheet,
                  border: border,
                  child: ClipRRect(
                    borderRadius: BistreRadius.sheet,
                    child: bistreColumn([
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.bgSurface,
                          border: Border(bottom: BorderSide(color: border)),
                        ),
                        child: bistreColumn([
                          BistreSpacing.steb(hPad, 20, hPad, 16).pad(
                            buildQuickSetupBrandHeader(
                              context,
                              theme,
                              l10n,
                              compact: compact,
                            ),
                          ),
                          if (_saving)
                            FolioProgressBar(
                              key: const Key('onboarding_verify_activity_rule'),
                              progress: null,
                              color: theme.reducedEffects
                                  ? theme.borderControl
                                  : theme.accentBrass,
                              height: 2,
                              borderless: true,
                              reduceMotionOverride: reduce,
                            ),
                        ]),
                      ),
                      BistreSpacing.steb(hPad, 18, hPad, 20).pad(
                        bistreColumn([
                          buildQuickSetupProviderSelector(
                            theme,
                            l10n,
                            starters: starters,
                            selected: selected,
                            customId: _kCustomId,
                            reduceMotionOverride: reduce,
                            onSelected: _selectOption,
                          ),
                          const SizedBox(height: BistreSpacing.s16),
                          RepaintBoundary(
                            child: FolioFadeSlide(
                              key: ValueKey<_SetupFormMode>(mode),
                              beginOffset: const Offset(0, 0.025),
                              duration: BistreMotion.arriving,
                              fade: true,
                              reduceMotionOverride: reduce,
                              child: bistreColumn(
                                _buildFields(l10n, mode, selected),
                                spacing: BistreSpacing.s12,
                              ),
                            ),
                          ),
                          FolioBannerMotion(
                            visible: _errorMessage != null,
                            beginOffset: const Offset(0, 0.06),
                            reduceMotionOverride: reduce,
                            child: _errorMessage == null
                                ? null
                                : Padding(
                                    padding: BistreSpacing.only(t: 10),
                                    child: buildQuickSetupErrorBanner(
                                      theme,
                                      _errorMessage,
                                    ),
                                  ),
                          ),
                          const SizedBox(height: 20),
                          buildQuickSetupFooter(
                            theme,
                            l10n,
                            compact: compact,
                            saving: _saving,
                            verificationFailed: _verificationFailed,
                            onSubmit: () => unawaited(_submit()),
                            onSaveAnyway: () =>
                                unawaited(_submit(verify: false)),
                            onOpenProviders: widget.onOpenProviders,
                          ),
                        ]),
                      ),
                    ]),
                  ),
                ),
              ),
            );
            return constraints.maxWidth > 540
                ? Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 540),
                      child: card,
                    ),
                  )
                : card;
          },
        ),
      ),
    );
  }
}
