import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/bistre_controls.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/ink_primitives.dart';
import '../../design/smooth_scroll.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/thinking_control.dart';
import '../shell/folio_controller.dart';
import 'auto_compact_row.dart';
import 'model_picker_field.dart';
import 'usage_by_purpose_section.dart';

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

class _DefaultModelsSettingsViewState extends State<DefaultModelsSettingsView> {
  final TextEditingController _globalModelCtrl = TextEditingController();
  final TextEditingController _titleModelCtrl = TextEditingController();
  final TextEditingController _titlePromptCtrl = TextEditingController();
  final TextEditingController _summaryModelCtrl = TextEditingController();
  final TextEditingController _transModelCtrl = TextEditingController();
  final TextEditingController _transLangCtrl = TextEditingController();
  final TextEditingController _speechModelCtrl = TextEditingController();
  final FocusNode _globalModelFocus = FocusNode();
  final FocusNode _titleModelFocus = FocusNode();
  final FocusNode _titlePromptFocus = FocusNode();
  final FocusNode _summaryModelFocus = FocusNode();
  final FocusNode _transModelFocus = FocusNode();
  final FocusNode _transLangFocus = FocusNode();
  final FocusNode _speechModelFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _syncFromController();
  }

  void _syncFromController() {
    final dm = widget.controller.defaultModels;
    _globalModelCtrl.text = dm.globalModelId.isNotEmpty
        ? dm.globalModelId
        : widget.controller.activeModelId;
    _titleModelCtrl.text = dm.titleModelId;
    _titlePromptCtrl.text = dm.titlePromptTemplate.isEmpty
        ? widget.controller.builtInTitlePrompt
        : dm.titlePromptTemplate;
    _summaryModelCtrl.text = dm.summaryModelId;
    _transModelCtrl.text = dm.translationModelId;
    _transLangCtrl.text = dm.translationTargetLanguage;
    _speechModelCtrl.text = dm.speechModelId;
  }

  /// The typed title prompt, or empty when it is the built-in one, so core keeps sending
  /// its current built-in prompt.
  String _ownTitlePrompt() {
    final text = _titlePromptCtrl.text.trim();
    return text == widget.controller.builtInTitlePrompt ? '' : text;
  }

  @override
  void dispose() {
    _globalModelCtrl.dispose();
    _titleModelCtrl.dispose();
    _titlePromptCtrl.dispose();
    _summaryModelCtrl.dispose();
    _transModelCtrl.dispose();
    _transLangCtrl.dispose();
    _speechModelCtrl.dispose();
    _globalModelFocus.dispose();
    _titleModelFocus.dispose();
    _titlePromptFocus.dispose();
    _summaryModelFocus.dispose();
    _transModelFocus.dispose();
    _transLangFocus.dispose();
    _speechModelFocus.dispose();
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

    return SmoothScrollable(
      builder: (_, scroll) => SingleChildScrollView(
        controller: scroll,
        padding: settingsPagePadding(context, top: 22, bottom: 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 1. Global Default
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsDefaultModelsGlobalHeading),
              subtitle: l10n.t(L10nKey.settingsDefaultModelsGlobalHint),
              children: [
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
                  bottom: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final p in providers)
                        InkChip(
                          label: p.name,
                          selected:
                              (dm.globalProviderId.isNotEmpty
                                  ? dm.globalProviderId
                                  : ctrl.activeProvider?.id) ==
                              p.id,
                          onSelected: () {
                            unawaited(_warmProviderModels(p.id));
                            unawaited(
                              _save(dm.copyWith(globalProviderId: p.id)),
                            );
                          },
                        ),
                    ],
                  ),
                ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsAssistantsDefaultModel),
                  bottom: ModelPickerField(
                    controller: ctrl,
                    providerId: dm.globalProviderId.isNotEmpty
                        ? dm.globalProviderId
                        : (ctrl.activeProvider?.id ?? ''),
                    textController: _globalModelCtrl,
                    focusNode: _globalModelFocus,
                    placeholder: l10n.t(L10nKey.settingsAssistantsDefaultModel),
                    onSelectedModel: (id) =>
                        unawaited(_save(dm.copyWith(globalModelId: id))),
                  ),
                ),
                BistreSettingRow(
                  label: l10n.t(
                    L10nKey.settingsDefaultModelsThinkingLevelsHeading,
                  ),
                  description: l10n.t(
                    L10nKey.settingsDefaultModelsThinkingLevelsHint,
                  ),
                  bottom: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final stop in kThinkingSliderStops)
                        InkChip(
                          label: l10n.t(stop.$2),
                          selected: !ctrl.disabledThinkingLevels.contains(
                            stop.$1,
                          ),
                          onSelected: () => unawaited(
                            ctrl.toggleDisabledThinkingLevel(stop.$1),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: BistreSpacing.s24),

            // 2. Title Generation
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsDefaultModelsTitleHeading),
              children: [
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsDefaultModelsFollowGlobal),
                  description: dm.titleFollowGlobal ? inherited : null,
                  trailing: BistreSwitch(
                    value: dm.titleFollowGlobal,
                    semanticsLabel: l10n.t(
                      L10nKey.settingsDefaultModelsFollowGlobal,
                    ),
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) =>
                        unawaited(_save(dm.copyWith(titleFollowGlobal: v))),
                  ),
                ),
                if (!dm.titleFollowGlobal)
                  _ModelSlotRow(
                    controller: ctrl,
                    providers: providers,
                    selectedProviderId: dm.titleProviderId,
                    modelCtrl: _titleModelCtrl,
                    modelFocus: _titleModelFocus,
                    onSelectProvider: (pid) =>
                        unawaited(_save(dm.copyWith(titleProviderId: pid))),
                    onSaveModel: () => unawaited(
                      _save(
                        dm.copyWith(titleModelId: _titleModelCtrl.text.trim()),
                      ),
                    ),
                  ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsDefaultModelsTitlePrompt),
                  bottom: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      QuillInput(
                        controller: _titlePromptCtrl,
                        focusNode: _titlePromptFocus,
                        placeholder: l10n.t(
                          L10nKey.settingsDefaultModelsTitlePrompt,
                        ),
                        maxLines: 3,
                        submitOnEnter: false,
                        onSubmitted: () {},
                      ),
                      const SizedBox(height: 10),
                      // Keep Reset and Save together in one action row below the field.
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          EngravedButton(
                            label: l10n.t(L10nKey.settingsAppearanceFontReset),
                            compact: true,
                            onPressed: () {
                              _titlePromptCtrl.text =
                                  widget.controller.builtInTitlePrompt;
                              unawaited(
                                _save(dm.copyWith(titlePromptTemplate: '')),
                              );
                            },
                          ),
                          EngravedButton(
                            label: l10n.t(L10nKey.threadSave),
                            primary: true,
                            compact: true,
                            onPressed: () => unawaited(
                              _save(
                                dm.copyWith(
                                  titlePromptTemplate: _ownTitlePrompt(),
                                ),
                              ),
                            ),
                          ),
                        ],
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
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsDefaultModelsFollowGlobal),
                  description: dm.summaryFollowGlobal ? inherited : null,
                  trailing: BistreSwitch(
                    value: dm.summaryFollowGlobal,
                    semanticsLabel: l10n.t(
                      L10nKey.settingsDefaultModelsFollowGlobal,
                    ),
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) =>
                        unawaited(_save(dm.copyWith(summaryFollowGlobal: v))),
                  ),
                ),
                if (!dm.summaryFollowGlobal)
                  _ModelSlotRow(
                    controller: ctrl,
                    providers: providers,
                    selectedProviderId: dm.summaryProviderId,
                    modelCtrl: _summaryModelCtrl,
                    modelFocus: _summaryModelFocus,
                    onSelectProvider: (pid) =>
                        unawaited(_save(dm.copyWith(summaryProviderId: pid))),
                    onSaveModel: () => unawaited(
                      _save(
                        dm.copyWith(
                          summaryModelId: _summaryModelCtrl.text.trim(),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: BistreSpacing.s24),

            // 4. Translation
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsDefaultModelsTranslationHeading),
              children: [
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsDefaultModelsFollowGlobal),
                  description: dm.translationFollowGlobal ? inherited : null,
                  trailing: BistreSwitch(
                    value: dm.translationFollowGlobal,
                    semanticsLabel: l10n.t(
                      L10nKey.settingsDefaultModelsFollowGlobal,
                    ),
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onChanged: (v) => unawaited(
                      _save(dm.copyWith(translationFollowGlobal: v)),
                    ),
                  ),
                ),
                if (!dm.translationFollowGlobal)
                  _ModelSlotRow(
                    controller: ctrl,
                    providers: providers,
                    selectedProviderId: dm.translationProviderId,
                    modelCtrl: _transModelCtrl,
                    modelFocus: _transModelFocus,
                    onSelectProvider: (pid) => unawaited(
                      _save(dm.copyWith(translationProviderId: pid)),
                    ),
                    onSaveModel: () => unawaited(
                      _save(
                        dm.copyWith(
                          translationModelId: _transModelCtrl.text.trim(),
                        ),
                      ),
                    ),
                  ),
                BistreSettingRow(
                  label: l10n.t(L10nKey.settingsDefaultModelsTargetLang),
                  bottom: Row(
                    children: [
                      Expanded(
                        child: QuillInput(
                          controller: _transLangCtrl,
                          focusNode: _transLangFocus,
                          placeholder: l10n.t(
                            L10nKey.settingsDefaultModelsTargetLang,
                          ),
                          maxLines: 1,
                          submitOnEnter: false,
                          onSubmitted: () => unawaited(
                            _save(
                              dm.copyWith(
                                translationTargetLanguage: _transLangCtrl.text
                                    .trim(),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      EngravedButton(
                        label: l10n.t(L10nKey.threadSave),
                        compact: true,
                        leading: BistreIcon(
                          BistreUiIcon.check,
                          size: 13,
                          color: theme.accentBrass,
                        ),
                        onPressed: () => unawaited(
                          _save(
                            dm.copyWith(
                              translationTargetLanguage: _transLangCtrl.text
                                  .trim(),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: BistreSpacing.s24),

            // 5. Read aloud: a provider speech model, or the system voice.
            BistreSettingsSection(
              title: l10n.t(L10nKey.settingsDefaultModelsSpeechHeading),
              children: [
                _ModelSlotRow(
                  controller: ctrl,
                  providers: providers,
                  selectedProviderId: dm.speechProviderId,
                  modelCtrl: _speechModelCtrl,
                  modelFocus: _speechModelFocus,
                  noneLabel: l10n.t(L10nKey.settingsDefaultModelsSystemVoice),
                  onSelectNone: () {
                    _speechModelCtrl.clear();
                    unawaited(
                      _save(
                        dm.copyWith(speechProviderId: '', speechModelId: ''),
                      ),
                    );
                  },
                  onSelectProvider: (pid) =>
                      unawaited(_save(dm.copyWith(speechProviderId: pid))),
                  onSaveModel: () => unawaited(
                    _save(
                      dm.copyWith(speechModelId: _speechModelCtrl.text.trim()),
                    ),
                  ),
                ),
              ],
            ),
            UsageByPurposeSection(controller: ctrl),
          ],
        ),
      ),
    );
  }
}

class _ModelSlotRow extends StatelessWidget {
  const _ModelSlotRow({
    required this.controller,
    required this.providers,
    required this.selectedProviderId,
    required this.modelCtrl,
    required this.modelFocus,
    required this.onSelectProvider,
    required this.onSaveModel,
    this.noneLabel,
    this.onSelectNone,
  });

  final FolioController controller;
  final List<EngineProvider> providers;
  final String selectedProviderId;
  final TextEditingController modelCtrl;
  final FocusNode modelFocus;
  final ValueChanged<String> onSelectProvider;
  final VoidCallback onSaveModel;

  /// A first chip that clears the slot (Read aloud: the system voice).
  final String? noneLabel;
  final VoidCallback? onSelectNone;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return BistreSettingRow(
      label: l10n.t(L10nKey.settingsAssistantsDefaultModel),
      bottom: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (noneLabel case final none?)
                InkChip(
                  label: none,
                  selected: selectedProviderId.isEmpty,
                  onSelected: () => onSelectNone?.call(),
                ),
              for (final p in providers)
                InkChip(
                  label: p.name,
                  selected: selectedProviderId == p.id,
                  onSelected: () {
                    unawaited(controller.ensureCachedModelsLoaded(p.id));
                    onSelectProvider(p.id);
                  },
                ),
            ],
          ),
          if (noneLabel == null || selectedProviderId.isNotEmpty) ...[
            const SizedBox(height: 8),
            ModelPickerField(
              controller: controller,
              providerId: selectedProviderId,
              textController: modelCtrl,
              focusNode: modelFocus,
              placeholder: l10n.t(L10nKey.settingsAssistantsDefaultModel),
              onSelectedModel: (_) => onSaveModel(),
            ),
          ],
        ],
      ),
    );
  }
}
