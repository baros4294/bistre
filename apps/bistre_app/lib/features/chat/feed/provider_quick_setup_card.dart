import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'provider_quick_setup_parts.dart';

/// Inline first-run provider setup card shown inside the empty chat reading column.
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

class _ProviderQuickSetupCardState extends State<ProviderQuickSetupCard> {
  static const _kCustomId = '__custom_local__';
  static const _kStarterOrder = [
    'openai',
    'google_gemini',
    'anthropic',
    'openrouter',
  ];
  static const _kLocalPresetSlugs = ['ollama', 'lmstudio', 'vllm', 'server'];

  final _ctrls = List.generate(4, (_) => TextEditingController());
  final _focus = List.generate(4, (_) => FocusNode());
  late String _selectedId;
  String _selectedPresetSlug = 'ollama';
  bool _showKey = false;
  bool _showCustomKey = false;
  bool _saving = false;
  bool _verificationFailed = false;
  (int, String)? _fieldError;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    final starters = _starterProviders();
    _selectedId = starters.isNotEmpty ? starters.first.id : _kCustomId;
    if (_selectedId == _kCustomId) _applyInitialLocalPreset();
  }

  @override
  void dispose() {
    for (final n in [..._ctrls, ..._focus]) {
      n.dispose();
    }
    super.dispose();
  }

  List<EngineProvider> _starterProviders() {
    final all = widget.controller.providers;
    final byId = {for (final p in all) p.id: p};
    final ordered = [for (final id in _kStarterOrder) ?byId[id]];
    return ordered.isNotEmpty
        ? ordered
        : all.where((p) => p.requiresApiKey).toList(growable: false);
  }

  List<EngineProviderPreset> _localPresets() {
    final bySlug = {
      for (final p in widget.controller.gateway.providerPresets())
        if (!p.requiresApiKey) p.iconSlug: p,
    };
    return [for (final slug in _kLocalPresetSlugs) ?bySlug[slug]];
  }

  EngineProviderPreset? _resolveLocalPreset(List<EngineProviderPreset> list) =>
      list.where((p) => p.iconSlug == _selectedPresetSlug).firstOrNull ??
      list.firstOrNull;

  void _applyInitialLocalPreset() {
    final preset = _resolveLocalPreset(_localPresets());
    if (preset == null) return;
    _selectedPresetSlug = preset.iconSlug;
    if (_ctrls[1].text.trim().isEmpty && preset.iconSlug != 'server') {
      _ctrls[1].text = preset.defaultBaseUrl;
    }
  }

  EngineProvider? _resolveSelected(List<EngineProvider> starters) =>
      _selectedId == _kCustomId
      ? null
      : starters.where((p) => p.id == _selectedId).firstOrNull ??
            starters.firstOrNull;

  void _resetError() {
    _fieldError = _errorMessage = null;
    _verificationFailed = false;
  }

  void _selectOption(String id) {
    if (_selectedId == id) return;
    setState(() {
      _selectedId = id;
      _resetError();
      if (id == _kCustomId) _applyInitialLocalPreset();
    });
  }

  void _selectPreset(EngineProviderPreset preset) {
    if (_selectedPresetSlug == preset.iconSlug) return;
    setState(() {
      _selectedPresetSlug = preset.iconSlug;
      _resetError();
      _ctrls[1].text = preset.iconSlug == 'server' ? '' : preset.defaultBaseUrl;
    });
  }

  void _clearFieldError(int index) {
    final clearField = _fieldError?.$1 == index;
    if (!clearField && _errorMessage == null && !_verificationFailed) return;
    setState(() {
      if (clearField) _fieldError = null;
      _errorMessage = null;
      _verificationFailed = false;
    });
  }

  static bool _isValidServerUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    final scheme = uri?.scheme.toLowerCase();
    return (scheme == 'http' || scheme == 'https') &&
        (uri?.host.isNotEmpty ?? false);
  }

  static String _displayHost(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return url.trim();
    return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
  }

  bool _failField(String message, int focusIndex) {
    setState(() {
      _fieldError = (focusIndex, message);
      _errorMessage = null;
      _verificationFailed = false;
    });
    _focus[focusIndex].requestFocus();
    return true;
  }

  Future<void> _submit({bool verify = true}) async {
    if (_saving) return;
    final l10n = BistreLocalizations.of(context);
    final selected = _resolveSelected(_starterProviders());
    if (selected != null) {
      final key = _ctrls[0].text.trim();
      if (key.isEmpty && _failField(l10n.t(L10nKey.providerSetupErrorKey), 0)) {
        return;
      }
      await _runSave(
        l10n,
        verify: verify,
        action: () => verify
            ? widget.controller.verifyAndSaveProviderApiKey(selected.id, key)
            : widget.controller.saveProviderApiKey(selected.id, key),
      );
      return;
    }
    final url = _ctrls[1].text.trim();
    if (!_isValidServerUrl(url) &&
        _failField(l10n.t(L10nKey.providerSetupErrorUrl), 1)) {
      return;
    }
    final preset = _resolveLocalPreset(_localPresets());
    final isCustom = preset == null || preset.iconSlug == 'server';
    final host = Uri.tryParse(url)?.host.trim() ?? '';
    final name = !isCustom
        ? preset.name
        : (host.isNotEmpty ? host : l10n.t(L10nKey.providerSetupLocalOption));
    await _runSave(
      l10n,
      verify: verify,
      localName: isCustom ? null : preset.name,
      localHost: _displayHost(url),
      action: () async {
        final create = verify
            ? widget.controller.verifyAndCreateCustomProvider
            : widget.controller.createProvider;
        return (await create(
              name: name,
              baseUrl: url,
              defaultModel: isCustom ? _ctrls[2].text.trim() : '',
              dialect: preset?.dialect ?? 'custom_openai',
              iconSlug: preset?.iconSlug ?? 'server',
              apiKey: isCustom ? _ctrls[3].text.trim() : null,
            )) !=
            null;
      },
    );
  }

  String _resolveErrorMessage(
    BistreLocalizationController l10n, {
    required bool verify,
    String? localName,
    String? localHost,
  }) {
    final diag = widget.controller.lastDiagnosticKey;
    final isConnErr =
        diag == null ||
        diag == 'diag.provider.request_failed' ||
        diag == 'diag.network.unreachable' ||
        diag == 'diag.network.timeout';
    if (verify && localName != null && localHost != null && isConnErr) {
      return l10n.t(L10nKey.providerSetupErrorUnreachable, <String, Object?>{
        'provider': localName,
        'host': localHost,
      });
    }
    return l10n.t(L10nKey.byKey[diag] ?? L10nKey.providerSetupErrorSave);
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
      _fieldError = null;
      _errorMessage = null;
    });
    final ok = await action();
    if (!mounted) return;
    setState(() {
      _saving = false;
      _verificationFailed = !ok && verify;
      if (!ok) {
        _errorMessage = _resolveErrorMessage(
          l10n,
          verify: verify,
          localName: localName,
          localHost: localHost,
        );
      }
    });
  }

  Widget _field(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int i,
    String keyName,
    L10nKey labelKey,
    String ph, {
    bool? revealed,
    String? toggleKey,
    VoidCallback? onToggle,
  }) {
    final label = l10n.t(labelKey);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(label, role: InkTextRole.labelStrong, color: theme.inkPrimary),
        const SizedBox(height: BistreSpacing.s8),
        QuillInput(
          key: Key(keyName),
          controller: _ctrls[i],
          focusNode: _focus[i],
          placeholder: ph,
          semanticsLabel: label,
          errorText: _fieldError?.$1 == i ? _fieldError!.$2 : null,
          obscureText: revealed == false,
          maxLines: 1,
          onChanged: (_) => _clearFieldError(i),
          onSubmitted: () => unawaited(_submit()),
          trailing: onToggle == null
              ? null
              : BistreIconButton(
                  key: Key(toggleKey!),
                  icon: revealed! ? BistreUiIcon.eyeOff : BistreUiIcon.eye,
                  size: 16,
                  dimension: 28,
                  semanticsLabel: l10n.t(
                    revealed
                        ? L10nKey.providerActionHideKey
                        : L10nKey.providerActionShowKey,
                  ),
                  onPressed: onToggle,
                ),
        ),
      ],
    );
  }

  List<Widget> _buildFields(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineProvider? selected,
  ) {
    final tr = l10n.t;
    if (selected != null) {
      return [
        _field(
          theme,
          l10n,
          0,
          'quick_setup_api_key_input',
          L10nKey.providerFieldApiKey,
          tr(L10nKey.providerSetupKeyPlaceholder, {'provider': selected.name}),
          revealed: _showKey,
          toggleKey: 'quick_setup_toggle_key',
          onToggle: () => setState(() => _showKey = !_showKey),
        ),
      ];
    }
    final presets = _localPresets();
    final active = _resolveLocalPreset(presets);
    final isCustom = active == null || active.iconSlug == 'server';
    return [
      if (presets.isNotEmpty) ...[
        buildQuickSetupPresetSelector(
          theme,
          l10n,
          presets: presets,
          activeSlug: active?.iconSlug,
          onSelected: _selectPreset,
        ),
        const SizedBox(height: BistreSpacing.s16),
      ],
      _field(
        theme,
        l10n,
        1,
        'quick_setup_server_url_input',
        L10nKey.providerFieldBaseUrl,
        tr(L10nKey.providerSetupServerUrlPlaceholder),
      ),
      if (!isCustom) ...[
        const SizedBox(height: BistreSpacing.s8),
        InkText(
          tr(L10nKey.providerSetupModelsAutoHint),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
      ] else ...[
        const SizedBox(height: BistreSpacing.s12),
        _field(
          theme,
          l10n,
          2,
          'quick_setup_model_input',
          L10nKey.providerFieldModel,
          tr(L10nKey.providerFieldModelPlaceholder),
        ),
        const SizedBox(height: BistreSpacing.s12),
        _field(
          theme,
          l10n,
          3,
          'quick_setup_custom_api_key_input',
          L10nKey.providerSetupOptionalApiKey,
          tr(L10nKey.providerFieldApiKeyPlaceholder),
          revealed: _showCustomKey,
          toggleKey: 'quick_setup_toggle_custom_key',
          onToggle: () => setState(() => _showCustomKey = !_showCustomKey),
        ),
      ],
    ];
  }

  Widget _buildFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => Wrap(
    alignment: WrapAlignment.spaceBetween,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: BistreSpacing.s16,
    runSpacing: BistreSpacing.s12,
    children: [
      Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: BistreSpacing.s12,
        runSpacing: BistreSpacing.s8,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 148),
            child: EngravedButton(
              key: const Key('quick_setup_submit'),
              label: _saving
                  ? l10n.t(L10nKey.providerSetupVerifying)
                  : l10n.t(L10nKey.providerSetupCta),
              primary: true,
              onPressed: _saving ? null : () => unawaited(_submit()),
            ),
          ),
          if (_verificationFailed)
            buildQuickSetupFooterLink(
              theme,
              const Key('quick_setup_save_anyway'),
              l10n.t(L10nKey.providerSetupSaveWithoutVerifying),
              _saving ? null : () => unawaited(_submit(verify: false)),
            ),
        ],
      ),
      buildQuickSetupFooterLink(
        theme,
        const Key('quick_setup_open_settings'),
        l10n.t(L10nKey.providerSetupFullSettings),
        widget.onOpenProviders,
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final starters = _starterProviders();
    final selected = _resolveSelected(starters);

    return FolioSurface(
      tone: FolioTone.elevated,
      customBorderRadius: BistreRadius.surface,
      boxShadow: theme.cardShadow,
      padding: EdgeInsetsDirectional.all(
        isPhoneWidth(context) ? BistreSpacing.s16 : BistreSpacing.s24,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const BistreIcon.accent(BistreUiIcon.key),
              const SizedBox(width: BistreSpacing.s8),
              Expanded(
                child: InkText(
                  l10n.t(L10nKey.providerSetupTitle),
                  role: InkTextRole.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: BistreSpacing.s8),
          InkText(
            l10n.t(L10nKey.providerSetupBody),
            role: InkTextRole.bodyCompact,
            color: theme.inkSecondary,
          ),
          const SizedBox(height: BistreSpacing.s24),
          buildQuickSetupProviderChips(
            theme,
            l10n,
            starters: starters,
            selected: selected,
            customId: _kCustomId,
            onSelected: _selectOption,
          ),
          const SizedBox(height: BistreSpacing.s24),
          ..._buildFields(theme, l10n, selected),
          const SizedBox(height: BistreSpacing.s12),
          buildQuickSetupErrorBanner(theme, _errorMessage),
          const SizedBox(height: BistreSpacing.s12),
          _buildFooter(theme, l10n),
        ],
      ),
    );
  }
}
