import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/thinking_control.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_rows.dart';
import 'provider_verify_helper.dart';

export 'provider_model_config_subpage.dart' show ProviderModelConfigSubpage;

/// Providers > Advanced sub-page:
/// API format, endpoint path override, auth header mode, dialect-specific server
/// storage and chaining toggles, default thinking effort, and JSON overrides.
class ProviderAdvancedSubpage extends StatefulWidget {
  const ProviderAdvancedSubpage({
    super.key,
    required this.controller,
    required this.provider,
    required this.initialConfig,
    required this.headersCtrl,
    required this.headersFocus,
    required this.bodyCtrl,
    required this.bodyFocus,
    required this.onBack,
    required this.onSaved,
    this.savedHeadersJson = '',
    this.savedBodyJson = '',
    this.onOverridesSaved,
    this.configLoaded = true,
  });

  final FolioController controller;
  final EngineProvider provider;
  final ProviderAdvancedConfig initialConfig;
  final TextEditingController headersCtrl, bodyCtrl;
  final FocusNode headersFocus, bodyFocus;
  final VoidCallback onBack;
  final ValueChanged<ProviderAdvancedConfig> onSaved;
  final String savedHeadersJson, savedBodyJson;
  final void Function(String headersJson, String bodyJson)? onOverridesSaved;
  final bool configLoaded;

  @override
  State<ProviderAdvancedSubpage> createState() =>
      _ProviderAdvancedSubpageState();
}

class _ProviderAdvancedSubpageState extends State<ProviderAdvancedSubpage> {
  late ProviderAdvancedConfig _cfg;
  final TextEditingController _endpointCtrl = TextEditingController();
  final FocusNode _endpointFocus = FocusNode();
  late String _savedHeaders = widget.savedHeadersJson;
  late String _savedBody = widget.savedBodyJson;
  bool _deactivating = false;

  bool get _isOverridesDirty =>
      widget.headersCtrl.text != _savedHeaders ||
      widget.bodyCtrl.text != _savedBody;

  @override
  void initState() {
    super.initState();
    _cfg = widget.initialConfig;
    _endpointCtrl.text = _cfg.endpointPathOverride;
    _endpointFocus.addListener(_onEndpointFocusChanged);
    widget.headersCtrl.addListener(_onOverridesChanged);
    widget.bodyCtrl.addListener(_onOverridesChanged);
  }

  @override
  void didUpdateWidget(covariant ProviderAdvancedSubpage oldWidget) {
    super.didUpdateWidget(oldWidget);
    rebindListenable(
      oldWidget.headersCtrl,
      widget.headersCtrl,
      _onOverridesChanged,
    );
    rebindListenable(oldWidget.bodyCtrl, widget.bodyCtrl, _onOverridesChanged);
    final switched = oldWidget.provider.id != widget.provider.id;
    final justLoaded = !oldWidget.configLoaded && widget.configLoaded;
    if (switched || justLoaded) {
      _cfg = widget.initialConfig;
      if (!isImeComposing(_endpointCtrl.value)) {
        _endpointCtrl.text = _cfg.endpointPathOverride;
      }
    }
    if (switched ||
        oldWidget.savedHeadersJson != widget.savedHeadersJson ||
        oldWidget.savedBodyJson != widget.savedBodyJson) {
      _savedHeaders = widget.savedHeadersJson;
      _savedBody = widget.savedBodyJson;
    }
  }

  @override
  void activate() {
    super.activate();
    _deactivating = false;
  }

  @override
  void deactivate() {
    _deactivating = true;
    _commitEndpointOverride(fromDeactivate: true);
    super.deactivate();
  }

  @override
  void dispose() {
    _endpointFocus.removeListener(_onEndpointFocusChanged);
    widget.headersCtrl.removeListener(_onOverridesChanged);
    widget.bodyCtrl.removeListener(_onOverridesChanged);
    disposeNotifiers([_endpointCtrl, _endpointFocus]);
    super.dispose();
  }

  void _onEndpointFocusChanged() {
    if (mounted && !_deactivating && !_endpointFocus.hasFocus) {
      _commitEndpointOverride();
    }
  }

  void _commitEndpointOverride({bool fromDeactivate = false}) {
    if (!widget.configLoaded || isImeComposing(_endpointCtrl.value)) return;
    final nextPath = _endpointCtrl.text.trim();
    if (nextPath == _cfg.endpointPathOverride) return;
    final next = _cfg.copyWith(endpointPathOverride: nextPath);
    if (fromDeactivate) {
      _cfg = next;
      unawaited(
        widget.controller.providerCatalogController.saveProviderAdvanced(
          widget.provider.id,
          next,
        ),
      );
      return;
    }
    _patch(next);
  }

  void _onOverridesChanged() {
    if (mounted) setState(() {});
  }

  void _discardOverrides() {
    widget.headersCtrl.text = _savedHeaders;
    widget.bodyCtrl.text = _savedBody;
    setState(() {});
  }

  bool _validateAndFocusOverrides(BistreLocalizationController l10n) {
    if (validateProviderHeadersJson(widget.headersCtrl.text, l10n) != null) {
      widget.headersFocus.requestFocus();
      setState(() {});
      return false;
    }
    if (validateProviderBodyJson(widget.bodyCtrl.text, l10n) != null) {
      widget.bodyFocus.requestFocus();
      setState(() {});
      return false;
    }
    return true;
  }

  Future<bool> _saveOverrides(BistreLocalizationController l10n) async {
    if (!widget.configLoaded || !_validateAndFocusOverrides(l10n)) {
      return false;
    }
    final headers = widget.headersCtrl.text;
    final body = widget.bodyCtrl.text;
    final ok = await widget.controller.providerCatalogController
        .saveProviderOverrides(
          providerId: widget.provider.id,
          headersJson: headers,
          bodyJson: body,
        );
    if (ok) {
      _savedHeaders = headers;
      _savedBody = body;
      widget.onOverridesSaved?.call(headers, body);
      if (mounted) setState(() {});
    }
    return ok;
  }

  void _handleBack(BistreLocalizationController l10n) {
    _commitEndpointOverride();
    if (widget.configLoaded && _isOverridesDirty) {
      if (!_validateAndFocusOverrides(l10n)) return;
      unawaited(_saveOverrides(l10n));
    }
    widget.onBack();
  }

  void _patch(ProviderAdvancedConfig next) => unawaited(_persist(next));

  Future<void> _persist(ProviderAdvancedConfig next) async {
    if (!widget.configLoaded) return;
    final providerId = widget.provider.id;
    setState(() => _cfg = next);
    await widget.controller.providerCatalogController.saveProviderAdvanced(
      providerId,
      next,
    );
    if (mounted && widget.provider.id == providerId) widget.onSaved(next);
  }

  String _previewChatUrl(FolioController ctrl, EngineProvider p, String wire) {
    final effectiveDialect = switch (wire) {
      'anthropic_messages' => 'anthropic',
      'gemini_interactions' => 'google_gemini',
      'openai_responses' => 'openai',
      _ => p.dialect,
    };
    final override = _cfg.endpointPathOverride.trim();
    if (override.isNotEmpty) {
      final base = p.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
      final path = override.startsWith('/') ? override : '/$override';
      return '$base$path';
    }
    return ctrl.resolveProviderEndpoint(effectiveDialect, p.baseUrl).chatUrl;
  }

  Widget _advToggle(
    String label,
    bool value,
    ProviderAdvancedConfig Function(bool v) patch, {
    String? description,
    bool? enabled,
  }) => settingsToggleRow(
    label: label,
    description: description,
    value: value,
    enabled: enabled ?? widget.configLoaded,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    onChanged: (v) => _patch(patch(v)),
  );

  Widget _buildProtocolSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String wire,
  ) {
    final ctrl = widget.controller, p = widget.provider;
    final isAnthropic = wire == 'anthropic_messages';
    final isGemini = wire == 'gemini_interactions';
    final chatUrl = _previewChatUrl(ctrl, p, wire);
    final reqLabel = l10n.t(L10nKey.settingsProviderRequestsGoTo);
    return BistreSettingsSection(
      title: l10n.t(L10nKey.settingsProviderProtocolHeading),
      children: [
        if (p.dialect == 'custom_openai')
          settingsDropdownRow(
            dropdownKey: const ValueKey('provider_custom_format_dropdown'),
            label: l10n.t(L10nKey.settingsProviderApiFormat),
            selected: _cfg.customDialect,
            searchable: true,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onSelected: (v) => _patch(_cfg.copyWith(customDialect: v)),
            options: settingsDropdownOptions(l10n, const [
              ('openai_chat', L10nKey.settingsProviderFormatChat),
              ('openai_responses', L10nKey.settingsProviderFormatResponses),
              ('anthropic_messages', L10nKey.settingsProviderFormatAnthropic),
              ('gemini_interactions', L10nKey.settingsProviderFormatGemini),
            ]),
          ),
        BistreSettingRow(
          label: reqLabel,
          trailing: SettingsLtrMetricText(
            chatUrl,
            key: const ValueKey('provider_endpoint_url_pill'),
            role: InkTextRole.codeBlock,
            color: theme.inkPrimary,
          ),
        ),
        SettingsInputRow(
          label: l10n.t(L10nKey.settingsProviderEndpointOverride),
          controller: _endpointCtrl,
          focusNode: _endpointFocus,
          placeholder: l10n.t(L10nKey.placeholderEndpointPath),
          textDirection: TextDirection.ltr,
          technical: true,
          onSubmitted: _commitEndpointOverride,
        ),
        settingsDropdownRow(
          dropdownKey: const ValueKey('provider_auth_mode_dropdown'),
          label: l10n.t(L10nKey.settingsProviderAuthMode),
          selected: _cfg.authHeaderMode,
          searchable: true,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onSelected: (v) => _patch(_cfg.copyWith(authHeaderMode: v)),
          options: settingsDropdownOptions(l10n, const [
            ('native', L10nKey.settingsProviderAuthNative),
            ('bearer_only', L10nKey.settingsProviderAuthBearer),
            ('query_param', L10nKey.settingsProviderAuthQuery),
          ]),
        ),
        _advToggle(
          l10n.t(L10nKey.settingsProviderAutoFetch),
          _cfg.autoFetchModels,
          (v) => _cfg.copyWith(autoFetchModels: v),
        ),
        ..._buildWireCapabilityRows(l10n, wire, isAnthropic, isGemini),
      ],
    );
  }

  List<Widget> _buildWireCapabilityRows(
    BistreLocalizationController l10n,
    String wire,
    bool isAnthropic,
    bool isGemini,
  ) {
    final ctrl = widget.controller, p = widget.provider;
    final stateless = ctrl.settings.providerStatelessDefault;
    return [
      if (isAnthropic) ...[
        _advToggle(
          l10n.t(L10nKey.settingsProviderCacheHour),
          _cfg.anthropicCache1h,
          (v) => _cfg.copyWith(anthropicCache1h: v),
          description: l10n.t(L10nKey.settingsProviderCacheHourHint),
        ),
        _advToggle(
          l10n.t(L10nKey.settingsProviderServerCompaction),
          _cfg.enableServerCompaction,
          (v) => _cfg.copyWith(enableServerCompaction: v),
          description: l10n.t(L10nKey.settingsProviderServerCompactionHint),
        ),
      ],
      if (isAnthropic || isGemini)
        _advToggle(
          l10n.t(L10nKey.settingsProviderOwnTools, {'name': p.name}),
          _cfg.providerTools,
          (v) => _cfg.copyWith(providerTools: v),
          description: l10n.t(
            ctrl.settings.isWalletUnlimited
                ? L10nKey.settingsProviderOwnToolsHint
                : L10nKey.settingsProviderOwnToolsCapped,
            {'name': p.name},
          ),
        ),
      if (isAnthropic || isGemini || wire == 'openai_responses') ...[
        settingsDropdownRow(
          dropdownKey: const ValueKey('provider_service_tier_dropdown'),
          label: l10n.t(L10nKey.settingsProviderServiceTier),
          description: l10n.t(L10nKey.settingsProviderServiceTierHint),
          selected: _cfg.serviceTier,
          searchable: true,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onSelected: (v) => _patch(_cfg.copyWith(serviceTier: v)),
          options: settingsDropdownOptions(l10n, [
            ('auto', L10nKey.settingsProviderTierAuto),
            ('standard', L10nKey.settingsProviderTierStandard),
            ('flex', L10nKey.settingsProviderTierFlex),
            ('priority', L10nKey.settingsProviderTierPriority),
            if (isAnthropic) ('fast', L10nKey.settingsProviderTierFast),
          ]),
        ),
        if (wire == 'openai_responses' || isGemini)
          _advToggle(
            l10n.t(L10nKey.settingsProviderBackgroundLongDecode),
            !stateless && _cfg.backgroundLongDecode,
            (v) => _cfg.copyWith(backgroundLongDecode: v),
            enabled: widget.configLoaded && !stateless,
            description: l10n.t(
              stateless
                  ? L10nKey.settingsProviderBackgroundPrivateLocked
                  : L10nKey.settingsProviderBackgroundLongDecodeHint,
            ),
          ),
        _advToggle(
          l10n.t(L10nKey.settingsProviderPaidTools, {'name': p.name}),
          _cfg.paidProviderTools,
          (v) => _cfg.copyWith(paidProviderTools: v),
          description: l10n.t(L10nKey.settingsProviderPaidToolsHint, {
            'name': p.name,
          }),
        ),
      ],
    ];
  }

  Widget _buildServerStateSection(
    BistreLocalizationController l10n, {
    required bool isGemini,
  }) {
    final ctrl = widget.controller, p = widget.provider;
    final stateless = ctrl.settings.providerStatelessDefault;
    return BistreSettingsSection(
      children: [
        settingsToggleRow(
          key: const ValueKey('provider_store_server_row'),
          label: l10n.t(L10nKey.settingsProviderStoreServer),
          description: l10n.t(
            stateless
                ? L10nKey.settingsProviderStoreServerPrivate
                : L10nKey.settingsProviderStoreServerHint,
          ),
          value: !stateless && p.useServerStateCache,
          enabled: !stateless,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onChanged: (v) => unawaited(
            ctrl.providerCatalogController.saveProviderConfig(
              providerId: p.id,
              useServerStateCache: v,
            ),
          ),
        ),
        if (!stateless && p.useServerStateCache)
          _advToggle(
            l10n.t(L10nKey.settingsProviderStatefulChain),
            _cfg.useStatefulChaining,
            (v) => _cfg.copyWith(useStatefulChaining: v),
          ),
        if (isGemini)
          _advToggle(
            l10n.t(L10nKey.settingsProviderLegacyFallback),
            _cfg.useLegacyFallback,
            (v) => _cfg.copyWith(useLegacyFallback: v),
          ),
      ],
    );
  }

  Widget _buildReasoningSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final ctrl = widget.controller;
    final headersError = validateProviderHeadersJson(
      widget.headersCtrl.text,
      l10n,
    );
    final bodyError = validateProviderBodyJson(widget.bodyCtrl.text, l10n);
    return BistreSettingsSection(
      title: l10n.t(L10nKey.chatReasoningEffort),
      children: [
        BistreSpacing.xy(BistreSpacing.s4, 14).pad(
          bistreColumn([
            if (isExplicitThinkingValue(_cfg.defaultThinkingEffort))
              InkText.caption(
                thinkingDisplayLabel(l10n, _cfg.defaultThinkingEffort),
                color: theme.accentBrass,
              ).align(AlignmentDirectional.centerEnd),
            ThinkingEffortPicker(
              value: _cfg.defaultThinkingEffort,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              disabledLevels: ctrl.disabledThinkingLevels,
              onChanged: (effort) =>
                  _patch(_cfg.copyWith(defaultThinkingEffort: effort)),
            ),
          ], spacing: 6),
        ),
        SettingsInputRow(
          label: l10n.t(L10nKey.providerHeadersLabel),
          controller: widget.headersCtrl,
          focusNode: widget.headersFocus,
          placeholder: l10n.t(L10nKey.providerHeadersPlaceholder),
          errorText: headersError,
          maxLines: 3,
          technical: true,
        ),
        SettingsInputRow(
          label: l10n.t(L10nKey.providerExtraBodyLabel),
          controller: widget.bodyCtrl,
          focusNode: widget.bodyFocus,
          placeholder: l10n.t(L10nKey.providerExtraBodyPlaceholder),
          errorText: bodyError,
          maxLines: 3,
          technical: true,
          bottomExtra: widget.configLoaded && _isOverridesDirty
              ? SettingsDirtyBar(
                  onSave: () => unawaited(_saveOverrides(l10n)),
                  onDiscard: _discardOverrides,
                )
              : null,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final wire = _cfg.wireFor(widget.provider.dialect);
    final isGemini = wire == 'gemini_interactions';
    final keepsState = isGemini || wire == 'openai_responses';
    return bistreColumn([
      SettingsSubpageHeader(
        onBack: () => _handleBack(l10n),
        title: l10n.t(L10nKey.settingsProviderAdvancedPageTitle, {
          'name': widget.provider.name,
        }),
      ),
      if (!widget.configLoaded) ...[
        const SizedBox(height: BistreSpacing.s12),
        BistreStatusNote(
          label: l10n.t(L10nKey.settingsProviderLoadingAdvanced),
        ),
      ],
      const SizedBox(height: BistreSpacing.s8),
      IgnorePointer(
        ignoring: !widget.configLoaded,
        child: ExcludeFocus(
          excluding: !widget.configLoaded,
          child: bistreColumn(
            [
              _buildProtocolSection(theme, l10n, wire),
              if (keepsState)
                _buildServerStateSection(l10n, isGemini: isGemini),
              _buildReasoningSection(theme, l10n),
            ],
            spacing: BistreSpacing.s16,
            max: true,
          ),
        ),
      ),
    ]);
  }
}
