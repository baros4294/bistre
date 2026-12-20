import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart'
    show disposeNotifiers, settingsScrollPage;
import '../shell/settings_rows.dart';
import 'auto_compact_row.dart';
import 'default_model_slot_row.dart';
import 'model_picker_field.dart';
import 'usage_by_purpose_section.dart';

/// Dedicated Default Models settings tab:
/// - Global default provider & model
/// - Title generation model (default: Follow global choice) + editable prompt template
/// - Summary / Shorten conversation model (default: Follow global choice) + auto-shorten point
/// - Translation model (default: Follow global choice) + target language
/// - Read aloud model, then what paid requests were for over the last 30 days
class DefaultModelsSettingsView extends StatefulWidget {
  const DefaultModelsSettingsView({
    super.key,
    required this.controller,
    this.embedded = false,
  });

  final FolioController controller;
  final bool embedded;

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
  final List<TextEditingController> _ctrls =
      List<TextEditingController>.generate(
        _DmSlot.values.length,
        (_) => TextEditingController(),
        growable: false,
      );
  final List<FocusNode> _focus = List<FocusNode>.generate(
    _DmSlot.values.length,
    (_) => FocusNode(),
    growable: false,
  );

  TextEditingController _ctrl(_DmSlot slot) => _ctrls[slot.index];
  FocusNode _node(_DmSlot slot) => _focus[slot.index];

  @override
  void initState() {
    super.initState();
    _syncFromController(force: true);
  }

  @override
  void didUpdateWidget(covariant DefaultModelsSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncFromController();
  }

  void _syncFromController({bool force = false}) {
    final dm = widget.controller.defaultModels;
    final desired = <String>[
      dm.globalModelId.isNotEmpty
          ? dm.globalModelId
          : widget.controller.activeModelId,
      dm.titleModelId,
      dm.titlePromptTemplate.isEmpty
          ? widget.controller.builtInTitlePrompt
          : dm.titlePromptTemplate,
      dm.summaryModelId,
      dm.translationModelId,
      dm.translationTargetLanguage,
      dm.speechModelId,
      dm.sttModelId,
    ];
    for (var i = 0; i < desired.length; i++) {
      final ctrl = _ctrls[i];
      if (!force && (_focus[i].hasFocus || isImeComposing(ctrl.value))) {
        continue;
      }
      if (ctrl.text != desired[i]) ctrl.text = desired[i];
    }
  }

  /// The typed title prompt, or empty when it is the built-in one, so core keeps sending
  /// its current built-in prompt.
  String _ownTitlePrompt() {
    final text = _ctrl(_DmSlot.titlePrompt).text.trim();
    return text == widget.controller.builtInTitlePrompt ? '' : text;
  }

  @override
  void dispose() {
    disposeNotifiers(<ChangeNotifier>[..._ctrls, ..._focus]);
    super.dispose();
  }

  Future<void> _save(DefaultModelsConfig next) async {
    await widget.controller.saveDefaultModels(next);
  }

  Future<void> _warmProviderModels(String providerId) async {
    if (providerId.isEmpty) return;
    final ctrl = widget.controller;
    await ctrl.ensureCachedModelsLoaded(providerId);
    if (!mounted) return;
    if (ctrl.modelsForProvider(providerId).isEmpty &&
        ctrl.loadingModelsProviderId != providerId) {
      await ctrl.fetchModelsForProvider(providerId);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final dm = ctrl.defaultModels;
    final providers = ctrl.providers;
    // A slot that follows the global choice names the model it follows.
    final globalProvider = providers
        .where(
          (p) =>
              p.id ==
              (dm.globalProviderId.isNotEmpty
                  ? dm.globalProviderId
                  : ctrl.activeProvider?.id),
        )
        .firstOrNull;
    final globalModel = dm.globalModelId.isNotEmpty
        ? dm.globalModelId
        : (globalProvider?.defaultModel ?? '');
    final inherited = globalModel.isEmpty
        ? null
        : globalProvider == null
        ? l10n.isolate(globalModel)
        : l10n.t(L10nKey.shellModelOnProvider, <String, Object?>{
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
      SettingsToggleRow(
        label: l10n.t(L10nKey.settingsDefaultModelsFollowGlobal),
        description: followGlobal ? inherited : null,
        value: followGlobal,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        onChanged: (v) => unawaited(_save(patchFollow(v))),
      ),
      if (!followGlobal)
        DefaultModelSlotRow(
          controller: ctrl,
          providers: providers,
          selectedProviderId: providerId,
          modelCtrl: _ctrl(slot),
          modelFocus: _node(slot),
          onSelectProvider: (pid) => unawaited(_save(patchProvider(pid))),
          onSaveModel: () =>
              unawaited(_save(patchModel(_ctrl(slot).text.trim()))),
        ),
    ];

    Widget optionalSlotSection({
      String? anchorKey,
      required L10nKey titleKey,
      L10nKey? subtitleKey,
      required Key dropdownKey,
      required String providerId,
      required _DmSlot slot,
      required L10nKey noneKey,
      required DefaultModelsConfig Function() patchNone,
      required DefaultModelsConfig Function(String pid) patchProvider,
      required DefaultModelsConfig Function(String mid) patchModel,
    }) => BistreSettingsSection(
      anchorKey: anchorKey,
      title: l10n.t(titleKey),
      subtitle: subtitleKey == null ? null : l10n.t(subtitleKey),
      children: [
        DefaultModelSlotRow(
          controller: ctrl,
          providers: providers,
          dropdownKey: dropdownKey,
          selectedProviderId: providerId,
          modelCtrl: _ctrl(slot),
          modelFocus: _node(slot),
          noneLabel: l10n.t(noneKey),
          onSelectNone: () {
            _ctrl(slot).clear();
            unawaited(_save(patchNone()));
          },
          onSelectProvider: (pid) => unawaited(_save(patchProvider(pid))),
          onSaveModel: () =>
              unawaited(_save(patchModel(_ctrl(slot).text.trim()))),
        ),
      ],
    );

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Global Default
        BistreSettingsSection(
          title: l10n.t(L10nKey.settingsDefaultModelsGlobalHeading),
          subtitle: l10n.t(L10nKey.settingsDefaultModelsGlobalHint),
          children: [
            BistreSettingRow(
              anchorKey: 'providers.default_provider',
              label: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
              trailing: providers.isEmpty
                  ? null
                  : BistreDropdown<String>(
                      key: const ValueKey<String>(
                        'default_models_global_provider_dropdown',
                      ),
                      semanticsLabel: l10n.t(
                        L10nKey.settingsAssistantsDefaultProvider,
                      ),
                      selected: dm.globalProviderId.isNotEmpty
                          ? dm.globalProviderId
                          : (ctrl.activeProvider?.id ?? providers.first.id),
                      onSelected: (id) {
                        unawaited(_warmProviderModels(id));
                        unawaited(_save(dm.copyWith(globalProviderId: id)));
                      },
                      options: <BistreDropdownOption<String>>[
                        for (final p in providers)
                          BistreDropdownOption<String>(
                            value: p.id,
                            label: p.name,
                            leading: LabIcon(iconSlug: p.iconSlug, size: 14),
                          ),
                      ],
                    ),
            ),
            BistreSettingRow(
              anchorKey: 'providers.default_model',
              label: l10n.t(L10nKey.settingsAssistantsDefaultModel),
              bottom: ModelPickerField(
                controller: ctrl,
                providerId: dm.globalProviderId.isNotEmpty
                    ? dm.globalProviderId
                    : (ctrl.activeProvider?.id ?? ''),
                textController: _ctrl(_DmSlot.globalModel),
                focusNode: _node(_DmSlot.globalModel),
                placeholder: l10n.t(L10nKey.settingsAssistantsDefaultModel),
                onSelectedModel: (id) =>
                    unawaited(_save(dm.copyWith(globalModelId: id))),
              ),
            ),
            BistreSettingRow(
              anchorKey: 'providers.thinking_levels',
              label: l10n.t(L10nKey.settingsDefaultModelsThinkingLevelsHeading),
              description: l10n.t(
                L10nKey.settingsDefaultModelsThinkingLevelsHint,
              ),
              bottom: ThinkingLevelsChecklist(controller: ctrl),
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s24),

        // 2. Title Generation
        BistreSettingsSection(
          title: l10n.t(L10nKey.settingsDefaultModelsTitleHeading),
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
              label: l10n.t(L10nKey.settingsDefaultModelsTitlePrompt),
              controller: _ctrl(_DmSlot.titlePrompt),
              focusNode: _node(_DmSlot.titlePrompt),
              placeholder: l10n.t(L10nKey.settingsDefaultModelsTitlePrompt),
              maxLines: 3,
              bottomExtra: Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  EngravedButton(
                    label: l10n.t(L10nKey.settingsAppearanceFontReset),
                    compact: true,
                    onPressed: () {
                      _ctrl(_DmSlot.titlePrompt).text =
                          widget.controller.builtInTitlePrompt;
                      unawaited(_save(dm.copyWith(titlePromptTemplate: '')));
                    },
                  ),
                  EngravedButton(
                    label: l10n.t(L10nKey.threadSave),
                    primary: true,
                    compact: true,
                    onPressed: () => unawaited(
                      _save(
                        dm.copyWith(titlePromptTemplate: _ownTitlePrompt()),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s24),

        // 3. Summary / Shorten Conversation
        BistreSettingsSection(
          title: l10n.t(L10nKey.settingsDefaultModelsSummaryHeading),
          children: [
            AutoCompactRow(controller: ctrl),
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
        const SizedBox(height: BistreSpacing.s24),

        // 4. Translation
        BistreSettingsSection(
          title: l10n.t(L10nKey.settingsDefaultModelsTranslationHeading),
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
              label: l10n.t(L10nKey.settingsDefaultModelsTargetLang),
              bottom: SettingsInputActionBar(
                controller: _ctrl(_DmSlot.transLang),
                focusNode: _node(_DmSlot.transLang),
                placeholder: l10n.t(L10nKey.settingsDefaultModelsTargetLang),
                actionLabel: l10n.t(L10nKey.threadSave),
                actionLeading: BistreIcon(
                  BistreUiIcon.check,
                  size: 13,
                  color: theme.accentBrass,
                ),
                onSubmit: () => unawaited(
                  _save(
                    dm.copyWith(
                      translationTargetLanguage: _ctrl(_DmSlot.transLang).text
                          .trim(),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s24),

        // 5. Read aloud: a provider speech model, or the system voice.
        optionalSlotSection(
          anchorKey: 'providers.speech',
          titleKey: L10nKey.settingsDefaultModelsSpeechHeading,
          dropdownKey: const ValueKey<String>(
            'default_models_speech_provider_dropdown',
          ),
          providerId: dm.speechProviderId,
          slot: _DmSlot.speechModel,
          noneKey: L10nKey.settingsDefaultModelsSystemVoice,
          patchNone: () => dm.copyWith(speechProviderId: '', speechModelId: ''),
          patchProvider: (pid) => dm.copyWith(speechProviderId: pid),
          patchModel: (mid) => dm.copyWith(speechModelId: mid),
        ),
        const SizedBox(height: BistreSpacing.s24),

        // 6. Speech to text: a provider transcription model, or automatic discovery.
        optionalSlotSection(
          anchorKey: 'providers.stt',
          titleKey: L10nKey.settingsDefaultModelsSttHeading,
          subtitleKey: L10nKey.settingsDefaultModelsSttHint,
          dropdownKey: const ValueKey<String>(
            'default_models_stt_provider_dropdown',
          ),
          providerId: dm.sttProviderId,
          slot: _DmSlot.sttModel,
          noneKey: L10nKey.settingsDefaultModelsSttAuto,
          patchNone: () => dm.copyWith(sttProviderId: '', sttModelId: ''),
          patchProvider: (pid) => dm.copyWith(sttProviderId: pid),
          patchModel: (mid) => dm.copyWith(sttModelId: mid),
        ),
        UsageByPurposeSection(controller: ctrl),
      ],
    );
    return settingsScrollPage(
      context,
      embedded: widget.embedded,
      child: content,
    );
  }
}
