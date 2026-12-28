import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/providers/provider_verify_helper.dart';
import '../settings/shared/settings_helpers.dart' show providerLabIcon;
import '../shell/controller/folio_controller.dart';
import 'onboarding_setup_parts.dart';

/// Architectural first-run onboarding and provider setup surface.
/// Uses an asymmetric editorial split on desktop (`>= 760 dp` and `< 1.5x` text scale)
/// and collapses cleanly into a full-width single-column surface on compact viewports.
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

  bool _hasEnteredCredentials(EngineProvider? selected) => selected != null
      ? _ctrls[0].text.trim().isNotEmpty
      : _ctrls[1].text.trim().isNotEmpty;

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

  void _onFieldChanged(int index) {
    final clearField = _fieldError?.$1 == index;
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
        onChanged: (_) => _onFieldChanged(i),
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
          reduceMotionOverride: widget.controller.reduceMotionOverride,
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
    BistreLocalizationController l10n, {
    required bool compact,
  }) => bistreWrap(
    [
      bistreWrap(
        [
          bistreRow([
            EngravedButton(
              key: const Key('quick_setup_submit'),
              label: _saving
                  ? l10n.t(L10nKey.providerSetupVerifying)
                  : l10n.t(L10nKey.providerSetupCta),
              primary: true,
              onPressed: _saving ? null : () => unawaited(_submit()),
            ).constrain(minWidth: 148),
            if (_saving)
              StreamingPulseDot(
                color: theme.accentBrass,
                reduceMotionOverride: widget.controller.reduceMotionOverride,
              ),
          ], spacing: BistreSpacing.s8),
          if (_verificationFailed)
            buildQuickSetupFooterLink(
              theme,
              const Key('quick_setup_save_anyway'),
              l10n.t(L10nKey.providerSetupSaveWithoutVerifying),
              _saving ? null : () => unawaited(_submit(verify: false)),
              flushStart: compact,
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
        flushStart: compact,
        flushEnd: !compact,
      ),
    ],
    spacing: BistreSpacing.s16,
    runSpacing: BistreSpacing.s12,
    alignment: WrapAlignment.spaceBetween,
    center: true,
  );

  Widget _buildBrandHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool compact,
  }) => bistreColumn([
    bistreRow([
      EngravedIcon(
        assetPath: 'assets/icons/bistre_icon.vec',
        semanticsLabel: l10n.t(L10nKey.appTitle),
        size: compact ? 24 : 28,
      ),
      InkText.label(l10n.t(L10nKey.appTitle), color: theme.inkSecondary),
    ], spacing: 10),
    SizedBox(height: compact ? 12 : 16),
    InkText(
      l10n.t(L10nKey.providerSetupTitle),
      role: compact ? InkTextRole.titleLarge : InkTextRole.displayHero,
      isHeader: true,
    ),
    const SizedBox(height: 8),
    bistreRow([
      BistreUiIcon.shield.glyph(
        13,
        BistreAccentOption.readableInk(
          theme.accentBrass,
          <Color>[theme.bgSurface],
          theme.inkPrimary,
          minRatio: theme.reducedEffects ? 7.0 : 4.5,
        ),
      ),
      InkText.caption(
        l10n.t(L10nKey.providerSetupBody),
        color: theme.inkSecondary,
      ).flexible,
    ], spacing: 6),
  ], start: true);

  Widget _buildActiveProviderHeading(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineProvider? selected,
    bool reduce,
  ) {
    final title = selected?.name ?? l10n.t(L10nKey.providerSetupLocalOption);
    final icon = selected != null
        ? providerLabIcon(selected, size: 20)
        : BistreUiIcon.server.glyph(18, theme.inkSecondary);
    final hasCreds = _hasEnteredCredentials(selected);
    final hasErr = _errorMessage != null || _fieldError != null;
    final minRatio = theme.reducedEffects ? 7.0 : 4.5;
    Color readable(Color c) => BistreAccentOption.readableInk(
      c,
      <Color>[theme.bgElevated],
      theme.inkPrimary,
      minRatio: minRatio,
    );
    final hostTag = selected == null && _ctrls[1].text.trim().isNotEmpty
        ? displayServerHost(_ctrls[1].text.trim())
        : null;

    Widget? indicator;
    if (_saving) {
      indicator = StreamingPulseDot(
        color: readable(theme.accentBrass),
        reduceMotionOverride: reduce,
      );
    } else if (hasErr) {
      indicator = BistreStatusMark(
        shape: BistreStatusShape.cross,
        color: readable(theme.statusErr),
        innerColor: theme.onAccentWax,
        size: 12,
      );
    } else if (hasCreds) {
      indicator = BistreStatusMark(
        shape: BistreStatusShape.filledCheck,
        color: readable(theme.statusOk),
        innerColor: theme.onAccentWax,
        size: 12,
      );
    }

    return Builder(
      builder: (context) {
        final iconSlot = 22.0 * iconScaleOf(context);
        return bistreRow(
          [
            SizedBox(
              width: iconSlot,
              height: iconSlot,
              child: Center(child: icon),
            ),
            InkText(
              title,
              role: InkTextRole.titleMedium,
              color: theme.inkPrimary,
              singleLine: true,
            ).exp,
            if (hostTag != null && hostTag.isNotEmpty)
              Directionality(
                textDirection: TextDirection.ltr,
                child: InkText(
                  hostTag,
                  key: const Key('onboarding_active_host_tag'),
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkMuted,
                  tabularFigures: true,
                  singleLine: true,
                ),
              ),
            ?indicator,
          ],
          spacing: 10,
          max: true,
        );
      },
    );
  }

  Widget _buildCredentialPane(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required List<EngineProvider> starters,
    required EngineProvider? selected,
    required bool compact,
    required bool reduce,
    required Color border,
  }) {
    final fieldsBody = bistreColumn([
      if (compact) ...[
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
      ],
      RepaintBoundary(
        child: FolioSwitchTransition(
          transitionKey: selected?.id ?? '$_kCustomId:$_selectedPresetSlug',
          beginOffset: const Offset(0, 0.02),
          beginOpacity: 0.15,
          duration: BistreMotion.arriving,
          reduceMotionOverride: reduce,
          child: bistreColumn(
            _buildFields(theme, l10n, selected),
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
                child: buildQuickSetupErrorBanner(theme, _errorMessage),
              ),
      ),
    ]);

    if (compact) {
      return BistreSpacing.steb(16, 18, 16, 18).pad(
        bistreColumn([
          fieldsBody,
          const SizedBox(height: 20),
          _buildFooter(theme, l10n, compact: true),
        ]),
      );
    }

    return Column(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: border, width: 1)),
              ),
              child: bistreColumn([
                BistreSpacing.steb(28, 22, 28, 18).pad(
                  FolioSwitchTransition(
                    transitionKey: selected?.id ?? _kCustomId,
                    beginOffset: const Offset(0, 0.03),
                    beginOpacity: 0.2,
                    duration: BistreMotion.micro,
                    reduceMotionOverride: reduce,
                    child: _buildActiveProviderHeading(
                      theme,
                      l10n,
                      selected,
                      reduce,
                    ),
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
            BistreSpacing.steb(28, 22, 28, 24).pad(fieldsBody),
          ],
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: border, width: 1)),
          ),
          child: BistreSpacing.steb(
            28,
            16,
            28,
            18,
          ).pad(_buildFooter(theme, l10n, compact: false)),
        ),
      ],
    );
  }

  Widget _buildDesktopSplit(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required List<EngineProvider> starters,
    required EngineProvider? selected,
    required bool hasCreds,
    required bool hasErr,
    required bool reduce,
    required Color border,
  }) => RepaintBoundary(
    child: bistrePanel(
      theme.bgElevated,
      key: const Key('quick_setup_card_surface'),
      radius: BistreRadius.sheet,
      border: border,
      child: ClipRRect(
        borderRadius: BistreRadius.sheet,
        child: IntrinsicHeight(
          child: Row(
            key: const Key('onboarding_split_layout'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                flex: 40,
                child: FolioFadeSlide(
                  beginOffset: const Offset(-0.02, 0),
                  fade: true,
                  duration: BistreMotion.arriving,
                  reduceMotionOverride: reduce,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: theme.bgSurface,
                      border: BorderDirectional(
                        end: BorderSide(color: border, width: 1),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        BistreSpacing.steb(24, 24, 24, 18).pad(
                          bistreColumn([
                            _buildBrandHeader(theme, l10n, compact: false),
                            const SizedBox(height: 18),
                            OnboardingProgressRail(
                              hasCredentials: hasCreds,
                              verifying: _saving,
                              hasError: hasErr,
                              reduceMotionOverride: reduce,
                            ),
                          ]),
                        ),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(color: border, width: 1),
                            ),
                          ),
                          child: OnboardingProviderRoster(
                            starters: starters,
                            selectedId: selected?.id ?? _kCustomId,
                            customId: _kCustomId,
                            reduceMotionOverride: reduce,
                            onSelected: _selectOption,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                flex: 60,
                child: FolioFadeSlide(
                  beginOffset: const Offset(0.02, 0),
                  fade: true,
                  duration: BistreMotion.arriving,
                  delay: const Duration(milliseconds: 45),
                  reduceMotionOverride: reduce,
                  child: _buildCredentialPane(
                    theme,
                    l10n,
                    starters: starters,
                    selected: selected,
                    compact: false,
                    reduce: reduce,
                    border: border,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final starters = _starterProviders();
    final selected = _resolveSelected(starters);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    final hasCreds = _hasEnteredCredentials(selected);
    final hasErr = _errorMessage != null || _fieldError != null;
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
            if (constraints.maxWidth >= 760 && textScaleOf(context) < 1.5) {
              return _buildDesktopSplit(
                theme,
                l10n,
                starters: starters,
                selected: selected,
                hasCreds: hasCreds,
                hasErr: hasErr,
                reduce: reduce,
                border: border,
              );
            }
            return RepaintBoundary(
              child: FolioFadeSlide(
                beginOffset: const Offset(0, 0.03),
                fade: true,
                duration: BistreMotion.arriving,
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
                          border: Border(
                            bottom: BorderSide(color: border, width: 1),
                          ),
                        ),
                        child: BistreSpacing.steb(16, 18, 16, 16).pad(
                          bistreColumn([
                            _buildBrandHeader(theme, l10n, compact: true),
                            const SizedBox(height: 14),
                            OnboardingProgressRail(
                              hasCredentials: hasCreds,
                              verifying: _saving,
                              hasError: hasErr,
                              reduceMotionOverride: reduce,
                              compact: true,
                            ),
                          ]),
                        ),
                      ),
                      _buildCredentialPane(
                        theme,
                        l10n,
                        starters: starters,
                        selected: selected,
                        compact: true,
                        reduce: reduce,
                        border: border,
                      ),
                    ]),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
