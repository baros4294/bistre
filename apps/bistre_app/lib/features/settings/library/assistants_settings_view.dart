import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/inline_editor_dialog.dart';
import '../../shell/controller/folio_controller.dart';
import '../providers/model_picker_field.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import 'assistant_icon_tile.dart';
import 'assistant_tools_section.dart';
import 'prompt_presets_row.dart';

/// Clean Assistants Studio: ZERO hardcoded mode pills (`Chat | Code | Write | Translate`).
/// Supports Name, Description, Optional Icon, System Prompt, Default Provider & Model,
/// and optional Generation Defaults (Temperature, Max Output Tokens, Top-P).
class AssistantsSettingsView extends StatefulWidget {
  const AssistantsSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
    this.inlineModal = false,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;
  final bool inlineModal;

  @override
  State<AssistantsSettingsView> createState() => _AssistantsSettingsViewState();
}

enum _AssistantField {
  name,
  subtitle,
  prompt,
  greeting,
  model,
  maxTokens,
  emoji,
}

class _AssistantsSettingsViewState extends State<AssistantsSettingsView> {
  String? _selectedId;
  bool _creating = false;
  bool _mobileShowingDetail = false;
  bool _lastWide = true;
  bool _iconPickerOpen = false;
  bool _nameRequiredError = false;
  bool _maxTokensError = false;
  bool _confirmDiscard = false;

  final List<TextEditingController> _ctrls =
      List<TextEditingController>.generate(
        _AssistantField.values.length,
        (_) => TextEditingController(),
        growable: false,
      );
  final List<FocusNode> _focus = List<FocusNode>.generate(
    _AssistantField.values.length,
    (_) => FocusNode(),
    growable: false,
  );

  TextEditingController _ctrl(_AssistantField f) => _ctrls[f.index];
  FocusNode _node(_AssistantField f) => _focus[f.index];

  String _iconSlug = '';
  String _defaultProviderId = '';
  int? _temperatureMilli;
  int? _topPMilli;
  AssistantToolConfig _toolConfig = AssistantToolConfig.empty;
  String _syncedName = '';
  String _syncedSubtitle = '';
  String _syncedPrompt = '';
  String _syncedModel = '';
  String _syncedMaxTokens = '';

  bool get _isDirty {
    if (_creating) {
      return widget.inlineModal &&
          (_ctrl(_AssistantField.name).text.isNotEmpty ||
              _ctrl(_AssistantField.subtitle).text.isNotEmpty ||
              _ctrl(_AssistantField.prompt).text.isNotEmpty ||
              _defaultProviderId.isNotEmpty ||
              _ctrl(_AssistantField.model).text.isNotEmpty);
    }
    return _selectedId != null &&
        (_ctrl(_AssistantField.name).text != _syncedName ||
            _ctrl(_AssistantField.subtitle).text != _syncedSubtitle ||
            _ctrl(_AssistantField.prompt).text != _syncedPrompt ||
            _ctrl(_AssistantField.model).text != _syncedModel ||
            _ctrl(_AssistantField.maxTokens).text != _syncedMaxTokens);
  }

  @override
  void deactivate() {
    if (!widget.inlineModal &&
        _isDirty &&
        _ctrl(_AssistantField.name).text.trim().isNotEmpty) {
      unawaited(_save());
    }
    super.deactivate();
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    widget.onRegisterBackHandler?.call(_handleMobileBack);
    if (widget.inlineModal) {
      widget.controller.prefs.assistantEditorCloseGuard = _handleCloseAttempt;
    }
    final targetId = widget.controller.editingAssistantId;
    if (targetId != null && targetId.isNotEmpty) {
      final target = widget.controller.assistants
          .where((a) => a.id == targetId)
          .firstOrNull;
      if (target != null) {
        _loadAssistant(target);
        _mobileShowingDetail = true;
        return;
      }
    }
    if (!widget.inlineModal && widget.controller.assistants.isNotEmpty) {
      _loadAssistant(widget.controller.assistants.first);
      if (widget.controller.prefs.pendingSettingsAnchorKey != null) {
        _mobileShowingDetail = true;
      }
    } else {
      _startNew();
      _mobileShowingDetail = true;
    }
  }

  @override
  void didUpdateWidget(covariant AssistantsSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    rebindListenable(
      oldWidget.controller,
      widget.controller,
      _onControllerChanged,
    );
    rebindBackHandler(
      oldWidget.onRegisterBackHandler,
      widget.onRegisterBackHandler,
      _handleMobileBack,
    );
    if (widget.controller.prefs.pendingSettingsAnchorKey != null) {
      _mobileShowingDetail = true;
    }
  }

  bool _handleMobileBack() {
    if (!mounted) return false;
    if (!_lastWide &&
        (_mobileShowingDetail || _creating) &&
        widget.controller.assistants.isNotEmpty) {
      setState(() {
        _creating = false;
        _mobileShowingDetail = false;
      });
      return true;
    }
    return false;
  }

  EngineAssistant? _selectedAssistant(FolioController ctrl) =>
      ctrl.assistants.where((a) => a.id == _selectedId).firstOrNull;

  void _onControllerChanged() {
    if (!mounted) return;
    if (widget.controller.prefs.pendingSettingsAnchorKey != null &&
        !_mobileShowingDetail) {
      setState(() => _mobileShowingDetail = true);
    }
    if (_creating || _selectedId == null) return;
    final list = widget.controller.assistants;
    final current = _selectedAssistant(widget.controller);
    if (current == null && list.isNotEmpty) {
      setState(() => _loadAssistant(list.first));
      return;
    }
    if (current != null &&
        !_isDirty &&
        !isImeComposing(_ctrl(_AssistantField.name).value) &&
        !isImeComposing(_ctrl(_AssistantField.prompt).value) &&
        (current.name != _syncedName ||
            current.roleSubtitle != _syncedSubtitle ||
            current.systemPrompt != _syncedPrompt ||
            current.defaultModelId != _syncedModel)) {
      setState(() => _loadAssistant(current));
    }
  }

  @override
  void dispose() {
    if (widget.inlineModal) {
      widget.controller.prefs.assistantEditorCloseGuard = null;
    }
    widget.onRegisterBackHandler?.call(null);
    widget.controller.removeListener(_onControllerChanged);
    disposeNotifiers(<ChangeNotifier>[..._ctrls, ..._focus]);
    super.dispose();
  }

  bool _handleCloseAttempt() {
    if (!mounted || !_isDirty || _confirmDiscard) return false;
    setState(() => _confirmDiscard = true);
    return true;
  }

  void _loadAssistant(EngineAssistant a) {
    _selectedId = a.id;
    _creating = false;
    _iconPickerOpen = false;
    _nameRequiredError = false;
    _maxTokensError = false;
    _syncedName = a.name;
    _syncedSubtitle = a.roleSubtitle;
    _syncedPrompt = a.systemPrompt;
    _syncedModel = a.defaultModelId;
    _syncedMaxTokens = a.maxOutputTokens?.toString() ?? '';
    _ctrl(_AssistantField.name).text = a.name;
    _ctrl(_AssistantField.subtitle).text = a.roleSubtitle;
    _ctrl(_AssistantField.prompt).text = a.systemPrompt;
    _ctrl(_AssistantField.greeting).clear();
    unawaited(_loadGreeting(a.id));
    _iconSlug = a.iconSlug;
    _ctrl(_AssistantField.emoji).text =
        AssistantIcon.emojiFromSlug(a.iconSlug) ?? '';
    _defaultProviderId = a.defaultProviderId;
    _ctrl(_AssistantField.model).text = a.defaultModelId;
    _temperatureMilli = a.temperatureMilli;
    _topPMilli = a.topPMilli;
    _ctrl(_AssistantField.maxTokens).text = _syncedMaxTokens;
    _toolConfig = widget.controller.assistantToolsFor(a.id);
  }

  void _startNew() {
    _selectedId = null;
    _creating = true;
    _iconPickerOpen = false;
    _nameRequiredError = false;
    _maxTokensError = false;
    for (final c in _ctrls) {
      c.clear();
    }
    _iconSlug = '';
    _defaultProviderId = '';
    _temperatureMilli = null;
    _topPMilli = null;
    _toolConfig = AssistantToolConfig.empty;
    restoreFocusNextFrame(_node(_AssistantField.name));
  }

  void _selectPresetIcon(String slug) => setState(() {
    _iconSlug = slug;
    _ctrl(_AssistantField.emoji).clear();
  });

  void _setEmojiIcon(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() => _iconSlug = '');
      return;
    }
    final first = trimmed.characters.first;
    final nextSlug = 'emoji:$first';
    setState(() => _iconSlug = nextSlug);
    final emojiCtrl = _ctrl(_AssistantField.emoji);
    if (!isImeComposing(emojiCtrl.value) && emojiCtrl.text != first) {
      emojiCtrl.value = TextEditingValue(
        text: first,
        selection: TextSelection.collapsed(offset: first.length),
      );
    }
  }

  /// Fills the opening message field when [assistantId] is still the one shown.
  Future<void> _loadGreeting(String assistantId) async {
    final text = await widget.controller.assistantGreeting(assistantId);
    final greetingCtrl = _ctrl(_AssistantField.greeting);
    if (mounted &&
        _selectedId == assistantId &&
        greetingCtrl.text.isEmpty &&
        !isImeComposing(greetingCtrl.value)) {
      greetingCtrl.text = text;
    }
  }

  Future<void> _save() async {
    final ctrl = widget.controller;
    final name = _ctrl(_AssistantField.name).text;
    if (name.trim().isEmpty) {
      setState(() => _nameRequiredError = true);
      _node(_AssistantField.name).requestFocus();
      return;
    }
    if (_nameRequiredError) {
      setState(() => _nameRequiredError = false);
    }
    final rawMaxText = _ctrl(_AssistantField.maxTokens).text.trim();
    int? parsedMaxTokens;
    if (rawMaxText.isNotEmpty) {
      parsedMaxTokens = parsePositiveSettingsInt(rawMaxText);
      if (parsedMaxTokens == null) {
        setState(() => _maxTokensError = true);
        _node(_AssistantField.maxTokens).requestFocus();
        return;
      }
    }
    if (_maxTokensError) setState(() => _maxTokensError = false);
    // Snapshot form values before any await so rapid switching never mixes two assistants.
    final selectedId = _selectedId;
    final creating = _creating || selectedId == null;
    final subtitle = _ctrl(_AssistantField.subtitle).text;
    final prompt = _ctrl(_AssistantField.prompt).text;
    final greeting = _ctrl(_AssistantField.greeting).text;
    final iconSlug = _iconSlug;
    final defaultProviderId = _defaultProviderId;
    final defaultModelId = _ctrl(_AssistantField.model).text.trim();
    final temperatureMilli = _temperatureMilli;
    final topPMilli = _topPMilli;
    final toolConfig = _toolConfig;
    if (creating) {
      final beforeIds = ctrl.assistants.map((a) => a.id).toSet();
      final ok = await ctrl.createCustomAssistant(
        name: name,
        roleSubtitle: subtitle,
        systemPrompt: prompt,
        iconSlug: iconSlug,
        defaultProviderId: defaultProviderId,
        defaultModelId: defaultModelId,
        temperatureMilli: temperatureMilli,
        maxOutputTokens: parsedMaxTokens,
        topPMilli: topPMilli,
      );
      if (ok && mounted) {
        if (widget.inlineModal) {
          ctrl.closeInlineEditor(project: false);
          return;
        }
        if (ctrl.assistants.isEmpty) return;
        final active = ctrl.activeAssistant;
        final created = (active != null && !beforeIds.contains(active.id))
            ? active
            : ctrl.assistants
                  .where((a) => !beforeIds.contains(a.id))
                  .firstOrNull;
        if (created == null) return;
        await ctrl.setAssistantGreeting(created.id, greeting);
        if (!toolConfig.isEmpty) {
          await ctrl.saveAssistantTools(created.id, toolConfig);
        }
        if (mounted) setState(() => _loadAssistant(created));
      }
      return;
    }
    _syncedName = name;
    _syncedSubtitle = subtitle;
    _syncedPrompt = prompt;
    _syncedModel = defaultModelId;
    if (widget.inlineModal) {
      final ok = await ctrl.updateAssistant(
        assistantId: selectedId,
        name: name,
        roleSubtitle: subtitle,
        systemPrompt: prompt,
        defaultProviderId: defaultProviderId,
        defaultModelId: defaultModelId,
      );
      if (ok && mounted) ctrl.closeInlineEditor(project: false);
      return;
    }
    _syncedMaxTokens = parsedMaxTokens?.toString() ?? '';
    await ctrl.setAssistantGreeting(selectedId, greeting);
    await ctrl.saveAssistantTools(selectedId, toolConfig);
    await ctrl.updateAssistant(
      assistantId: selectedId,
      name: name,
      roleSubtitle: subtitle,
      systemPrompt: prompt,
      iconSlug: iconSlug,
      defaultProviderId: defaultProviderId,
      defaultModelId: defaultModelId,
      temperatureMilli: temperatureMilli,
      clearTemperature: temperatureMilli == null,
      maxOutputTokens: parsedMaxTokens,
      clearMaxOutputTokens: parsedMaxTokens == null,
      topPMilli: topPMilli,
      clearTopP: topPMilli == null,
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    if (widget.inlineModal) {
      return buildInlineEditorDialog(
        context,
        controller: ctrl,
        title: _creating
            ? l10n.t(L10nKey.settingsAssistantsCreateTitle)
            : l10n.t(L10nKey.settingsAssistantsEditTitle),
        onClose: ctrl.dismissAssistantEditor,
        onOpenSettings: () => ctrl.openAssistantSettings(_selectedId),
        body: _buildEditor(theme, l10n, ctrl),
        footer: _buildActionBar(theme, l10n, ctrl),
      );
    }

    final showDetailOnly =
        ctrl.assistants.isEmpty || _creating || _mobileShowingDetail;
    return SettingsMasterDetailPane(
      showingDetail: showDetailOnly,
      onWideChanged: (wide) => _lastWide = wide,
      mobileBackLabel: ctrl.assistants.isNotEmpty
          ? l10n.t(L10nKey.settingsTabAssistants)
          : null,
      onMobileBack: () => setState(() {
        _creating = false;
        _mobileShowingDetail = false;
      }),
      masterChildrenBuilder: (_, wide) => [
        _buildList(theme, l10n, ctrl, phone: !wide),
      ],
      detailChildrenBuilder: (_, _) => [_buildEditor(theme, l10n, ctrl)],
    );
  }

  Widget _assistantTile(
    BistreThemeData theme,
    EngineAssistant a, {
    required bool selected,
    required bool cardRow,
    required VoidCallback onTap,
  }) => SettingsEntityTile(
    label: a.name,
    subtitle: a.roleSubtitle,
    selected: selected,
    cardRow: cardRow,
    leading: AssistantIcon(
      iconSlug: a.iconSlug,
      size: 17,
      color: selected || cardRow ? theme.accentBrass : theme.inkSecondary,
    ),
    onTap: onTap,
  );

  Widget _buildList(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    bool phone = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        EngravedButton(
          label: l10n.t(L10nKey.sidebarAddAssistant),
          primary: _creating && !phone,
          icon: BistreUiIcon.plus,
          iconColor: (_creating && !phone)
              ? theme.onAccentWax
              : theme.accentBrass,
          onPressed: () => setState(() {
            _startNew();
            _mobileShowingDetail = true;
          }),
        ),
        const SizedBox(height: BistreSpacing.s12),
        if (ctrl.assistants.isNotEmpty)
          ...buildSettingsEntityList<EngineAssistant>(
            ctrl.assistants,
            phone: phone,
            itemBuilder: (a, cardRow) => _assistantTile(
              theme,
              a,
              selected: !cardRow && !_creating && _selectedId == a.id,
              cardRow: cardRow,
              onTap: () => setState(() {
                _loadAssistant(a);
                if (cardRow) _mobileShowingDetail = true;
              }),
            ),
          ),
      ],
    );
  }

  Widget _milliSliderRow(
    BistreLocalizationController l10n,
    FolioController ctrl, {
    String? anchorKey,
    required L10nKey labelKey,
    required int? milli,
    required int defaultMilli,
    required double min,
    required double max,
    required ValueChanged<int?> onChanged,
  }) {
    final val = (milli ?? defaultMilli) / 1000.0;
    final label = l10n.t(labelKey);
    return SettingsToggleRow(
      anchorKey: anchorKey,
      label: label,
      description: milli != null
          ? val.toStringAsFixed(2)
          : l10n.t(L10nKey.settingsAssistantsModelDefaultNotSent),
      value: milli != null,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onChanged: (on) => setState(() => onChanged(on ? defaultMilli : null)),
      bottom: milli != null
          ? BistreSlider(
              value: val,
              min: min,
              max: max,
              step: 0.05,
              semanticsLabel: label,
              onChanged: (v) => setState(() => onChanged((v * 1000).round())),
            )
          : null,
    );
  }

  Widget _buildEditor(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.inlineModal) ...[
          SettingsPageHeader(
            title: _creating
                ? l10n.t(L10nKey.settingsAssistantsCreateTitle)
                : l10n.t(L10nKey.settingsAssistantsEditTitle),
          ),
          const SizedBox(height: BistreSpacing.s16),
        ],
        if (widget.inlineModal ? _confirmDiscard : _isDirty)
          SettingsDirtyBar(
            onSave: () => unawaited(_save()),
            onDiscard: widget.inlineModal
                ? () => ctrl.closeInlineEditor(project: false)
                : () {
                    final cur = _selectedAssistant(ctrl);
                    if (cur != null) setState(() => _loadAssistant(cur));
                  },
          ),
        // The page title names this card; no heading repeats it.
        BistreSettingsSection(
          children: [
            SettingsInputRow(
              anchorKey: 'assistants.name',
              label: l10n.t(L10nKey.settingsAssistantsNameLabel),
              controller: _ctrl(_AssistantField.name),
              focusNode: _node(_AssistantField.name),
              placeholder: l10n.t(L10nKey.settingsAssistantsNamePlaceholder),
              errorText: _nameRequiredError
                  ? l10n.t(L10nKey.diagValidationInvalidInput)
                  : null,
              onChanged: (_) => setState(() {
                if (_nameRequiredError &&
                    _ctrl(_AssistantField.name).text.trim().isNotEmpty) {
                  _nameRequiredError = false;
                }
              }),
              onSubmitted: () => unawaited(_save()),
            ),
            SettingsInputRow(
              anchorKey: 'assistants.subtitle',
              label: l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
              controller: _ctrl(_AssistantField.subtitle),
              focusNode: _node(_AssistantField.subtitle),
              placeholder: l10n.t(
                L10nKey.settingsAssistantsSubtitlePlaceholder,
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (!widget.inlineModal)
              AssistantIconPickerRow(
                iconSlug: _iconSlug,
                open: _iconPickerOpen,
                emojiController: _ctrl(_AssistantField.emoji),
                emojiFocusNode: _node(_AssistantField.emoji),
                onToggleOpen: () =>
                    setState(() => _iconPickerOpen = !_iconPickerOpen),
                onSelectPreset: _selectPresetIcon,
                onEmojiChanged: _setEmojiIcon,
              ),
            SettingsInputRow(
              anchorKey: widget.inlineModal ? null : 'assistants.instructions',
              label: l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
              controller: _ctrl(_AssistantField.prompt),
              focusNode: _node(_AssistantField.prompt),
              placeholder: l10n.t(L10nKey.settingsAssistantsPromptPlaceholder),
              maxLines: widget.inlineModal ? 5 : 6,
              minLines: widget.inlineModal ? 3 : 1,
              onChanged: (_) => setState(() => _confirmDiscard = false),
            ),
            if (!widget.inlineModal) ...[
              BistreSettingRow(
                anchorKey: 'assistants.presets',
                label: l10n.t(L10nKey.settingsPresetsLabel),
                bottom: PromptPresetsRow(
                  controller: ctrl,
                  prompt: _ctrl(_AssistantField.prompt),
                ),
              ),
              SettingsInputRow(
                anchorKey: 'assistants.greeting',
                label: l10n.t(L10nKey.settingsAssistantsGreeting),
                description: l10n.t(L10nKey.settingsAssistantsGreetingHint),
                controller: _ctrl(_AssistantField.greeting),
                focusNode: _node(_AssistantField.greeting),
                placeholder: l10n.t(
                  L10nKey.settingsAssistantsGreetingPlaceholder,
                ),
                maxLines: 4,
              ),
            ],
          ],
        ),
        const SizedBox(height: BistreSpacing.s16),
        BistreSettingsSection(
          title: l10n.t(L10nKey.chatInspectorTitle),
          children: [
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
              bottom: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SettingsOptionTile(
                    label: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
                    selected: _defaultProviderId.isEmpty,
                    onTap: () => setState(() => _defaultProviderId = ''),
                  ),
                  for (final p in ctrl.providers)
                    SettingsOptionTile(
                      label: p.name,
                      leading: providerLabIcon(p, size: 15),
                      selected: _defaultProviderId == p.id,
                      onTap: () => setState(() => _defaultProviderId = p.id),
                    ),
                ],
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsDefaultModel),
              bottom: ModelPickerField(
                controller: ctrl,
                providerId: _defaultProviderId,
                textController: _ctrl(_AssistantField.model),
                focusNode: _node(_AssistantField.model),
                placeholder: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
                semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultModel),
                onSelectedModel: (id) =>
                    setState(() => _ctrl(_AssistantField.model).text = id),
              ),
            ),
            if (!widget.inlineModal) ...[
              _milliSliderRow(
                l10n,
                ctrl,
                anchorKey: 'assistants.temperature',
                labelKey: L10nKey.settingsAssistantsTemperature,
                milli: _temperatureMilli,
                defaultMilli: 700,
                min: 0.0,
                max: 2.0,
                onChanged: (v) => _temperatureMilli = v,
              ),
              SettingsInputRow(
                anchorKey: 'assistants.max_tokens',
                label: l10n.t(L10nKey.settingsAssistantsMaxTokens),
                controller: _ctrl(_AssistantField.maxTokens),
                focusNode: _node(_AssistantField.maxTokens),
                placeholder: l10n.t(L10nKey.settingsAssistantsParamsDefault),
                errorText: _maxTokensError
                    ? l10n.t(L10nKey.settingsModelInvalidLimit)
                    : null,
                onChanged: (_) => setState(() {
                  if (_maxTokensError) _maxTokensError = false;
                }),
              ),
              _milliSliderRow(
                l10n,
                ctrl,
                anchorKey: 'assistants.top_p',
                labelKey: L10nKey.settingsAssistantsTopP,
                milli: _topPMilli,
                defaultMilli: 950,
                min: 0.05,
                max: 1.0,
                onChanged: (v) => _topPMilli = v,
              ),
            ],
          ],
        ),
        if (!widget.inlineModal) ...[
          const SizedBox(height: BistreSpacing.s16),
          AssistantToolsSection(
            value: _toolConfig,
            globalTrustPreset: ctrl.settings.trustPreset,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (next) => setState(() => _toolConfig = next),
          ),
          const SizedBox(height: BistreSpacing.s8),
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              vertical: BistreSpacing.s8,
            ),
            child: _buildActionBar(theme, l10n, ctrl),
          ),
        ],
      ],
    );
  }

  Widget _buildActionBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => BistreActionBar(
    primary: EngravedButton(
      label: _creating
          ? l10n.t(L10nKey.settingsAssistantsCreateAction)
          : l10n.t(L10nKey.settingsAssistantsSaveAction),
      primary: true,
      onPressed: () => unawaited(_save()),
    ),
    secondary: [
      if (widget.inlineModal)
        EngravedButton(
          label: l10n.t(L10nKey.threadCancel),
          onPressed: ctrl.dismissAssistantEditor,
        ),
      if (!widget.inlineModal && !_creating && _selectedId != null)
        EngravedButton(
          label: l10n.t(L10nKey.settingsAssistantsDuplicate),
          icon: BistreUiIcon.copy,
          iconSize: 13,
          onPressed: () async {
            final source = _selectedAssistant(ctrl);
            if (source == null) return;
            final ok = await ctrl.duplicateAssistant(
              source.id,
              l10n.t(L10nKey.settingsAssistantsCopyName, <String, Object?>{
                'name': source.name,
              }),
            );
            final copy = ctrl.activeAssistant;
            if (ok && mounted && copy != null) {
              setState(() => _loadAssistant(copy));
            }
          },
        ),
      if (!widget.inlineModal &&
          !_creating &&
          _selectedId != null &&
          ctrl.assistants.length > 1)
        EngravedButton(
          label: l10n.t(L10nKey.settingsAssistantsDeleteAction),
          icon: BistreUiIcon.trash,
          iconSize: 13,
          iconColor: theme.statusErr,
          onPressed: () async {
            final ok = await ctrl.deleteAssistant(_selectedId!);
            if (ok && mounted && ctrl.assistants.isNotEmpty) {
              setState(() {
                _loadAssistant(ctrl.assistants.first);
                _mobileShowingDetail = false;
              });
            }
          },
        ),
    ],
  );
}
