import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_rows.dart';
import 'provider_model_config_row.dart' show ProviderFieldRow;

/// Providers > Per-Model Settings sub-page:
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
    this.onAutoSaveOverride,
    this.configLoaded = true,
  });

  final FolioController controller;
  final EngineProvider provider;
  final String modelId;
  final ModelConfigOverride config;
  final VoidCallback onBack;
  final ValueChanged<ModelConfigOverride> onSaveOverride;
  final void Function(ModelConfigOverride override, {bool fromDeactivate})?
  onAutoSaveOverride;
  final bool configLoaded;

  @override
  State<ProviderModelConfigSubpage> createState() =>
      _ProviderModelConfigSubpageState();
}

class _ProviderModelConfigSubpageState extends State<ProviderModelConfigSubpage>
    with SettingsDraftLifecycleMixin<ProviderModelConfigSubpage> {
  static const List<L10nKey> _priceLabels = [
    L10nKey.settingsModelPriceInput,
    L10nKey.settingsModelPriceOutput,
    L10nKey.settingsModelPriceReused,
    L10nKey.settingsModelPriceSaved,
    L10nKey.settingsModelPriceSavedLong,
    L10nKey.settingsModelPriceReasoning,
  ];
  static const List<(String, L10nKey)> _outputKinds = [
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

  static const int _fieldCount = 8;
  final SettingsTextFields _fields = SettingsTextFields(_fieldCount);
  final List<L10nKey?> _errors = List<L10nKey?>.filled(_fieldCount, null);
  String _outputKind = '';
  EngineModelCatalogInfo? _catalogInfo;
  bool _fillingCatalog = false;
  int _lookupEpoch = 0;

  List<TextEditingController> get _ctrls => _fields.ctrls;
  List<FocusNode> get _focus => _fields.focus;

  @override
  Iterable<TextEditingController> get draftControllers => _ctrls;

  @override
  Iterable<FocusNode> get draftFocusNodes => _focus;

  void _clearAllErrors() => _errors.fillRange(0, _errors.length, null);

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
    clearDraftDirty();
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
        (canSyncDraftFromExternal && oldWidget.config != widget.config)) {
      _syncFromConfig();
    } else if (_catalogInfo == null) {
      _catalogInfo = _cachedCatalogInfo();
    }
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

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
      if ((info.contextWindow ?? 0) > 0)
        _ctrls[0].text = '${info.contextWindow}';
      if ((info.maxOutputTokens ?? 0) > 0) {
        _ctrls[1].text = '${info.maxOutputTokens}';
      }
      if (detectedKind.isNotEmpty) _outputKind = detectedKind;
      for (var i = 0; i < micros.length; i++) {
        if (micros[i] case final m?) {
          _ctrls[i + 2].text = formatMicrosUsd(
            m,
            exact: true,
            includeSymbol: false,
          );
        }
      }
      _catalogInfo = info;
      markDraftDirty();
      _clearAllErrors();
    });
  }

  (ModelConfigOverride?, List<L10nKey?>) _validateOverride() {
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
    if (errs.any((e) => e != null)) return (null, errs);
    return (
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
      errs,
    );
  }

  @override
  void onCommitDraft({required bool fromDeactivate}) {
    if (!isDraftDirty || !widget.configLoaded) return;
    final (override, errs) = _validateOverride();
    if (override == null) {
      if (!fromDeactivate && mounted) setState(() => _errors.setAll(0, errs));
      return;
    }
    clearDraftDirty();
    if (!fromDeactivate && mounted && _errors.any((e) => e != null)) {
      setState(_clearAllErrors);
    }
    if (widget.onAutoSaveOverride case final autoSave?) {
      autoSave(override, fromDeactivate: fromDeactivate);
    } else {
      widget.onSaveOverride(override);
    }
  }

  void _save() {
    if (!widget.configLoaded) return;
    final (override, errs) = _validateOverride();
    final firstBad = errs.indexWhere((e) => e != null);
    if (override == null) {
      setState(() => _errors.setAll(0, errs));
      _focus[firstBad].requestFocus();
      return;
    }
    clearDraftDirty();
    if (_errors.any((e) => e != null)) setState(_clearAllErrors);
    widget.onSaveOverride(override);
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
      markDraftDirty();
      if (_errors[i] != null) setState(() => _errors[i] = null);
    },
    onSubmitted: _save,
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
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onSelected: (v) => setState(() {
              markDraftDirty();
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
