import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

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

  final _ctrls = List.generate(4, (_) => TextEditingController());
  final _focus = List.generate(4, (_) => FocusNode());
  late String _selectedId;
  bool _showKey = false;
  bool _showCustomKey = false;
  bool _saving = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    final starters = _starterProviders();
    _selectedId = starters.isNotEmpty ? starters.first.id : _kCustomId;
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
    });
  }

  void _clearError() {
    if (_errorMessage != null) setState(() => _errorMessage = null);
  }

  static bool _isValidServerUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    final scheme = uri?.scheme.toLowerCase();
    return (scheme == 'http' || scheme == 'https') &&
        (uri?.host.isNotEmpty ?? false);
  }

  bool _fail(String message, int focusIndex) {
    setState(() => _errorMessage = message);
    _focus[focusIndex].requestFocus();
    return true;
  }

  Future<void> _submit() async {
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
        () => widget.controller.saveProviderApiKey(selected.id, key),
      );
      return;
    }
    final url = _ctrls[1].text.trim();
    if (!_isValidServerUrl(url) &&
        _fail(l10n.t(L10nKey.providerSetupErrorUrl), 1)) {
      return;
    }
    final host = Uri.tryParse(url)?.host.trim() ?? '';
    await _runSave(
      l10n,
      () async =>
          await widget.controller.createCustomProvider(
            name: host.isNotEmpty
                ? host
                : l10n.t(L10nKey.providerSetupLocalOption),
            baseUrl: url,
            defaultModel: _ctrls[2].text.trim(),
            apiKey: _ctrls[3].text.trim(),
          ) !=
          null,
    );
  }

  Future<void> _runSave(
    BistreLocalizationController l10n,
    Future<bool> Function() action,
  ) async {
    setState(() {
      _saving = true;
      _errorMessage = null;
    });
    final ok = await action();
    if (!mounted) return;
    final diag = widget.controller.lastDiagnosticKey;
    setState(() {
      _saving = false;
      if (!ok) {
        _errorMessage = l10n.t(
          (diag == null ? null : L10nKey.byKey[diag]) ??
              L10nKey.providerSetupErrorSave,
        );
      }
    });
  }

  Widget _field(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int index,
    String keyName,
    String label,
    String placeholder, {
    bool? revealed,
    String? toggleKey,
    VoidCallback? onToggle,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkText(label, role: InkTextRole.labelStrong, color: theme.inkPrimary),
      const SizedBox(height: BistreSpacing.s8),
      QuillInput(
        key: Key(keyName),
        controller: _ctrls[index],
        focusNode: _focus[index],
        placeholder: placeholder,
        semanticsLabel: label,
        obscureText: revealed == false,
        maxLines: 1,
        onChanged: (_) => _clearError(),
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

  List<Widget> _buildFields(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineProvider? selected,
  ) => selected != null
      ? [
          _field(
            theme,
            l10n,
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
        ]
      : [
          _field(
            theme,
            l10n,
            1,
            'quick_setup_server_url_input',
            l10n.t(L10nKey.providerFieldBaseUrl),
            l10n.t(L10nKey.providerSetupServerUrlPlaceholder),
          ),
          const SizedBox(height: BistreSpacing.s12),
          _field(
            theme,
            l10n,
            2,
            'quick_setup_model_input',
            l10n.t(L10nKey.providerFieldModel),
            l10n.t(L10nKey.providerFieldModelPlaceholder),
          ),
          const SizedBox(height: BistreSpacing.s12),
          _field(
            theme,
            l10n,
            3,
            'quick_setup_custom_api_key_input',
            l10n.t(L10nKey.providerSetupOptionalApiKey),
            l10n.t(L10nKey.providerFieldApiKeyPlaceholder),
            revealed: _showCustomKey,
            toggleKey: 'quick_setup_toggle_custom_key',
            onToggle: () => setState(() => _showCustomKey = !_showCustomKey),
          ),
        ];

  Widget _buildFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final settingsLabel = l10n.t(L10nKey.providerSetupFullSettings);
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: BistreSpacing.s16,
      runSpacing: BistreSpacing.s12,
      children: [
        EngravedButton(
          key: const Key('quick_setup_submit'),
          label: l10n.t(L10nKey.providerSetupCta),
          primary: true,
          onPressed: _saving ? null : () => unawaited(_submit()),
        ),
        TapTargetExpander(
          minSize: minTapTarget,
          child: BistreInteractive(
            key: const Key('quick_setup_open_settings'),
            onTap: widget.onOpenProviders,
            semanticsLabel: settingsLabel,
            pressScale: 0.97,
            hoverScale: 1.01,
            builder: (_, hovered, focused) => DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BistreRadius.control,
                border: focused
                    ? Border.all(color: theme.accentBrass, width: 2)
                    : null,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.all(BistreSpacing.s4),
                child: InkText(
                  settingsLabel,
                  role: InkTextRole.labelStrong,
                  color: hovered ? theme.inkPrimary : theme.inkMuted,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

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
          tooltip: l10n.t(L10nKey.providerSetupStarterHint, <String, Object?>{
            'provider': p.name,
          }),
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
        tooltip: l10n.t(L10nKey.providerSetupLocalOptionHint),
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
          if (_errorMessage case final err?) ...[
            const SizedBox(height: BistreSpacing.s12),
            Semantics(
              liveRegion: true,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BistreIcon(
                    BistreUiIcon.info,
                    size: 14,
                    color: theme.statusErr,
                  ),
                  const SizedBox(width: BistreSpacing.s8),
                  Expanded(
                    child: InkText(
                      err,
                      role: InkTextRole.captionMeta,
                      color: theme.statusErr,
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: BistreSpacing.s24),
          _buildFooter(theme, l10n),
        ],
      ),
    );
  }
}
