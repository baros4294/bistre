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
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import 'provider_share_import.dart' show ProviderFieldRow;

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
  final TextEditingController headersCtrl;
  final FocusNode headersFocus;
  final TextEditingController bodyCtrl;
  final FocusNode bodyFocus;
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
  }

  @override
  void didUpdateWidget(covariant ProviderAdvancedSubpage oldWidget) {
    super.didUpdateWidget(oldWidget);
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
    _endpointCtrl.dispose();
    _endpointFocus.dispose();
    super.dispose();
  }

  Future<void> _persist(ProviderAdvancedConfig next) async {
    if (!widget.configLoaded) return;
    final providerId = widget.provider.id;
    setState(() => _cfg = next);
    await widget.controller.saveProviderAdvanced(providerId, next);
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
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final p = widget.provider;
    // Rows follow the API format requests use, so a Custom provider speaking Chat
    // Completions never shows a server-side feature that format lacks.
    final wire = _cfg.wireFor(p.dialect);
    final isAnthropic = wire == 'anthropic_messages';
    final isGemini = wire == 'gemini_interactions';
    final keepsState = isGemini || wire == 'openai_responses';
    final isCustom = p.dialect == 'custom_openai';
    final loaded = widget.configLoaded;
    final pageTitle = l10n.t(
      L10nKey.settingsProviderAdvancedPageTitle,
      <String, Object?>{'name': p.name},
    );

    Widget advToggle(
      String label,
      bool value,
      ProviderAdvancedConfig Function(bool v) patch, {
      String? description,
      bool? enabled,
    }) => SettingsToggleRow(
      label: label,
      description: description,
      value: value,
      enabled: enabled ?? loaded,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onChanged: (v) => unawaited(_persist(patch(v))),
    );

    final sections = <Widget>[
      BistreSettingsSection(
        title: l10n.t(L10nKey.settingsProviderProtocolHeading),
        children: [
          if (isCustom)
            SettingsDropdownRow<String>(
              dropdownKey: const ValueKey<String>(
                'provider_custom_format_dropdown',
              ),
              label: l10n.t(L10nKey.settingsProviderApiFormat),
              selected: _cfg.customDialect,
              onSelected: (v) =>
                  unawaited(_persist(_cfg.copyWith(customDialect: v))),
              options: settingsDropdownOptions<String>(
                l10n,
                const <(String, L10nKey)>[
                  ('openai_chat', L10nKey.settingsProviderFormatChat),
                  ('openai_responses', L10nKey.settingsProviderFormatResponses),
                  (
                    'anthropic_messages',
                    L10nKey.settingsProviderFormatAnthropic,
                  ),
                  ('gemini_interactions', L10nKey.settingsProviderFormatGemini),
                ],
              ),
            ),
          BistreSettingRow(
            label: l10n.t(
              L10nKey.settingsProviderRequestsGoTo,
              <String, Object?>{'url': _previewChatUrl(ctrl, p, wire)},
            ),
          ),
          BistreSettingRow(
            label: l10n.t(L10nKey.settingsProviderEndpointOverride),
            bottom: SettingsInputActionBar(
              controller: _endpointCtrl,
              focusNode: _endpointFocus,
              placeholder: l10n.t(L10nKey.placeholderEndpointPath),
              semanticsLabel: l10n.t(L10nKey.settingsProviderEndpointOverride),
              actionLabel: l10n.t(L10nKey.threadSave),
              actionEnabled: loaded,
              onSubmit: () => unawaited(
                _persist(
                  _cfg.copyWith(
                    endpointPathOverride: _endpointCtrl.text.trim(),
                  ),
                ),
              ),
            ),
          ),
          SettingsDropdownRow<String>(
            dropdownKey: const ValueKey<String>('provider_auth_mode_dropdown'),
            label: l10n.t(L10nKey.settingsProviderAuthMode),
            selected: _cfg.authHeaderMode,
            onSelected: (v) =>
                unawaited(_persist(_cfg.copyWith(authHeaderMode: v))),
            options: settingsDropdownOptions<String>(
              l10n,
              const <(String, L10nKey)>[
                ('native', L10nKey.settingsProviderAuthNative),
                ('bearer_only', L10nKey.settingsProviderAuthBearer),
                ('query_param', L10nKey.settingsProviderAuthQuery),
              ],
            ),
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
              l10n.t(L10nKey.settingsProviderOwnTools, <String, Object?>{
                'name': p.name,
              }),
              _cfg.providerTools,
              (v) => _cfg.copyWith(providerTools: v),
              description: l10n.t(
                ctrl.settings.isWalletUnlimited
                    ? L10nKey.settingsProviderOwnToolsHint
                    : L10nKey.settingsProviderOwnToolsCapped,
                <String, Object?>{'name': p.name},
              ),
            ),
          if (isAnthropic || isGemini || wire == 'openai_responses') ...[
            SettingsDropdownRow<String>(
              dropdownKey: const ValueKey<String>(
                'provider_service_tier_dropdown',
              ),
              label: l10n.t(L10nKey.settingsProviderServiceTier),
              description: l10n.t(L10nKey.settingsProviderServiceTierHint),
              selected: _cfg.serviceTier,
              onSelected: (v) =>
                  unawaited(_persist(_cfg.copyWith(serviceTier: v))),
              options: settingsDropdownOptions<String>(
                l10n,
                <(String, L10nKey)>[
                  ('auto', L10nKey.settingsProviderTierAuto),
                  ('standard', L10nKey.settingsProviderTierStandard),
                  ('flex', L10nKey.settingsProviderTierFlex),
                  ('priority', L10nKey.settingsProviderTierPriority),
                  if (isAnthropic) ('fast', L10nKey.settingsProviderTierFast),
                ],
              ),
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
              l10n.t(L10nKey.settingsProviderPaidTools, <String, Object?>{
                'name': p.name,
              }),
              _cfg.paidProviderTools,
              (v) => _cfg.copyWith(paidProviderTools: v),
              description: l10n.t(
                L10nKey.settingsProviderPaidToolsHint,
                <String, Object?>{'name': p.name},
              ),
            ),
          ],
        ],
      ),
      if (keepsState) ...[
        const SizedBox(height: BistreSpacing.s16),
        BistreSettingsSection(
          children: [
            // Safety & Budget > Private requests wins over this switch.
            SettingsToggleRow(
              key: const ValueKey<String>('provider_store_server_row'),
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
                ctrl.saveProviderConfig(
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
      ],
      const SizedBox(height: BistreSpacing.s16),
      BistreSettingsSection(
        title: l10n.t(L10nKey.chatReasoningEffort),
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: BistreSpacing.s16,
              vertical: 14,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (isExplicitThinkingValue(_cfg.defaultThinkingEffort)) ...[
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: InkText(
                      thinkingDisplayLabel(l10n, _cfg.defaultThinkingEffort),
                      role: InkTextRole.captionMeta,
                      color: theme.accentBrass,
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
                ThinkingEffortPicker(
                  value: _cfg.defaultThinkingEffort,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  disabledLevels: ctrl.disabledThinkingLevels,
                  onChanged: (effort) => unawaited(
                    _persist(_cfg.copyWith(defaultThinkingEffort: effort)),
                  ),
                ),
              ],
            ),
          ),
          SettingsInputRow(
            label: l10n.t(L10nKey.providerHeadersLabel),
            controller: widget.headersCtrl,
            focusNode: widget.headersFocus,
            placeholder: l10n.t(L10nKey.providerHeadersPlaceholder),
            maxLines: 3,
          ),
          SettingsInputRow(
            label: l10n.t(L10nKey.providerExtraBodyLabel),
            controller: widget.bodyCtrl,
            focusNode: widget.bodyFocus,
            placeholder: l10n.t(L10nKey.providerExtraBodyPlaceholder),
            maxLines: 3,
            bottomExtra: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: EngravedButton(
                label: l10n.t(L10nKey.threadSave),
                primary: true,
                compact: true,
                onPressed: !loaded
                    ? null
                    : () => unawaited(
                        ctrl.saveProviderOverrides(
                          providerId: p.id,
                          headersJson: widget.headersCtrl.text,
                          bodyJson: widget.bodyCtrl.text,
                        ),
                      ),
              ),
            ),
          ),
        ],
      ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSubpageHeader(onBack: widget.onBack, title: pageTitle),
        if (!loaded) ...[
          const SizedBox(height: BistreSpacing.s12),
          BistreStatusNote(
            label: l10n.t(L10nKey.settingsProviderLoadingAdvanced),
          ),
        ],
        const SizedBox(height: BistreSpacing.s16),
        IgnorePointer(
          ignoring: !loaded,
          child: ExcludeFocus(
            excluding: !loaded,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: sections,
            ),
          ),
        ),
      ],
    );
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
  static const List<L10nKey> _priceLabels = <L10nKey>[
    L10nKey.settingsModelPriceInput,
    L10nKey.settingsModelPriceOutput,
    L10nKey.settingsModelPriceReused,
    L10nKey.settingsModelPriceSaved,
    L10nKey.settingsModelPriceSavedLong,
    L10nKey.settingsModelPriceReasoning,
  ];

  final TextEditingController _ctxCtrl = TextEditingController();
  final TextEditingController _outCtrl = TextEditingController();
  final FocusNode _ctxFocus = FocusNode();
  final FocusNode _outFocus = FocusNode();
  final List<TextEditingController> _priceCtrls =
      List<TextEditingController>.generate(
        _priceLabels.length,
        (_) => TextEditingController(),
        growable: false,
      );
  final List<FocusNode> _priceFocus = List<FocusNode>.generate(
    _priceLabels.length,
    (_) => FocusNode(),
    growable: false,
  );
  String _outputKind = '';
  L10nKey? _validationError;

  static const List<(String, L10nKey)> _outputKinds = <(String, L10nKey)>[
    ('', L10nKey.settingsModelOutputAuto),
    ('text', L10nKey.settingsModelOutputText),
    ('image', L10nKey.settingsModelOutputImage),
    ('video', L10nKey.settingsModelOutputVideo),
    ('audio', L10nKey.settingsModelOutputAudio),
    ('text_image', L10nKey.settingsModelOutputTextImage),
    ('text_audio', L10nKey.settingsModelOutputTextAudio),
  ];

  void _syncFromConfig() {
    final c = widget.config;
    _ctxCtrl.text = '${c.contextLimit}';
    _outCtrl.text = '${c.maxOutputTokens}';
    final prices = <String>[
      c.inputPerMillion,
      c.outputPerMillion,
      c.cacheReadPerMillion,
      c.cacheWritePerMillion,
      c.cacheWriteLongPerMillion,
      c.reasoningPerMillion,
    ];
    for (var i = 0; i < _priceCtrls.length; i++) {
      _priceCtrls[i].text = prices[i];
    }
    _outputKind = c.outputKind;
    _validationError = null;
  }

  @override
  void initState() {
    super.initState();
    _syncFromConfig();
  }

  @override
  void didUpdateWidget(covariant ProviderModelConfigSubpage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider.id != widget.provider.id ||
        oldWidget.modelId != widget.modelId ||
        (!oldWidget.configLoaded && widget.configLoaded)) {
      _syncFromConfig();
    }
  }

  @override
  void dispose() {
    disposeNotifiers(<ChangeNotifier>[
      _ctxCtrl,
      _outCtrl,
      _ctxFocus,
      _outFocus,
      ..._priceCtrls,
      ..._priceFocus,
    ]);
    super.dispose();
  }

  bool _fillingCatalog = false;

  Future<void> _fillFromCatalog() async {
    if (_fillingCatalog) return;
    setState(() => _fillingCatalog = true);
    try {
      final info = await widget.controller.lookupModelCatalogInfo(
        widget.provider.id,
        widget.modelId,
      );
      if (!mounted) return;
      if (info == null) {
        widget.controller.showToast(L10nKey.toastCatalogNotFound);
        return;
      }
      final micros = <int?>[
        info.inputPerMtokMicros,
        info.outputPerMtokMicros,
        info.cachedInputPerMtokMicros,
        info.cacheWritePerMtokMicros,
        info.cacheWrite1hPerMtokMicros,
      ];
      setState(() {
        if (info.contextWindow != null && info.contextWindow! > 0) {
          _ctxCtrl.text = '${info.contextWindow}';
        }
        if (info.maxOutputTokens != null && info.maxOutputTokens! > 0) {
          _outCtrl.text = '${info.maxOutputTokens}';
        }
        for (var i = 0; i < micros.length; i++) {
          final m = micros[i];
          if (m != null) {
            _priceCtrls[i].text = formatMicrosUsd(
              m,
              exact: true,
              includeSymbol: false,
            );
          }
        }
        _validationError = null;
      });
      widget.controller.showToast(L10nKey.toastCatalogFilled);
    } finally {
      if (mounted) setState(() => _fillingCatalog = false);
    }
  }

  void _save() {
    if (!widget.configLoaded) return;
    final ctxLimit = parsePositiveSettingsInt(_ctxCtrl.text);
    final outLimit = parsePositiveSettingsInt(_outCtrl.text);
    if (ctxLimit == null || outLimit == null) {
      setState(() => _validationError = L10nKey.settingsModelInvalidLimit);
      return;
    }
    for (final ctrl in _priceCtrls) {
      final raw = ctrl.text.trim();
      if (raw.isNotEmpty && FolioController.parseUsdToMicros(raw) == null) {
        setState(() => _validationError = L10nKey.settingsModelInvalidPrice);
        return;
      }
    }
    if (_validationError != null) setState(() => _validationError = null);
    widget.onSaveOverride(
      ModelConfigOverride(
        contextLimit: ctxLimit,
        maxOutputTokens: outLimit,
        inputPerMillion: _priceCtrls[0].text.trim(),
        outputPerMillion: _priceCtrls[1].text.trim(),
        cacheReadPerMillion: _priceCtrls[2].text.trim(),
        cacheWritePerMillion: _priceCtrls[3].text.trim(),
        cacheWriteLongPerMillion: _priceCtrls[4].text.trim(),
        reasoningPerMillion: _priceCtrls[5].text.trim(),
        outputKind: _outputKind,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
        const SizedBox(height: BistreSpacing.s16),
        BistreSettingsSection(
          title: l10n.t(L10nKey.settingsModelLimitsHeading),
          children: [
            ProviderFieldRow(
              label: l10n.t(L10nKey.settingsModelContextLimit),
              ctrl: _ctxCtrl,
              focus: _ctxFocus,
              placeholder: l10n.t(L10nKey.placeholderNumberTokens),
            ),
            ProviderFieldRow(
              label: l10n.t(L10nKey.settingsModelReplyLimit),
              ctrl: _outCtrl,
              focus: _outFocus,
              placeholder: l10n.t(L10nKey.placeholderNumberTokens),
            ),
            SettingsDropdownRow<String>(
              dropdownKey: const ValueKey<String>('model_output_kind_dropdown'),
              label: l10n.t(L10nKey.settingsModelOutputKind),
              selected: _outputKind,
              onSelected: (v) => setState(() => _outputKind = v),
              options: settingsDropdownOptions<String>(l10n, _outputKinds),
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s16),
        BistreSettingsSection(
          title: l10n.t(L10nKey.settingsModelPricingHeading),
          children: [
            for (var i = 0; i < _priceLabels.length; i++)
              ProviderFieldRow(
                label: l10n.t(_priceLabels[i]),
                ctrl: _priceCtrls[i],
                focus: _priceFocus[i],
                placeholder: l10n.t(L10nKey.placeholderPricePerMillion),
              ),
            Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_validationError case final err?)
                    SettingsInlineError(message: l10n.t(err)),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: EngravedButton(
                      label: l10n.t(L10nKey.threadSave),
                      primary: true,
                      compact: true,
                      onPressed: widget.configLoaded ? _save : null,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}
