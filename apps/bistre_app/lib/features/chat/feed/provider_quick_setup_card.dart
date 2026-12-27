import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/providers/provider_verify_helper.dart';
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

  final _ctrls = List.generate(4, (_) => TextEditingController());
  final _focus = List.generate(4, (_) => FocusNode());
  late String _selectedId;
  String _selectedPresetSlug = '';
  bool _showKey = false, _showCustomKey = false;
  bool _saving = false, _verificationFailed = false;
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
    final seen = <String>{};
    final ordered = <EngineProvider>[];
    for (final id in _kStarterOrder) {
      final p = byId[id];
      if (p != null && seen.add(p.id)) ordered.add(p);
    }
    for (final p in all) {
      if (p.requiresApiKey && seen.add(p.id)) ordered.add(p);
    }
    return ordered;
  }

  List<EngineProviderPreset> _localPresets() => [
    for (final p in widget.controller.gateway.providerPresets())
      if (!p.requiresApiKey) p,
  ];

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
    if (selected != null) {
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
      return;
    }
    final url = _ctrls[1].text.trim();
    if (validateProviderSetupFields(l10n: l10n, baseUrl: url) case (
      final idx,
      final msg,
    )) {
      _failField(msg, idx);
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
      localHost: displayServerHost(url),
      action: () async {
        final create = verify
            ? widget
                  .controller
                  .providerCatalogController
                  .verifyAndCreateCustomProvider
            : widget.controller.providerCatalogController.createProvider;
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
  }) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(labelKey);
    return bistreColumn([
      InkText.label(label, color: theme.inkPrimary),
      QuillInput(
        key: Key(keyName),
        controller: _ctrls[i],
        focusNode: _focus[i],
        placeholder: ph,
        semanticsLabel: label,
        errorText: _fieldError?.$1 == i ? _fieldError!.$2 : null,
        obscureText: revealed == false,
        maxLines: 1,
        textDirection: TextDirection.ltr,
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
    ], spacing: BistreSpacing.s8);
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
      if (presets.isNotEmpty)
        buildQuickSetupPresetSelector(
          theme,
          l10n,
          presets: presets,
          activeSlug: active?.iconSlug,
          onSelected: _selectPreset,
        ),
      _field(
        1,
        'quick_setup_server_url_input',
        L10nKey.providerFieldBaseUrl,
        tr(L10nKey.providerSetupServerUrlPlaceholder),
      ),
      if (!isCustom)
        InkText.caption(
          tr(L10nKey.providerSetupModelsAutoHint),
          color: theme.inkMuted,
        )
      else ...[
        _field(
          2,
          'quick_setup_model_input',
          L10nKey.providerFieldModel,
          tr(L10nKey.providerFieldModelPlaceholder),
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
      ],
    ];
  }

  Widget _buildFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => bistreWrap(
    [
      bistreWrap(
        [
          EngravedButton(
            key: const Key('quick_setup_submit'),
            label: _saving
                ? l10n.t(L10nKey.providerSetupVerifying)
                : l10n.t(L10nKey.providerSetupCta),
            primary: true,
            onPressed: _saving ? null : () => unawaited(_submit()),
          ).constrain(minWidth: 148),
          if (_verificationFailed)
            buildQuickSetupFooterLink(
              theme,
              const Key('quick_setup_save_anyway'),
              l10n.t(L10nKey.providerSetupSaveWithoutVerifying),
              _saving ? null : () => unawaited(_submit(verify: false)),
            ),
        ],
        spacing: BistreSpacing.s12,
        runSpacing: BistreSpacing.s8,
        center: true,
      ),
      buildQuickSetupFooterLink(
        theme,
        const Key('quick_setup_open_settings'),
        l10n.t(L10nKey.providerSetupFullSettings),
        widget.onOpenProviders,
        showChevron: true,
      ),
    ],
    spacing: BistreSpacing.s16,
    runSpacing: BistreSpacing.s12,
    alignment: WrapAlignment.spaceBetween,
    center: true,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final starters = _starterProviders();
    final selected = _resolveSelected(starters);
    final isPhone = isPhoneWidth(context);
    final hPad = isPhone ? BistreSpacing.s16 : 28.0;
    final bodyPad = BistreSpacing.steb(
      hPad,
      isPhone ? 20 : 26,
      hPad,
      isPhone ? 20 : 24,
    );
    final reduce = widget.controller.reduceMotionOverride;
    final topHighlight = theme.reducedEffects
        ? null
        : (theme.isDark
              ? theme.inkPrimary.withValues(alpha: 0.11)
              : theme.onAccentWax.withValues(alpha: 0.92));
    final heroHalo = theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgCanvas,
          );
    final dockMatFill = theme.reducedEffects
        ? theme.bgCanvas
        : BistreHsv.blendOver(
            theme.bgSurface.withValues(alpha: theme.isDark ? 0.85 : 0.92),
            theme.bgCanvas,
          );

    return bistreColumn([
      // Tier 1: Architectural Studio Hero directly on the warm folio desk.
      FolioFadeSlide(
        beginOffset: const Offset(0, 0.05),
        fade: true,
        duration: BistreMotion.arriving,
        reduceMotionOverride: reduce,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            bistrePanel(
              heroHalo,
              radius: const BorderRadius.all(Radius.circular(21)),
              border: theme.reducedEffects
                  ? theme.borderControl
                  : theme.accentWax.withValues(
                      alpha: theme.isDark ? 0.22 : 0.14,
                    ),
              padding: const EdgeInsetsDirectional.all(5),
              child: bistrePanel(
                theme.bgElevated,
                radius: const BorderRadius.all(Radius.circular(16)),
                border: theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline,
                boxShadow: folioFloatingShadows(theme),
                padding: const EdgeInsetsDirectional.all(13),
                child: EngravedIcon(
                  assetPath: 'assets/icons/bistre_icon.vec',
                  semanticsLabel: l10n.t(L10nKey.appTitle),
                  size: 32,
                ),
              ),
            ),
            const SizedBox(height: 18),
            InkText(
              l10n.t(L10nKey.providerSetupTitle),
              role: isPhone ? InkTextRole.titleLarge : InkTextRole.displayHero,
              textAlign: TextAlign.center,
              isHeader: true,
            ),
            const SizedBox(height: 10),
            bistrePanel(
              theme.reducedEffects
                  ? theme.bgSurface
                  : theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.65 : 0.8,
                    ),
              radius: BistreRadius.full,
              border: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
              padding: BistreSpacing.xy(14, 6),
              child: bistreRow([
                BistreUiIcon.shield.glyph(13, theme.accentBrass),
                InkText.caption(
                  l10n.t(L10nKey.providerSetupBody),
                  color: theme.inkSecondary,
                  textAlign: TextAlign.center,
                ).flexible,
              ], spacing: BistreSpacing.s8),
            ).constrain(maxWidth: 460),
          ],
        ),
      ).centered,
      SizedBox(height: isPhone ? 18 : 26),
      // Tier 2: Warm Folio-Framed Sculpted Setup Dock.
      FolioFadeSlide(
        beginOffset: const Offset(0, 0.04),
        fade: true,
        duration: BistreMotion.arriving,
        delay: const Duration(milliseconds: 55),
        reduceMotionOverride: reduce,
        child: bistrePanel(
          dockMatFill,
          radius: const BorderRadius.all(Radius.circular(25)),
          border: theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline,
          padding: EdgeInsetsDirectional.all(isPhone ? 4 : 6),
          child: FolioSurface(
            key: const Key('quick_setup_card_surface'),
            tone: FolioTone.elevated,
            customBorderRadius: const BorderRadius.all(Radius.circular(20)),
            boxShadow: folioCardShadows(theme),
            padding: EdgeInsetsDirectional.zero,
            child: ClipRRect(
              borderRadius: const BorderRadius.all(Radius.circular(19)),
              child: Stack(
                children: [
                  bodyPad.pad(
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
                      const SizedBox(height: 16),
                      ..._buildFields(theme, l10n, selected),
                      if (_errorMessage != null) ...[
                        const SizedBox(height: 10),
                        buildQuickSetupErrorBanner(theme, _errorMessage),
                      ],
                      const SizedBox(height: 22),
                      FolioFadeSlide(
                        beginOffset: const Offset(0, 0.04),
                        fade: true,
                        duration: BistreMotion.arriving,
                        delay: const Duration(milliseconds: 100),
                        reduceMotionOverride: reduce,
                        child: _buildFooter(theme, l10n),
                      ),
                    ]),
                  ),
                  if (!theme.reducedEffects)
                    PositionedDirectional(
                      top: 0,
                      start: 0,
                      end: 0,
                      child: IgnorePointer(
                        child: Center(
                          child: SizedBox(
                            width: 52,
                            height: 2.5,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: theme.accentBrass.withValues(
                                  alpha: theme.isDark ? 0.55 : 0.45,
                                ),
                                borderRadius: const BorderRadius.vertical(
                                  bottom: Radius.circular(4),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (topHighlight != null)
                    PositionedDirectional(
                      start: 22,
                      end: 22,
                      top: 0,
                      height: 1,
                      child: IgnorePointer(
                        child: ColoredBox(color: topHighlight),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ).constrain(maxWidth: 512).centered,
      ),
    ]);
  }
}
