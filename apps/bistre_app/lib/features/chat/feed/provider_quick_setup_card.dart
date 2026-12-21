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
    final ordered = [
      for (final id in _kStarterOrder)
        if (byId[id] case final p?) p,
    ];
    return ordered.isNotEmpty
        ? ordered
        : all.where((p) => p.requiresApiKey).toList(growable: false);
  }

  List<EngineProviderPreset> _localPresets() {
    final bySlug = {
      for (final p in widget.controller.gateway.providerPresets())
        if (!p.requiresApiKey) p.iconSlug: p,
    };
    return [
      for (final slug in _kLocalPresetSlugs)
        if (bySlug[slug] case final p?) p,
    ];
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

  void _selectOption(String id) {
    if (_selectedId == id) return;
    setState(() {
      _selectedId = id;
      _errorMessage = null;
      _verificationFailed = false;
      if (id == _kCustomId) _applyInitialLocalPreset();
    });
  }

  void _selectPreset(EngineProviderPreset preset) {
    if (_selectedPresetSlug == preset.iconSlug) return;
    setState(() {
      _selectedPresetSlug = preset.iconSlug;
      _errorMessage = null;
      _verificationFailed = false;
      _ctrls[1].text = preset.iconSlug == 'server' ? '' : preset.defaultBaseUrl;
    });
  }

  void _clearError() {
    if (_errorMessage != null || _verificationFailed) {
      setState(() {
        _errorMessage = null;
        _verificationFailed = false;
      });
    }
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

  bool _fail(String message, int focusIndex) {
    setState(() {
      _errorMessage = message;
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
      if (key.isEmpty && _fail(l10n.t(L10nKey.providerSetupErrorKey), 0)) {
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
        _fail(l10n.t(L10nKey.providerSetupErrorUrl), 1)) {
      return;
    }
    final preset = _resolveLocalPreset(_localPresets());
    final isCustom = preset == null || preset.iconSlug == 'server';
    final host = Uri.tryParse(url)?.host.trim() ?? '';
    final providerName = !isCustom
        ? preset.name
        : (host.isNotEmpty ? host : l10n.t(L10nKey.providerSetupLocalOption));
    await _runSave(
      l10n,
      verify: verify,
      localName: isCustom ? null : preset.name,
      localHost: _displayHost(url),
      action: () async {
        final model = isCustom ? _ctrls[2].text.trim() : '';
        final dialect = preset?.dialect ?? 'custom_openai';
        final slug = preset?.iconSlug ?? 'server';
        final key = isCustom ? _ctrls[3].text.trim() : null;
        final created = verify
            ? await widget.controller.verifyAndCreateCustomProvider(
                name: providerName,
                baseUrl: url,
                defaultModel: model,
                dialect: dialect,
                iconSlug: slug,
                apiKey: key,
              )
            : await widget.controller.createProvider(
                name: providerName,
                baseUrl: url,
                defaultModel: model,
                dialect: dialect,
                iconSlug: slug,
                apiKey: key,
              );
        return created != null;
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
    final isConnectionError =
        diag == null ||
        diag == 'diag.provider.request_failed' ||
        diag == 'diag.network.unreachable' ||
        diag == 'diag.network.timeout';
    if (verify && localName != null && localHost != null && isConnectionError) {
      return l10n.t(L10nKey.providerSetupErrorUnreachable, <String, Object?>{
        'provider': localName,
        'host': localHost,
      });
    }
    return l10n.t(
      (diag == null ? null : L10nKey.byKey[diag]) ??
          L10nKey.providerSetupErrorSave,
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
      _errorMessage = null;
    });
    final ok = await action();
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (!ok) {
        _verificationFailed = verify;
        _errorMessage = _resolveErrorMessage(
          l10n,
          verify: verify,
          localName: localName,
          localHost: localHost,
        );
      } else {
        _verificationFailed = false;
      }
    });
  }

  Widget _field(
    int index,
    String keyName,
    String label,
    String placeholder, {
    bool? revealed,
    String? toggleKey,
    VoidCallback? onToggle,
  }) => QuickSetupField(
    inputKey: keyName,
    controller: _ctrls[index],
    focusNode: _focus[index],
    label: label,
    placeholder: placeholder,
    onChanged: (_) => _clearError(),
    onSubmitted: () => unawaited(_submit()),
    revealed: revealed,
    toggleKey: toggleKey,
    onToggle: onToggle,
  );

  List<Widget> _buildCustomExtraFields(BistreLocalizationController l10n) => [
    const SizedBox(height: BistreSpacing.s12),
    _field(
      2,
      'quick_setup_model_input',
      l10n.t(L10nKey.providerFieldModel),
      l10n.t(L10nKey.providerFieldModelPlaceholder),
    ),
    const SizedBox(height: BistreSpacing.s12),
    _field(
      3,
      'quick_setup_custom_api_key_input',
      l10n.t(L10nKey.providerSetupOptionalApiKey),
      l10n.t(L10nKey.providerFieldApiKeyPlaceholder),
      revealed: _showCustomKey,
      toggleKey: 'quick_setup_toggle_custom_key',
      onToggle: () => setState(() => _showCustomKey = !_showCustomKey),
    ),
  ];

  List<Widget> _buildFields(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineProvider? selected,
  ) {
    if (selected != null) {
      return [
        _field(
          0,
          'quick_setup_api_key_input',
          l10n.t(L10nKey.providerFieldApiKey),
          l10n.t(L10nKey.providerSetupKeyPlaceholder, {
            'provider': selected.name,
          }),
          revealed: _showKey,
          toggleKey: 'quick_setup_toggle_key',
          onToggle: () => setState(() => _showKey = !_showKey),
        ),
      ];
    }
    final presets = _localPresets();
    final activePreset = _resolveLocalPreset(presets);
    final isCustom = activePreset == null || activePreset.iconSlug == 'server';
    return [
      if (presets.isNotEmpty) ...[
        QuickSetupPresetSelector(
          presets: presets,
          activeSlug: activePreset?.iconSlug,
          onSelected: _selectPreset,
        ),
        const SizedBox(height: BistreSpacing.s16),
      ],
      _field(
        1,
        'quick_setup_server_url_input',
        l10n.t(L10nKey.providerFieldBaseUrl),
        l10n.t(L10nKey.providerSetupServerUrlPlaceholder),
      ),
      if (!isCustom) ...[
        const SizedBox(height: BistreSpacing.s8),
        InkText(
          l10n.t(L10nKey.providerSetupModelsAutoHint),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
      ] else
        ..._buildCustomExtraFields(l10n),
    ];
  }

  Widget _buildFooter(BistreLocalizationController l10n) => Wrap(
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
            QuickSetupFooterLink(
              linkKey: const Key('quick_setup_save_anyway'),
              label: l10n.t(L10nKey.providerSetupSaveWithoutVerifying),
              onTap: _saving ? null : () => unawaited(_submit(verify: false)),
            ),
        ],
      ),
      QuickSetupFooterLink(
        linkKey: const Key('quick_setup_open_settings'),
        label: l10n.t(L10nKey.providerSetupFullSettings),
        onTap: widget.onOpenProviders,
      ),
    ],
  );

  Widget _buildProviderChips(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<EngineProvider> starters,
    EngineProvider? selected,
  ) => Wrap(
    spacing: BistreSpacing.s8,
    runSpacing: BistreSpacing.s8,
    children: [
      for (final p in starters)
        InkChip(
          key: ValueKey('quick_setup_chip_${p.id}'),
          label: p.name,
          selected: selected?.id == p.id,
          leading: LabIcon(
            iconSlug: p.iconSlug,
            customIconPath: p.customIconPath,
            dialect: p.dialect,
            providerName: p.name,
            size: 15,
          ),
          onSelected: () => _selectOption(p.id),
        ),
      InkChip(
        key: const ValueKey('quick_setup_chip_custom'),
        label: l10n.t(L10nKey.providerSetupLocalOption),
        selected: selected == null,
        leading: BistreIcon(
          BistreUiIcon.server,
          size: 14,
          color: selected == null ? theme.accentBrass : theme.inkSecondary,
        ),
        onSelected: () => _selectOption(_kCustomId),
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
              BistreIcon(BistreUiIcon.key, size: 16, color: theme.accentBrass),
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
          _buildProviderChips(theme, l10n, starters, selected),
          const SizedBox(height: BistreSpacing.s24),
          ..._buildFields(theme, l10n, selected),
          const SizedBox(height: BistreSpacing.s12),
          QuickSetupErrorBanner(message: _errorMessage),
          const SizedBox(height: BistreSpacing.s12),
          _buildFooter(l10n),
        ],
      ),
    );
  }
}
