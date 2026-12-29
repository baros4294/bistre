import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/thinking_control.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_rows.dart';
import 'provider_model_config_row.dart' show ProviderFieldRow;
import 'provider_verify_helper.dart';

/// Providers → Advanced sub-page:
/// - API format / custom dialect, endpoint path override, auth header mode
/// - Auto-fetch models toggle
/// - Dialect-specific server storage, chaining, and legacy fallback toggles
///   (shown cleanly for OpenAI & Gemini; omitted for Anthropic)
/// - Default thinking effort smooth VSYNC slider + Adaptive / Automatic
/// - Custom headers & extra JSON body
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
    this.configLoaded = true,
  });

  final FolioController controller;
  final EngineProvider provider;
  final ProviderAdvancedConfig initialConfig;
  final TextEditingController headersCtrl, bodyCtrl;
  final FocusNode headersFocus, bodyFocus;
  final VoidCallback onBack;
  final ValueChanged<ProviderAdvancedConfig> onSaved;
  final bool configLoaded;

  @override
  State<ProviderAdvancedSubpage> createState() =>
      _ProviderAdvancedSubpageState();
}

class _ProviderAdvancedSubpageState extends State<ProviderAdvancedSubpage> {
  late ProviderAdvancedConfig _cfg;
  final TextEditingController _endpointCtrl = TextEditingController();
  final FocusNode _endpointFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _cfg = widget.initialConfig;
    _endpointCtrl.text = _cfg.endpointPathOverride;
    widget.headersCtrl.addListener(_onOverridesChanged);
    widget.bodyCtrl.addListener(_onOverridesChanged);
  }

  @override
  void didUpdateWidget(covariant ProviderAdvancedSubpage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.headersCtrl != widget.headersCtrl) {
      oldWidget.headersCtrl.removeListener(_onOverridesChanged);
      widget.headersCtrl.addListener(_onOverridesChanged);
    }
    if (oldWidget.bodyCtrl != widget.bodyCtrl) {
      oldWidget.bodyCtrl.removeListener(_onOverridesChanged);
      widget.bodyCtrl.addListener(_onOverridesChanged);
    }
    final providerSwitched = oldWidget.provider.id != widget.provider.id;
    final justLoaded = !oldWidget.configLoaded && widget.configLoaded;
    if (providerSwitched || justLoaded) {
      _cfg = widget.initialConfig;
      if (!isImeComposing(_endpointCtrl.value)) {
        _endpointCtrl.text = _cfg.endpointPathOverride;
      }
    }
  }

  @override
  void dispose() {
    widget.headersCtrl.removeListener(_onOverridesChanged);
    widget.bodyCtrl.removeListener(_onOverridesChanged);
    disposeNotifiers([_endpointCtrl, _endpointFocus]);
    super.dispose();
  }

  void _onOverridesChanged() {
    if (mounted) setState(() {});
  }

  void _saveOverrides(BistreLocalizationController l10n) {
    if (!widget.configLoaded) return;
    if (validateProviderHeadersJson(widget.headersCtrl.text, l10n) != null) {
      widget.headersFocus.requestFocus();
      setState(() {});
      return;
    }
    if (validateProviderBodyJson(widget.bodyCtrl.text, l10n) != null) {
      widget.bodyFocus.requestFocus();
      setState(() {});
      return;
    }
    unawaited(
      widget.controller.providerCatalogController.saveProviderOverrides(
        providerId: widget.provider.id,
        headersJson: widget.headersCtrl.text,
        bodyJson: widget.bodyCtrl.text,
      ),
    );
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    final p = widget.provider, loaded = widget.configLoaded;
    // Rows follow the API format requests use, so a Custom provider speaking Chat
    // Completions never shows a server-side feature that format lacks.
    final wire = _cfg.wireFor(p.dialect);
    final isAnthropic = wire == 'anthropic_messages';
    final isGemini = wire == 'gemini_interactions';
    final keepsState = isGemini || wire == 'openai_responses';
    final pageTitle = l10n.t(L10nKey.settingsProviderAdvancedPageTitle, {
      'name': p.name,
    });

    Widget advToggle(
      String label,
      bool value,
      ProviderAdvancedConfig Function(bool v) patch, {
      String? description,
      bool? enabled,
    }) => settingsToggleRow(
      label: label,
      description: description,
      value: value,
      enabled: enabled ?? loaded,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onChanged: (v) => _patch(patch(v)),
    );

    final headersError = validateProviderHeadersJson(
      widget.headersCtrl.text,
      l10n,
    );
    final bodyError = validateProviderBodyJson(widget.bodyCtrl.text, l10n);
    final canSaveOverrides =
        loaded && headersError == null && bodyError == null;

    final sections = <Widget>[
      BistreSettingsSection(
        title: l10n.t(L10nKey.settingsProviderProtocolHeading),
        children: [
          if (p.dialect == 'custom_openai')
            settingsDropdownRow(
              dropdownKey: const ValueKey('provider_custom_format_dropdown'),
              label: l10n.t(L10nKey.settingsProviderApiFormat),
              selected: _cfg.customDialect,
              searchable: true,
              onSelected: (v) => _patch(_cfg.copyWith(customDialect: v)),
              options: settingsDropdownOptions(l10n, const [
                ('openai_chat', L10nKey.settingsProviderFormatChat),
                ('openai_responses', L10nKey.settingsProviderFormatResponses),
                ('anthropic_messages', L10nKey.settingsProviderFormatAnthropic),
                ('gemini_interactions', L10nKey.settingsProviderFormatGemini),
              ]),
            ),
          () {
            final chatUrl = _previewChatUrl(ctrl, p, wire);
            final reqLabel = l10n
                .t(L10nKey.settingsProviderRequestsGoTo, {'url': '\u0000'})
                .split('\u0000')
                .first
                .trim();
            return BistreSettingRow(
              label: reqLabel,
              trailing: SettingsLtrMetricText(
                chatUrl,
                key: const ValueKey('provider_endpoint_url_pill'),
                role: InkTextRole.codeBlock,
                color: theme.inkPrimary,
              ),
            );
          }(),
          BistreSettingRow(
            label: l10n.t(L10nKey.settingsProviderEndpointOverride),
            bottom: SettingsInputActionBar(
              controller: _endpointCtrl,
              focusNode: _endpointFocus,
              placeholder: l10n.t(L10nKey.placeholderEndpointPath),
              semanticsLabel: l10n.t(L10nKey.settingsProviderEndpointOverride),
              actionLabel: l10n.t(L10nKey.threadSave),
              actionEnabled: loaded,
              technical: true,
              onSubmit: () => _patch(
                _cfg.copyWith(endpointPathOverride: _endpointCtrl.text.trim()),
              ),
            ),
          ),
          settingsDropdownRow(
            dropdownKey: const ValueKey('provider_auth_mode_dropdown'),
            label: l10n.t(L10nKey.settingsProviderAuthMode),
            selected: _cfg.authHeaderMode,
            searchable: true,
            onSelected: (v) => _patch(_cfg.copyWith(authHeaderMode: v)),
            options: settingsDropdownOptions(l10n, const [
              ('native', L10nKey.settingsProviderAuthNative),
              ('bearer_only', L10nKey.settingsProviderAuthBearer),
              ('query_param', L10nKey.settingsProviderAuthQuery),
            ]),
          ),
          advToggle(
            l10n.t(L10nKey.settingsProviderAutoFetch),
            _cfg.autoFetchModels,
            (v) => _cfg.copyWith(autoFetchModels: v),
          ),
          if (isAnthropic) ...[
            advToggle(
              l10n.t(L10nKey.settingsProviderCacheHour),
              _cfg.anthropicCache1h,
              (v) => _cfg.copyWith(anthropicCache1h: v),
              description: l10n.t(L10nKey.settingsProviderCacheHourHint),
            ),
            advToggle(
              l10n.t(L10nKey.settingsProviderServerCompaction),
              _cfg.enableServerCompaction,
              (v) => _cfg.copyWith(enableServerCompaction: v),
              description: l10n.t(L10nKey.settingsProviderServerCompactionHint),
            ),
          ],
          if (isAnthropic || isGemini)
            advToggle(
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
              onSelected: (v) => _patch(_cfg.copyWith(serviceTier: v)),
              options: settingsDropdownOptions(l10n, <(String, L10nKey)>[
                ('auto', L10nKey.settingsProviderTierAuto),
                ('standard', L10nKey.settingsProviderTierStandard),
                ('flex', L10nKey.settingsProviderTierFlex),
                ('priority', L10nKey.settingsProviderTierPriority),
                if (isAnthropic) ('fast', L10nKey.settingsProviderTierFast),
              ]),
            ),
            if (wire == 'openai_responses' || isGemini)
              advToggle(
                l10n.t(L10nKey.settingsProviderBackgroundLongDecode),
                !ctrl.settings.providerStatelessDefault &&
                    _cfg.backgroundLongDecode,
                (v) => _cfg.copyWith(backgroundLongDecode: v),
                enabled: loaded && !ctrl.settings.providerStatelessDefault,
                description: ctrl.settings.providerStatelessDefault
                    ? l10n.t(L10nKey.settingsProviderBackgroundPrivateLocked)
                    : l10n.t(L10nKey.settingsProviderBackgroundLongDecodeHint),
              ),
            advToggle(
              l10n.t(L10nKey.settingsProviderPaidTools, {'name': p.name}),
              _cfg.paidProviderTools,
              (v) => _cfg.copyWith(paidProviderTools: v),
              description: l10n.t(L10nKey.settingsProviderPaidToolsHint, {
                'name': p.name,
              }),
            ),
          ],
        ],
      ),
      if (keepsState)
        BistreSettingsSection(
          children: [
            // Safety > Private requests wins over this switch.
            settingsToggleRow(
              key: const ValueKey('provider_store_server_row'),
              label: l10n.t(L10nKey.settingsProviderStoreServer),
              description: ctrl.settings.providerStatelessDefault
                  ? l10n.t(L10nKey.settingsProviderStoreServerPrivate)
                  : l10n.t(L10nKey.settingsProviderStoreServerHint),
              value:
                  !ctrl.settings.providerStatelessDefault &&
                  p.useServerStateCache,
              enabled: !ctrl.settings.providerStatelessDefault,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              onChanged: (v) => unawaited(
                ctrl.providerCatalogController.saveProviderConfig(
                  providerId: p.id,
                  useServerStateCache: v,
                ),
              ),
            ),
            // Chaining needs the server to keep the earlier replies.
            if (!ctrl.settings.providerStatelessDefault &&
                p.useServerStateCache)
              advToggle(
                l10n.t(L10nKey.settingsProviderStatefulChain),
                _cfg.useStatefulChaining,
                (v) => _cfg.copyWith(useStatefulChaining: v),
              ),
            if (isGemini)
              advToggle(
                l10n.t(L10nKey.settingsProviderLegacyFallback),
                _cfg.useLegacyFallback,
                (v) => _cfg.copyWith(useLegacyFallback: v),
              ),
          ],
        ),
      BistreSettingsSection(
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
            bottomExtra: EngravedButton(
              key: const Key('provider_overrides_save'),
              label: l10n.t(L10nKey.threadSave),
              primary: true,
              compact: true,
              onPressed: canSaveOverrides ? () => _saveOverrides(l10n) : null,
            ).align(AlignmentDirectional.centerEnd),
          ),
        ],
      ),
    ];

    final protocolCol = bistreColumn([
      sections[0],
      if (keepsState) sections[1],
    ], spacing: BistreSpacing.s16);
    final reasoningSection = sections.last;

    return bistreColumn([
      SettingsSubpageHeader(onBack: widget.onBack, title: pageTitle),
      if (!loaded) ...[
        const SizedBox(height: BistreSpacing.s12),
        BistreStatusNote(
          label: l10n.t(L10nKey.settingsProviderLoadingAdvanced),
        ),
      ],
      const SizedBox(height: BistreSpacing.s8),
      IgnorePointer(
        ignoring: !loaded,
        child: ExcludeFocus(
          excluding: !loaded,
          child: bistreColumn(
            [protocolCol, reasoningSection],
            spacing: BistreSpacing.s16,
            max: true,
          ),
        ),
      ),
    ]);
  }
}

/// Providers → Per-Model Settings sub-page:
/// Conversation limit, Reply limit, and 6 USD/1M pricing overrides + Fill in from catalog.
class ProviderModelConfigSubpage extends StatefulWidget {
  const ProviderModelConfigSubpage({
    super.key,
    required this.controller,
    required this.provider,
    required this.modelId,
    required this.config,
    required this.onBack,
    required this.onSaveOverride,
    this.configLoaded = true,
  });

  final FolioController controller;
  final EngineProvider provider;
  final String modelId;
  final ModelConfigOverride config;
  final VoidCallback onBack;
  final ValueChanged<ModelConfigOverride> onSaveOverride;
  final bool configLoaded;

  @override
  State<ProviderModelConfigSubpage> createState() =>
      _ProviderModelConfigSubpageState();
}

class _ProviderModelConfigSubpageState
    extends State<ProviderModelConfigSubpage> {
  static const List<L10nKey> _priceLabels = [
    L10nKey.settingsModelPriceInput,
    L10nKey.settingsModelPriceOutput,
    L10nKey.settingsModelPriceReused,
    L10nKey.settingsModelPriceSaved,
    L10nKey.settingsModelPriceSavedLong,
    L10nKey.settingsModelPriceReasoning,
  ];

  static const int _fieldCount = 8;
  final SettingsTextFields _fields = SettingsTextFields(_fieldCount);
  List<TextEditingController> get _ctrls => _fields.ctrls;
  List<FocusNode> get _focus => _fields.focus;
  String _outputKind = '';
  EngineModelCatalogInfo? _catalogInfo;
  final List<L10nKey?> _errors = List<L10nKey?>.filled(_fieldCount, null);

  void _clearAllErrors() => _errors.fillRange(0, _errors.length, null);

  static const List<(String, L10nKey)> _outputKinds = <(String, L10nKey)>[
    ('', L10nKey.settingsModelOutputAuto),
    ('text', L10nKey.settingsModelOutputText),
    ('image', L10nKey.settingsModelOutputImage),
    ('video', L10nKey.settingsModelOutputVideo),
    ('audio', L10nKey.settingsModelOutputAudio),
    ('text_image', L10nKey.settingsModelOutputTextImage),
    ('text_audio', L10nKey.settingsModelOutputTextAudio),
    ('text_video', L10nKey.settingsModelOutputTextVideo),
    ('embeddings', L10nKey.settingsModelOutputEmbeddings),
  ];

  EngineModelCatalogInfo? _cachedCatalogInfo() {
    final models =
        widget.controller.catalog.modelsByProvider[widget.provider.id];
    if (models != null) {
      for (final m in models) {
        if (m.id == widget.modelId && m.catalog != null) return m.catalog;
      }
    }
    return widget.controller.catalog.catalogInfoFor(
      widget.provider.id,
      widget.modelId,
    );
  }

  bool _hasUserEdits = false;
  int _lookupEpoch = 0;

  void _syncFromConfig() {
    final c = widget.config;
    final values = <String>[
      '${c.contextLimit}',
      '${c.maxOutputTokens}',
      c.inputPerMillion,
      c.outputPerMillion,
      c.cacheReadPerMillion,
      c.cacheWritePerMillion,
      c.cacheWriteLongPerMillion,
      c.reasoningPerMillion,
    ];
    for (var i = 0; i < _fieldCount; i++) {
      _ctrls[i].text = values[i];
    }
    _outputKind = c.outputKind;
    _catalogInfo = _cachedCatalogInfo();
    _hasUserEdits = false;
    _clearAllErrors();
  }

  @override
  void initState() {
    super.initState();
    _syncFromConfig();
  }

  @override
  void didUpdateWidget(covariant ProviderModelConfigSubpage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final switched =
        oldWidget.provider.id != widget.provider.id ||
        oldWidget.modelId != widget.modelId;
    if (switched) {
      _lookupEpoch++;
      _fillingCatalog = false;
    }
    if (switched ||
        (!oldWidget.configLoaded && widget.configLoaded) ||
        (!_hasUserEdits && oldWidget.config != widget.config)) {
      _syncFromConfig();
    } else if (_catalogInfo == null) {
      final cached = _cachedCatalogInfo();
      if (cached != null) _catalogInfo = cached;
    }
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  bool _fillingCatalog = false;

  Future<void> _fillFromCatalog() async {
    if (_fillingCatalog) return;
    final epoch = ++_lookupEpoch;
    setState(() => _fillingCatalog = true);
    try {
      final result = await widget.controller.modelCatalogController
          .lookupModelCatalogInfo(widget.provider.id, widget.modelId);
      if (!mounted || _lookupEpoch != epoch) return;
      switch (result) {
        case CatalogLookupFailed():
          return;
        case CatalogLookupNotFound():
          widget.controller.showToast(L10nKey.toastCatalogNotFound);
          return;
        case CatalogLookupFound(:final info):
          _applyCatalogInfo(info);
          widget.controller.showToast(L10nKey.toastCatalogFilled);
      }
    } finally {
      if (mounted && _lookupEpoch == epoch) {
        setState(() => _fillingCatalog = false);
      }
    }
  }

  void _applyCatalogInfo(EngineModelCatalogInfo info) {
    final micros = <int?>[
      info.inputPerMtokMicros,
      info.outputPerMtokMicros,
      info.cachedInputPerMtokMicros,
      info.cacheWritePerMtokMicros,
      info.cacheWrite1hPerMtokMicros,
      info.reasoningPerMtokMicros,
    ];
    final detectedKind = info.detectedOutputKind;
    setState(() {
      if (info.contextWindow != null && info.contextWindow! > 0) {
        _ctrls[0].text = '${info.contextWindow}';
      }
      if (info.maxOutputTokens != null && info.maxOutputTokens! > 0) {
        _ctrls[1].text = '${info.maxOutputTokens}';
      }
      if (detectedKind.isNotEmpty) {
        _outputKind = detectedKind;
      }
      for (var i = 0; i < micros.length; i++) {
        final m = micros[i];
        if (m != null) {
          _ctrls[i + 2].text = formatMicrosUsd(
            m,
            exact: true,
            includeSymbol: false,
          );
        }
      }
      _catalogInfo = info;
      _clearAllErrors();
    });
  }

  void _save() {
    if (!widget.configLoaded) return;
    final ctxLimit = parsePositiveSettingsInt(_ctrls[0].text);
    final outLimit = parsePositiveSettingsInt(_ctrls[1].text);
    final errs = List<L10nKey?>.filled(_errors.length, null);
    if (ctxLimit == null) errs[0] = L10nKey.settingsModelInvalidLimit;
    if (outLimit == null) errs[1] = L10nKey.settingsModelInvalidLimit;
    for (var i = 2; i < _fieldCount; i++) {
      final raw = _ctrls[i].text.trim();
      if (raw.isNotEmpty && FolioController.parseUsdToMicros(raw) == null) {
        errs[i] = L10nKey.settingsModelInvalidPrice;
      }
    }
    final firstBad = errs.indexWhere((e) => e != null);
    if (firstBad != -1) {
      setState(() => _errors.setAll(0, errs));
      _focus[firstBad].requestFocus();
      return;
    }
    if (_errors.any((e) => e != null)) setState(_clearAllErrors);
    widget.onSaveOverride(
      ModelConfigOverride(
        contextLimit: ctxLimit!,
        maxOutputTokens: outLimit!,
        inputPerMillion: _ctrls[2].text.trim(),
        outputPerMillion: _ctrls[3].text.trim(),
        cacheReadPerMillion: _ctrls[4].text.trim(),
        cacheWritePerMillion: _ctrls[5].text.trim(),
        cacheWriteLongPerMillion: _ctrls[6].text.trim(),
        reasoningPerMillion: _ctrls[7].text.trim(),
        outputKind: _outputKind,
      ),
    );
  }

  ProviderFieldRow _fieldRow(
    BistreLocalizationController l10n,
    int i,
    L10nKey label,
    L10nKey ph,
  ) => ProviderFieldRow(
    label: l10n.t(label),
    ctrl: _ctrls[i],
    focus: _focus[i],
    placeholder: l10n.t(ph),
    errorText: _errors[i] == null ? null : l10n.t(_errors[i]!),
    onChanged: (_) {
      _hasUserEdits = true;
      if (_errors[i] != null) setState(() => _errors[i] = null);
    },
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final capabilities = buildModelCapabilityIndicators(
      theme,
      l10n,
      _catalogInfo,
    );

    return bistreColumn([
      SettingsSubpageHeader(
        onBack: widget.onBack,
        title: widget.modelId,
        trailing: EngravedButton(
          label: l10n.t(L10nKey.settingsModelFillCatalog),
          compact: true,
          onPressed: _fillingCatalog
              ? null
              : () => unawaited(_fillFromCatalog()),
        ),
      ),
      BistreSettingsSection(
        title: l10n.t(L10nKey.settingsModelLimitsHeading),
        children: [
          _fieldRow(
            l10n,
            0,
            L10nKey.settingsModelContextLimit,
            L10nKey.placeholderNumberTokens,
          ),
          _fieldRow(
            l10n,
            1,
            L10nKey.settingsModelReplyLimit,
            L10nKey.placeholderNumberTokens,
          ),
          settingsDropdownRow(
            dropdownKey: const ValueKey('model_output_kind_dropdown'),
            label: l10n.t(L10nKey.settingsModelOutputKind),
            selected: _outputKind,
            searchable: true,
            onSelected: (v) => setState(() {
              _hasUserEdits = true;
              _outputKind = v;
            }),
            options: settingsDropdownOptions(l10n, _outputKinds),
          ),
          if (capabilities.isNotEmpty)
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsModelCapabilitiesLabel),
              bottom: Wrap(
                key: const ValueKey('model_catalog_capabilities'),
                spacing: BistreSpacing.s12,
                runSpacing: BistreSpacing.s4,
                children: capabilities,
              ),
            ),
        ],
      ),
      BistreSettingsSection(
        title: l10n.t(L10nKey.settingsModelPricingHeading),
        children: [
          for (var i = 0; i < _priceLabels.length; i++)
            _fieldRow(
              l10n,
              i + 2,
              _priceLabels[i],
              L10nKey.placeholderPricePerMillion,
            ),
          BistreSpacing.xy(BistreSpacing.s4, 14).pad(
            EngravedButton(
              label: l10n.t(L10nKey.threadSave),
              primary: true,
              compact: true,
              onPressed: widget.configLoaded ? _save : null,
            ).align(AlignmentDirectional.centerEnd),
          ),
        ],
      ),
    ], spacing: BistreSpacing.s16);
  }
}
