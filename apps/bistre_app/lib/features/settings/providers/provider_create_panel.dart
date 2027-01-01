import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/bistre_searchable_ledger.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_rows.dart';
import 'provider_verify_helper.dart';

/// Builds the searchable preset picker backed by core's canonical FFI catalog.
Widget buildProviderPresetPicker(
  BistreLocalizationController l10n,
  List<EngineProviderPreset> presets, {
  required String selectedDialect,
  required String selectedIconSlug,
  required ValueChanged<EngineProviderPreset> onSelected,
}) => BistreSearchableLedger<EngineProviderPreset>(
  items: presets,
  maxHeight: 210,
  searchFieldKey: const ValueKey('provider_preset_search'),
  searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchPresets),
  labelOf: (tpl) => tpl.name,
  searchFieldsOf: (tpl) => <String>[tpl.name, tpl.dialect, tpl.iconSlug],
  leadingOf: (tpl, _) => LabIcon(iconSlug: tpl.iconSlug, size: 18),
  isSelected: (tpl) =>
      selectedIconSlug == tpl.iconSlug && selectedDialect == tpl.dialect,
  onSelected: onSelected,
);

/// Shared icon selector row for both creating and editing providers.
class ProviderIconRow extends StatelessWidget {
  const ProviderIconRow({
    super.key,
    required this.searchFieldKey,
    required this.iconSlug,
    required this.open,
    required this.onToggle,
    required this.onSelected,
    this.customIconPath = '',
    this.dialect = '',
    this.providerName = '',
    this.maxHeight = 220,
    this.reduceMotionOverride = false,
    this.onUploadCustom,
    this.onClearCustom,
  });

  final Key searchFieldKey;
  final String iconSlug, customIconPath, dialect, providerName;
  final bool open, reduceMotionOverride;
  final double maxHeight;
  final VoidCallback onToggle;
  final ValueChanged<LabIconEntry> onSelected;
  final VoidCallback? onUploadCustom, onClearCustom;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    Widget buildPicker() {
      final picker = BistreSearchableLedger<LabIconEntry>(
        searchFieldKey: searchFieldKey,
        items: LabIconCatalog.all,
        maxHeight: maxHeight,
        searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchIcons),
        labelOf: (e) => e.displayName,
        searchFieldsOf: (e) => <String>[e.displayName, e.slug],
        leadingOf: (e, _) => LabIcon(iconSlug: e.slug, size: 18),
        isSelected: (e) => customIconPath.isEmpty && iconSlug == e.slug,
        onSelected: onSelected,
      );
      if (onUploadCustom == null) return picker;
      return bistreColumn([
        bistreWrap(
          [
            EngravedButton(
              label: l10n.t(L10nKey.providerIconCustomUpload),
              compact: true,
              onPressed: onUploadCustom,
            ),
            if (customIconPath.isNotEmpty && onClearCustom != null)
              EngravedButton(
                label: l10n.t(L10nKey.providerIconClearCustom),
                compact: true,
                onPressed: onClearCustom,
              ),
          ],
          spacing: 6,
          center: true,
        ),
        picker,
      ], spacing: BistreSpacing.s8);
    }

    return BistreSettingRow(
      label: l10n.t(L10nKey.providerIconLabel),
      trailing: EngravedButton(
        label: l10n.t(L10nKey.providerIconChange),
        expanded: open,
        compact: true,
        leading: LabIcon(
          iconSlug: iconSlug,
          customIconPath: customIconPath,
          dialect: dialect,
          providerName: providerName,
          size: 15,
        ),
        trailing: VSyncDisclosureChevron(
          open: open,
          vertical: true,
          color: theme.inkMuted,
          reduceMotionOverride: reduceMotionOverride,
        ),
        onPressed: onToggle,
      ),
      bottomSpacing: open ? BistreSpacing.s12 : 0,
      bottom: DisclosureReveal(
        open: open,
        reduceMotionOverride: reduceMotionOverride,
        childBuilder: (_) => buildPicker(),
      ),
    );
  }
}

/// The add-a-provider panel of the Providers page.
class ProviderCreatePanel extends StatefulWidget {
  const ProviderCreatePanel({
    super.key,
    required this.controller,
    required this.initialPreset,
    required this.onCreated,
    required this.onCancel,
  });

  final FolioController controller;
  final EngineProviderPreset? initialPreset;
  final ValueChanged<EngineProvider> onCreated;
  final VoidCallback onCancel;

  @override
  State<ProviderCreatePanel> createState() => _ProviderCreatePanelState();
}

class _ProviderCreatePanelState extends State<ProviderCreatePanel> {
  final _fields = SettingsTextFields(4);
  String _dialect = 'custom_openai', _iconSlug = 'openai';
  bool _iconPickerOpen = false;
  bool _saving = false, _verificationFailed = false;
  (int, String)? _fieldError;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _applyPreset(widget.initialPreset);
  }

  @override
  void didUpdateWidget(covariant ProviderCreatePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialPreset case final tpl?
        when tpl != oldWidget.initialPreset) {
      _applyPreset(tpl);
    }
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  void _clearErrors() {
    _fieldError = _errorMessage = null;
    _verificationFailed = false;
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

  void _applyPreset(EngineProviderPreset? tpl) {
    final preset =
        tpl ?? widget.controller.gateway.providerPresets().firstOrNull;
    final c = _fields.ctrls;
    c[0].text = preset?.name ?? '';
    _dialect = preset?.dialect ?? 'custom_openai';
    final presetUrl = preset?.defaultBaseUrl ?? '';
    c[1].text = presetUrl.isNotEmpty
        ? presetUrl
        : (widget.controller.providerCatalogController
                  .dialectDescriptor(_dialect)
                  ?.defaultBaseUrl ??
              '');
    c[2].clear();
    _iconSlug = preset?.iconSlug ?? 'server';
    c[3].clear();
    _clearErrors();
  }

  Future<void> _submit({bool verify = true}) async {
    if (_saving) return;
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final name = _fields.ctrls[0].text.trim();
    final baseUrl = _fields.ctrls[1].text.trim();
    if (validateProviderSetupFields(
          l10n: l10n,
          name: name,
          baseUrl: baseUrl,
          requireName: true,
        )
        case (final idx, final msg)) {
      setState(() {
        _fieldError = (idx, msg);
        _errorMessage = null;
        _verificationFailed = false;
      });
      focusProviderField(_fields.focus, idx);
      return;
    }
    setState(() {
      _saving = true;
      _fieldError = _errorMessage = null;
    });
    final catalog = ctrl.providerCatalogController;
    final create = verify
        ? catalog.verifyAndCreateCustomProvider
        : catalog.createProvider;
    final created = await create(
      name: name,
      dialect: _dialect,
      baseUrl: baseUrl,
      defaultModel: _fields.ctrls[2].text.trim(),
      iconSlug: _iconSlug,
      apiKey: _fields.ctrls[3].text.trim(),
    );
    if (!mounted) return;
    if (created != null) {
      setState(() {
        _saving = false;
        _clearErrors();
      });
      widget.onCreated(created);
      return;
    }
    setState(() {
      _saving = false;
      _verificationFailed = verify;
      _errorMessage = resolveProviderVerifyError(
        l10n,
        ctrl.session.lastDiagnosticKey,
        verify: verify,
        providerName: name,
        serverHost: displayServerHost(baseUrl),
      );
    });
  }

  Widget _field(
    BistreLocalizationController l10n,
    int i,
    L10nKey l,
    L10nKey p, {
    L10nKey? d,
    bool obs = false,
  }) => SettingsInputRow(
    label: l10n.t(l),
    description: d == null ? null : l10n.t(d),
    controller: _fields.ctrls[i],
    focusNode: _fields.focus[i],
    placeholder: l10n.t(p),
    errorText: _fieldError?.$1 == i ? _fieldError!.$2 : null,
    obscureText: obs,
    submitOnEnter: true,
    technical: i > 0,
    onChanged: (_) => _clearFieldError(i),
    onSubmitted: () => unawaited(_submit()),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    return bistreColumn([
      SettingsPageHeader(title: l10n.t(L10nKey.providerAddTitle)),
      const SizedBox(height: BistreSpacing.s16),
      buildProviderPresetPicker(
        l10n,
        ctrl.gateway.providerPresets(),
        selectedDialect: _dialect,
        selectedIconSlug: _iconSlug,
        onSelected: (tpl) => setState(() => _applyPreset(tpl)),
      ),
      const SizedBox(height: BistreSpacing.s16),
      BistreSettingsSection(
        children: [
          ProviderIconRow(
            searchFieldKey: const ValueKey('provider_create_icon_search'),
            iconSlug: _iconSlug,
            open: _iconPickerOpen,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onToggle: () => setState(() => _iconPickerOpen = !_iconPickerOpen),
            onSelected: (e) => setState(() {
              _iconSlug = e.slug;
              _iconPickerOpen = false;
            }),
          ),
          _field(
            l10n,
            0,
            L10nKey.providerFieldName,
            L10nKey.providerFieldNamePlaceholder,
          ),
          settingsDropdownRow(
            dropdownKey: const ValueKey('provider_add_format_dropdown'),
            label: l10n.t(L10nKey.settingsProviderApiFormat),
            selected: _dialect,
            searchable: true,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onSelected: (v) => setState(() => _dialect = v),
            options: settingsDropdownOptions(l10n, const [
              ('openai', L10nKey.providerDialectOpenai),
              ('google_gemini', L10nKey.providerDialectGemini),
              ('anthropic', L10nKey.providerDialectAnthropic),
              ('custom_openai', L10nKey.providerDialectCustom),
            ]),
          ),
          _field(
            l10n,
            1,
            L10nKey.providerFieldBaseUrl,
            L10nKey.placeholderServerUrl,
          ),
          _field(
            l10n,
            2,
            L10nKey.providerFieldModel,
            L10nKey.providerFieldModelPlaceholder,
          ),
          _field(
            l10n,
            3,
            L10nKey.providerFieldApiKey,
            L10nKey.providerFieldApiKeyPlaceholder,
            d: L10nKey.providerVaultNote,
            obs: true,
          ),
          BistreSpacing.xy(BistreSpacing.s4, 14).pad(
            bistreColumn([
              if (_errorMessage case final err?) ...[
                SettingsNoticeBox(
                  key: const Key('provider_create_error_banner'),
                  message: err,
                  isError: true,
                ),
                const SizedBox(height: BistreSpacing.s12),
              ],
              bistreWrap(
                [
                  EngravedButton(
                    key: const Key('provider_create_submit'),
                    label: _saving
                        ? l10n.t(L10nKey.providerSetupVerifying)
                        : l10n.t(L10nKey.providerAddButton),
                    primary: true,
                    onPressed: _saving ? null : () => unawaited(_submit()),
                  ),
                  if (_verificationFailed)
                    EngravedButton(
                      key: const Key('provider_create_save_anyway'),
                      label: l10n.t(L10nKey.providerSetupSaveWithoutVerifying),
                      onPressed: _saving
                          ? null
                          : () => unawaited(_submit(verify: false)),
                    ),
                  if (ctrl.providers.isNotEmpty)
                    EngravedButton(
                      label: l10n.t(L10nKey.threadCancel),
                      onPressed: _saving ? null : widget.onCancel,
                    ),
                ],
                spacing: 10,
                runSpacing: 8,
                center: true,
              ),
            ]),
          ),
        ],
      ),
    ]);
  }
}
