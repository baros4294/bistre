import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_helpers.dart'
    show SettingsTextFields, settingsScrollPage;
import '../shared/settings_rows.dart';
import 'default_model_slot_row.dart';
import 'model_picker_field.dart';

/// Dedicated Default Models settings tab:
/// - Global default provider & model
/// - Title generation model (default: Follow global choice) + editable prompt template
/// - Summary / Shorten conversation model (default: Follow global choice) + auto-shorten point
/// - Translation model (default: Follow global choice) + target language
/// - Read aloud model, then what paid requests were for over the last 30 days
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
  summaryModel,
  transModel,
  transLang,
  speechModel,
  sttModel,
}

class _DefaultModelsSettingsViewState extends State<DefaultModelsSettingsView> {
  final SettingsTextFields _fields = SettingsTextFields(_DmSlot.values.length);

  TextEditingController _ctrl(_DmSlot slot) => _fields.ctrl(slot);
  FocusNode _node(_DmSlot slot) => _fields.node(slot);

  @override
  void initState() {
    super.initState();
    _syncFromController(force: true);
    _clearPendingSection();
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
      dm.summaryModelId,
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

  /// The typed title prompt, or empty when it is the built-in one, so core keeps sending
  /// its current built-in prompt.
  String _ownTitlePrompt() {
    final text = _ctrl(_DmSlot.titlePrompt).text.trim();
    return text == widget.controller.threadController.builtInTitlePrompt
        ? ''
        : text;
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  void _patch(DefaultModelsConfig next) => unawaited(
    widget.controller.modelCatalogController.saveDefaultModels(next),
  );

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
    // A slot that follows the global choice names the model it follows.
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

    List<Widget> followSlotRows({
      required bool followGlobal,
      required String providerId,
      required _DmSlot slot,
      required DefaultModelsConfig Function(bool v) patchFollow,
      required DefaultModelsConfig Function(String pid) patchProvider,
      required DefaultModelsConfig Function(String mid) patchModel,
    }) => <Widget>[
      settingsToggleRow(
        label: t(L10nKey.settingsDefaultModelsFollowGlobal),
        description: followGlobal ? inherited : null,
        value: followGlobal,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: (v) => _patch(patchFollow(v)),
      ),
      DisclosureReveal(
        open: !followGlobal,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        childBuilder: (_) => buildDefaultModelSlotRow(
          l10n,
          controller: ctrl,
          selectedProviderId: providerId,
          modelCtrl: _ctrl(slot),
          modelFocus: _node(slot),
          onSelectProvider: (pid) => _patch(patchProvider(pid)),
          onSaveModel: () => _patch(patchModel(_ctrl(slot).text.trim())),
        ),
      ),
    ];

    Widget optionalSlotSection({
      String? anchorKey,
      required L10nKey titleKey,
      L10nKey? subtitleKey,
      required String dropdownId,
      required String providerId,
      required _DmSlot slot,
      required L10nKey noneKey,
      required DefaultModelsConfig Function({String? pid, String? mid}) patch,
    }) => BistreSettingsSection(
      anchorKey: anchorKey,
      title: t(titleKey),
      subtitle: subtitleKey == null ? null : t(subtitleKey),
      children: [
        buildDefaultModelSlotRow(
          l10n,
          controller: ctrl,
          dropdownKey: ValueKey(dropdownId),
          selectedProviderId: providerId,
          modelCtrl: _ctrl(slot),
          modelFocus: _node(slot),
          noneLabel: t(noneKey),
          onSelectNone: () {
            _ctrl(slot).clear();
            _patch(patch(pid: '', mid: ''));
          },
          onSelectProvider: (pid) => _patch(patch(pid: pid)),
          onSaveModel: () => _patch(patch(mid: _ctrl(slot).text.trim())),
        ),
      ],
    );

    return settingsScrollPage(
      context,
      child: bistreColumn([
        SettingsPageHeader(title: t(L10nKey.settingsTabDefaultModels)),
        const SizedBox(height: BistreSpacing.s16),
        SettingsTwoColumnBand(
          stackedGap: BistreSpacing.s24,
          start: BistreSettingsSection(
            title: t(L10nKey.settingsDefaultModelsGlobalHeading),
            children: [
              BistreSettingRow(
                anchorKey: 'providers.default_provider',
                label: t(L10nKey.settingsAssistantsDefaultProvider),
                trailing: providers.isEmpty
                    ? null
                    : SizedBox(
                        width: (MediaQuery.sizeOf(context).width - 48.0).clamp(
                          140.0,
                          settingsTrailingDropdownWidth(context),
                        ),
                        child: BistreDropdown(
                          key: const ValueKey(
                            'default_models_global_provider_dropdown',
                          ),
                          semanticsLabel: t(
                            L10nKey.settingsAssistantsDefaultProvider,
                          ),
                          minTriggerWidth: kSettingsTrailingDropdownWidth,
                          expand: true,
                          searchable: true,
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                          selected: globalPid.isNotEmpty
                              ? globalPid
                              : providers.first.id,
                          onSelected: (id) {
                            unawaited(_warmProviderModels(id));
                            _patch(dm.copyWith(globalProviderId: id));
                          },
                          options: providerDropdownOptions(providers),
                        ),
                      ),
              ),
              BistreSettingRow(
                anchorKey: 'providers.default_model',
                label: t(L10nKey.settingsAssistantsDefaultModel),
                bottom: ModelPickerField(
                  controller: ctrl,
                  providerId: globalPid,
                  textController: _ctrl(_DmSlot.globalModel),
                  focusNode: _node(_DmSlot.globalModel),
                  semanticsLabel: t(L10nKey.settingsAssistantsDefaultModel),
                  placeholder: t(L10nKey.settingsAssistantsDefaultModel),
                  onSelectedModel: (id) =>
                      _patch(dm.copyWith(globalModelId: id)),
                ),
              ),
              BistreSettingRow(
                anchorKey: 'providers.disabled_thinking_levels',
                label: t(L10nKey.settingsDefaultModelsThinkingLevelsHeading),
                bottom: ThinkingLevelsChecklist(controller: ctrl),
              ),
            ],
          ),
          end: BistreSettingsSection(
            title: t(L10nKey.settingsDefaultModelsTitleHeading),
            children: [
              ...followSlotRows(
                followGlobal: dm.titleFollowGlobal,
                providerId: dm.titleProviderId,
                slot: _DmSlot.titleModel,
                patchFollow: (v) => dm.copyWith(titleFollowGlobal: v),
                patchProvider: (pid) => dm.copyWith(titleProviderId: pid),
                patchModel: (mid) => dm.copyWith(titleModelId: mid),
              ),
              SettingsInputRow(
                anchorKey: 'providers.title_prompt',
                label: t(L10nKey.settingsDefaultModelsTitlePrompt),
                controller: _ctrl(_DmSlot.titlePrompt),
                focusNode: _node(_DmSlot.titlePrompt),
                placeholder: t(L10nKey.settingsDefaultModelsTitlePrompt),
                maxLines: 3,
                bottomExtra: bistreWrap(
                  [
                    EngravedButton(
                      label: t(L10nKey.settingsAppearanceFontReset),
                      compact: true,
                      onPressed: () {
                        _ctrl(_DmSlot.titlePrompt).text = widget
                            .controller
                            .threadController
                            .builtInTitlePrompt;
                        _patch(dm.copyWith(titlePromptTemplate: ''));
                      },
                    ),
                    EngravedButton(
                      label: t(L10nKey.threadSave),
                      primary: true,
                      compact: true,
                      onPressed: () => _patch(
                        dm.copyWith(titlePromptTemplate: _ownTitlePrompt()),
                      ),
                    ),
                  ],
                  spacing: 8,
                  alignment: WrapAlignment.end,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: BistreSpacing.s24),
        SettingsTwoColumnBand(
          stackedGap: BistreSpacing.s24,
          start: BistreSettingsSection(
            title: t(L10nKey.settingsDefaultModelsSummaryHeading),
            children: [
              SchemaSettingsSheet(
                controller: ctrl,
                sectionIds: const ['default_models.behavior'],
                wrapInSection: false,
              ),
              HistoryLimitRow(controller: ctrl),
              ...followSlotRows(
                followGlobal: dm.summaryFollowGlobal,
                providerId: dm.summaryProviderId,
                slot: _DmSlot.summaryModel,
                patchFollow: (v) => dm.copyWith(summaryFollowGlobal: v),
                patchProvider: (pid) => dm.copyWith(summaryProviderId: pid),
                patchModel: (mid) => dm.copyWith(summaryModelId: mid),
              ),
            ],
          ),
          end: BistreSettingsSection(
            title: t(L10nKey.settingsDefaultModelsTranslationHeading),
            children: [
              ...followSlotRows(
                followGlobal: dm.translationFollowGlobal,
                providerId: dm.translationProviderId,
                slot: _DmSlot.transModel,
                patchFollow: (v) => dm.copyWith(translationFollowGlobal: v),
                patchProvider: (pid) => dm.copyWith(translationProviderId: pid),
                patchModel: (mid) => dm.copyWith(translationModelId: mid),
              ),
              BistreSettingRow(
                anchorKey: 'providers.target_lang',
                label: t(L10nKey.settingsDefaultModelsTargetLang),
                bottom: SettingsInputActionBar(
                  controller: _ctrl(_DmSlot.transLang),
                  focusNode: _node(_DmSlot.transLang),
                  placeholder: t(L10nKey.settingsDefaultModelsTargetLang),
                  actionLabel: t(L10nKey.threadSave),
                  actionLeading: const BistreIcon.accent(
                    BistreUiIcon.check,
                    size: 13,
                  ),
                  onSubmit: () => _patch(
                    dm.copyWith(
                      translationTargetLanguage: _ctrl(_DmSlot.transLang).text
                          .trim(),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: BistreSpacing.s24),
        SettingsTwoColumnBand(
          stackedGap: BistreSpacing.s24,
          start: optionalSlotSection(
            anchorKey: 'providers.speech',
            titleKey: L10nKey.settingsDefaultModelsSpeechHeading,
            dropdownId: 'default_models_speech_provider_dropdown',
            providerId: dm.speechProviderId,
            slot: _DmSlot.speechModel,
            noneKey: L10nKey.settingsDefaultModelsSystemVoice,
            patch: ({pid, mid}) =>
                dm.copyWith(speechProviderId: pid, speechModelId: mid),
          ),
          end: optionalSlotSection(
            anchorKey: 'providers.stt',
            titleKey: L10nKey.settingsDefaultModelsSttHeading,
            dropdownId: 'default_models_stt_provider_dropdown',
            providerId: dm.sttProviderId,
            slot: _DmSlot.sttModel,
            noneKey: L10nKey.settingsDefaultModelsSttAuto,
            patch: ({pid, mid}) =>
                dm.copyWith(sttProviderId: pid, sttModelId: mid),
          ),
        ),
      ]),
    );
  }
}
