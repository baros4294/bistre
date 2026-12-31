import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_helpers.dart'
    show SettingsTextFields, settingsScrollPage;
import '../shared/settings_rows.dart';
import 'default_model_slot_row.dart';
import 'local_stt_settings_section.dart';
import 'model_picker_field.dart';

/// Default Models settings tab: global provider, model, thinking defaults,
/// conversation history limit, chat titles, translation, speech, and offline STT.
class DefaultModelsSettingsView extends StatefulWidget {
  const DefaultModelsSettingsView({super.key, required this.controller});

  final FolioController controller;

  @override
  State<DefaultModelsSettingsView> createState() =>
      _DefaultModelsSettingsViewState();
}

enum _DmSlot {
  globalModel,
  titleModel,
  titlePrompt,
  transModel,
  transLang,
  speechModel,
  sttModel,
}

class _DefaultModelsSettingsViewState extends State<DefaultModelsSettingsView> {
  final ScrollController _scrollCtrl = ScrollController();
  final SettingsTextFields _fields = SettingsTextFields(_DmSlot.values.length);
  bool _deactivating = false;

  TextEditingController _ctrl(_DmSlot slot) => _fields.ctrl(slot);
  FocusNode _node(_DmSlot slot) => _fields.node(slot);

  @override
  void initState() {
    super.initState();
    _syncFromController(force: true);
    _clearPendingSection();
    _node(_DmSlot.titlePrompt).addListener(_onTitlePromptFocusChanged);
    _node(_DmSlot.transLang).addListener(_onTransLangFocusChanged);
  }

  @override
  void activate() {
    super.activate();
    _deactivating = false;
  }

  @override
  void deactivate() {
    _deactivating = true;
    _flushPendingEdits();
    super.deactivate();
  }

  @override
  void didUpdateWidget(covariant DefaultModelsSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncFromController();
    _clearPendingSection();
  }

  void _clearPendingSection() {
    if (widget.controller.pendingSettingsSectionKey != 'default_models') return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          widget.controller.pendingSettingsSectionKey == 'default_models') {
        widget.controller.clearPendingSettingsSectionKey();
      }
    });
  }

  void _syncFromController({bool force = false}) {
    final dm = widget.controller.modelCatalogController.defaultModels;
    final desired = <String>[
      dm.globalModelId.isNotEmpty
          ? dm.globalModelId
          : widget.controller.activeModelId,
      dm.titleModelId,
      dm.titlePromptTemplate.isEmpty
          ? widget.controller.threadController.builtInTitlePrompt
          : dm.titlePromptTemplate,
      dm.translationModelId,
      dm.translationTargetLanguage,
      dm.speechModelId,
      dm.sttModelId,
    ];
    for (var i = 0; i < desired.length; i++) {
      final ctrl = _fields.ctrls[i];
      if (!force && (_fields.focus[i].hasFocus || isImeComposing(ctrl.value))) {
        continue;
      }
      if (ctrl.text != desired[i]) ctrl.text = desired[i];
    }
  }

  /// The typed title prompt, or empty when it matches the built-in default so
  /// core keeps using its current built-in prompt.
  String _ownTitlePrompt() {
    final text = _ctrl(_DmSlot.titlePrompt).text.trim();
    return text == widget.controller.threadController.builtInTitlePrompt
        ? ''
        : text;
  }

  void _onTitlePromptFocusChanged() {
    if (mounted && !_deactivating && !_node(_DmSlot.titlePrompt).hasFocus) {
      _commitTitlePrompt();
    }
  }

  void _onTransLangFocusChanged() {
    if (mounted && !_deactivating && !_node(_DmSlot.transLang).hasFocus) {
      _commitTransLang();
    }
  }

  void _commitTitlePrompt() {
    final ctrl = _ctrl(_DmSlot.titlePrompt);
    if (isImeComposing(ctrl.value)) return;
    final dm = widget.controller.modelCatalogController.defaultModels;
    final nextPrompt = _ownTitlePrompt();
    if (nextPrompt == dm.titlePromptTemplate) return;
    _patch(dm.copyWith(titlePromptTemplate: nextPrompt));
  }

  void _commitTransLang() {
    final ctrl = _ctrl(_DmSlot.transLang);
    if (isImeComposing(ctrl.value)) return;
    final dm = widget.controller.modelCatalogController.defaultModels;
    final nextLang = ctrl.text.trim();
    if (nextLang == dm.translationTargetLanguage) return;
    _patch(dm.copyWith(translationTargetLanguage: nextLang));
  }

  void _flushPendingEdits() {
    final titleCtrl = _ctrl(_DmSlot.titlePrompt);
    final langCtrl = _ctrl(_DmSlot.transLang);
    final dm = widget.controller.modelCatalogController.defaultModels;
    final nextPrompt = isImeComposing(titleCtrl.value)
        ? dm.titlePromptTemplate
        : _ownTitlePrompt();
    final nextLang = isImeComposing(langCtrl.value)
        ? dm.translationTargetLanguage
        : langCtrl.text.trim();
    if (nextPrompt == dm.titlePromptTemplate &&
        nextLang == dm.translationTargetLanguage) {
      return;
    }
    final controller = widget.controller;
    scheduleMicrotask(() {
      if (controller.session.disposed) return;
      final latest = controller.modelCatalogController.defaultModels;
      unawaited(
        controller.modelCatalogController.saveDefaultModels(
          latest.copyWith(
            titlePromptTemplate: nextPrompt,
            translationTargetLanguage: nextLang,
          ),
        ),
      );
    });
  }

  @override
  void dispose() {
    _node(_DmSlot.titlePrompt).removeListener(_onTitlePromptFocusChanged);
    _node(_DmSlot.transLang).removeListener(_onTransLangFocusChanged);
    _scrollCtrl.dispose();
    _fields.dispose();
    super.dispose();
  }

  void _patch(DefaultModelsConfig next) => unawaited(
    widget.controller.modelCatalogController.saveDefaultModels(next),
  );

  void _patchLatest(
    DefaultModelsConfig Function(DefaultModelsConfig dm) update,
  ) {
    final controller = widget.controller;
    if (controller.session.disposed) return;
    _patch(update(controller.modelCatalogController.defaultModels));
  }

  Future<void> _warmProviderModels(String providerId) async {
    if (providerId.isEmpty) return;
    final ctrl = widget.controller;
    await ctrl.modelCatalogController.ensureCachedModelsLoaded(providerId);
    if (!mounted) return;
    if (ctrl.modelsForProvider(providerId).isEmpty &&
        ctrl.loadingModelsProviderId != providerId) {
      await ctrl.fetchModelsForProvider(providerId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final t = l10n.t;
    final ctrl = widget.controller;
    final dm = ctrl.modelCatalogController.defaultModels;
    final providers = ctrl.providers;
    final globalPid = dm.globalProviderId.isNotEmpty
        ? dm.globalProviderId
        : (ctrl.activeProvider?.id ?? '');
    final globalProvider = providers
        .where((p) => p.id == globalPid)
        .firstOrNull;
    final globalModel = dm.globalModelId.isNotEmpty
        ? dm.globalModelId
        : (globalProvider?.defaultModel ?? '');
    final inherited = globalModel.isEmpty
        ? null
        : globalProvider == null
        ? l10n.isolate(globalModel)
        : t(L10nKey.shellModelOnProvider, {
            'model': l10n.isolate(globalModel),
            'provider': l10n.isolate(globalProvider.name),
          });

    Widget followSlotRow({
      required bool followGlobal,
      required String providerId,
      required _DmSlot slot,
      required DefaultModelsConfig Function(DefaultModelsConfig dm, bool v)
      patchFollow,
      required DefaultModelsConfig Function(DefaultModelsConfig dm, String pid)
      patchProvider,
      required DefaultModelsConfig Function(DefaultModelsConfig dm, String mid)
      patchModel,
    }) => BistreSettingRow(
      label: t(L10nKey.settingsDefaultModelsFollowGlobal),
      description: followGlobal ? inherited : null,
      trailing: BistreSwitch(
        value: followGlobal,
        semanticsLabel: t(L10nKey.settingsDefaultModelsFollowGlobal),
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: (v) => _patchLatest((d) => patchFollow(d, v)),
      ),
      bottomSpacing: !followGlobal ? BistreSpacing.s12 : 0,
      bottom: DisclosureReveal(
        open: !followGlobal,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        childBuilder: (_) => buildDefaultModelSlotRow(
          l10n,
          controller: ctrl,
          selectedProviderId: providerId,
          modelCtrl: _ctrl(slot),
          modelFocus: _node(slot),
          onSelectProvider: (pid) => _patchLatest((d) => patchProvider(d, pid)),
          onSaveModel: () =>
              _patchLatest((d) => patchModel(d, _ctrl(slot).text.trim())),
        ),
      ),
    );

    Widget optionalSlotSection({
      String? anchorKey,
      required L10nKey titleKey,
      L10nKey? subtitleKey,
      required String dropdownId,
      required String providerId,
      required _DmSlot slot,
      required L10nKey noneKey,
      required DefaultModelsConfig Function(
        DefaultModelsConfig dm, {
        String? pid,
        String? mid,
      })
      patch,
    }) => BistreSettingsSection(
      anchorKey: anchorKey,
      title: t(titleKey),
      subtitle: subtitleKey == null ? null : t(subtitleKey),
      children: buildDefaultModelSlotRows(
        l10n,
        controller: ctrl,
        dropdownKey: ValueKey(dropdownId),
        selectedProviderId: providerId,
        modelCtrl: _ctrl(slot),
        modelFocus: _node(slot),
        noneLabel: t(noneKey),
        onSelectNone: () {
          _ctrl(slot).clear();
          _patchLatest((d) => patch(d, pid: '', mid: ''));
        },
        onSelectProvider: (pid) => _patchLatest((d) => patch(d, pid: pid)),
        onSaveModel: () =>
            _patchLatest((d) => patch(d, mid: _ctrl(slot).text.trim())),
      ),
    );

    return settingsScrollPage(
      context,
      controller: _scrollCtrl,
      child: bistreColumn([
        BistreSettingsSection(
          title: t(L10nKey.settingsDefaultModelsGlobalHeading),
          children: [
            providers.isEmpty
                ? BistreSettingRow(
                    anchorKey: 'providers.default_provider',
                    label: t(L10nKey.settingsAssistantsDefaultProvider),
                    clampedTrailing: true,
                  )
                : settingsDropdownRow<String>(
                    anchorKey: 'providers.default_provider',
                    dropdownKey: const ValueKey(
                      'default_models_global_provider_dropdown',
                    ),
                    label: t(L10nKey.settingsAssistantsDefaultProvider),
                    selected: globalPid.isNotEmpty
                        ? globalPid
                        : providers.first.id,
                    searchable: true,
                    formField: true,
                    controlWidth: kDefaultModelsControlWidth,
                    minMenuWidth: kDefaultModelsControlWidth,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    options: providerDropdownOptions(providers),
                    onSelected: (id) {
                      unawaited(_warmProviderModels(id));
                      _patchLatest((d) => d.copyWith(globalProviderId: id));
                    },
                  ),
            BistreSettingRow(
              anchorKey: 'providers.default_model',
              label: t(L10nKey.settingsAssistantsDefaultModel),
              clampedTrailing: true,
              maxTrailingWidth: kDefaultModelsControlWidth,
              trailing: ModelPickerField(
                controller: ctrl,
                providerId: globalPid,
                textController: _ctrl(_DmSlot.globalModel),
                focusNode: _node(_DmSlot.globalModel),
                formField: true,
                semanticsLabel: t(L10nKey.settingsAssistantsDefaultModel),
                placeholder: t(L10nKey.settingsAssistantsDefaultModel),
                onSelectedModel: (id) =>
                    _patchLatest((d) => d.copyWith(globalModelId: id)),
              ),
            ),
            SchemaSettingsSheet(
              controller: ctrl,
              sectionIds: const ['default_models.behavior'],
              wrapInSection: false,
              dropdownWidth: kDefaultModelsControlWidth,
              formFieldDropdowns: true,
            ),
            BistreSettingRow(
              anchorKey: 'providers.disabled_thinking_levels',
              label: t(L10nKey.settingsDefaultModelsThinkingLevelsHeading),
              bottom: ThinkingLevelsChecklist(controller: ctrl),
            ),
          ],
        ),
        BistreSettingsSection(
          title: t(L10nKey.settingsDefaultModelsContextHeading),
          children: [HistoryLimitRow(controller: ctrl)],
        ),
        BistreSettingsSection(
          title: t(L10nKey.settingsDefaultModelsTitleHeading),
          children: [
            followSlotRow(
              followGlobal: dm.titleFollowGlobal,
              providerId: dm.titleProviderId,
              slot: _DmSlot.titleModel,
              patchFollow: (d, v) => d.copyWith(titleFollowGlobal: v),
              patchProvider: (d, pid) => d.copyWith(titleProviderId: pid),
              patchModel: (d, mid) => d.copyWith(titleModelId: mid),
            ),
            SettingsInputRow(
              anchorKey: 'providers.title_prompt',
              label: t(L10nKey.settingsDefaultModelsTitlePrompt),
              controller: _ctrl(_DmSlot.titlePrompt),
              focusNode: _node(_DmSlot.titlePrompt),
              placeholder: t(L10nKey.settingsDefaultModelsTitlePrompt),
              maxLines: 3,
              technical: false,
              onSubmitted: _commitTitlePrompt,
              bottomExtra: EngravedButton(
                label: t(L10nKey.settingsAppearanceFontReset),
                compact: true,
                onPressed: () {
                  _ctrl(_DmSlot.titlePrompt).text =
                      widget.controller.threadController.builtInTitlePrompt;
                  _patchLatest((d) => d.copyWith(titlePromptTemplate: ''));
                },
              ).align(AlignmentDirectional.centerEnd),
            ),
          ],
        ),
        BistreSettingsSection(
          title: t(L10nKey.settingsDefaultModelsTranslationHeading),
          children: [
            followSlotRow(
              followGlobal: dm.translationFollowGlobal,
              providerId: dm.translationProviderId,
              slot: _DmSlot.transModel,
              patchFollow: (d, v) => d.copyWith(translationFollowGlobal: v),
              patchProvider: (d, pid) => d.copyWith(translationProviderId: pid),
              patchModel: (d, mid) => d.copyWith(translationModelId: mid),
            ),
            SettingsInputRow(
              anchorKey: 'providers.target_lang',
              label: t(L10nKey.settingsDefaultModelsTargetLang),
              controller: _ctrl(_DmSlot.transLang),
              focusNode: _node(_DmSlot.transLang),
              placeholder: t(L10nKey.settingsDefaultModelsTargetLang),
              technical: false,
              onSubmitted: _commitTransLang,
            ),
          ],
        ),
        optionalSlotSection(
          anchorKey: 'providers.speech',
          titleKey: L10nKey.settingsDefaultModelsSpeechHeading,
          dropdownId: 'default_models_speech_provider_dropdown',
          providerId: dm.speechProviderId,
          slot: _DmSlot.speechModel,
          noneKey: L10nKey.settingsDefaultModelsSystemVoice,
          patch: (d, {pid, mid}) =>
              d.copyWith(speechProviderId: pid, speechModelId: mid),
        ),
        optionalSlotSection(
          anchorKey: 'providers.stt',
          titleKey: L10nKey.settingsDefaultModelsSttHeading,
          dropdownId: 'default_models_stt_provider_dropdown',
          providerId: dm.sttProviderId,
          slot: _DmSlot.sttModel,
          noneKey: L10nKey.settingsDefaultModelsSttAuto,
          patch: (d, {pid, mid}) =>
              d.copyWith(sttProviderId: pid, sttModelId: mid),
        ),
        LocalSttSettingsSection(controller: ctrl),
      ], spacing: BistreSpacing.s24),
    );
  }
}
