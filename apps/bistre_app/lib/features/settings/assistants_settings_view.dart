import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/bistre_controls.dart';
import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/ink_primitives.dart';
import '../../design/press_feedback.dart';
import '../../design/smooth_scroll.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/folio_controller.dart';
import 'assistant_tools_section.dart';
import 'model_picker_field.dart';
import 'prompt_presets_row.dart';

/// Clean Assistants Studio: ZERO hardcoded mode pills (`Chat | Code | Write | Translate`).
/// Supports Name, Description, Optional Icon, System Prompt, Default Provider & Model,
/// and optional Generation Defaults (Temperature, Max Output Tokens, Top-P).
class AssistantsSettingsView extends StatefulWidget {
  const AssistantsSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<AssistantsSettingsView> createState() => _AssistantsSettingsViewState();
}

class _AssistantsSettingsViewState extends State<AssistantsSettingsView> {
  String? _selectedId;
  bool _creating = false;
  bool _mobileShowingDetail = false;
  bool _lastWide = true;
  bool _iconPickerOpen = false;
  bool _nameRequiredError = false;

  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _subtitleCtrl = TextEditingController();
  final TextEditingController _promptCtrl = TextEditingController();
  final TextEditingController _greetingCtrl = TextEditingController();
  final FocusNode _greetingFocus = FocusNode();
  final TextEditingController _modelCtrl = TextEditingController();
  final TextEditingController _maxTokensCtrl = TextEditingController();
  final TextEditingController _emojiCtrl = TextEditingController();
  final FocusNode _nameFocus = FocusNode();
  final FocusNode _subtitleFocus = FocusNode();
  final FocusNode _promptFocus = FocusNode();
  final FocusNode _modelFocus = FocusNode();
  final FocusNode _maxTokensFocus = FocusNode();
  final FocusNode _emojiFocus = FocusNode();

  String _iconSlug = '';
  String _defaultProviderId = '';
  int? _temperatureMilli;
  int? _topPMilli;
  AssistantToolConfig _toolConfig = AssistantToolConfig.empty;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    widget.onRegisterBackHandler?.call(_handleMobileBack);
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
    if (widget.controller.assistants.isNotEmpty) {
      _loadAssistant(widget.controller.assistants.first);
    } else {
      _startNew();
      _mobileShowingDetail = true;
    }
  }

  @override
  void didUpdateWidget(covariant AssistantsSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    if (oldWidget.onRegisterBackHandler != widget.onRegisterBackHandler) {
      oldWidget.onRegisterBackHandler?.call(null);
      widget.onRegisterBackHandler?.call(_handleMobileBack);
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

  void _onControllerChanged() {
    if (!mounted || _creating || _selectedId == null) return;
    final list = widget.controller.assistants;
    if (!list.any((a) => a.id == _selectedId) && list.isNotEmpty) {
      setState(() => _loadAssistant(list.first));
    }
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    widget.controller.removeListener(_onControllerChanged);
    _nameCtrl.dispose();
    _subtitleCtrl.dispose();
    _promptCtrl.dispose();
    _greetingCtrl.dispose();
    _greetingFocus.dispose();
    _modelCtrl.dispose();
    _maxTokensCtrl.dispose();
    _emojiCtrl.dispose();
    _nameFocus.dispose();
    _subtitleFocus.dispose();
    _promptFocus.dispose();
    _modelFocus.dispose();
    _maxTokensFocus.dispose();
    _emojiFocus.dispose();
    super.dispose();
  }

  void _loadAssistant(EngineAssistant a) {
    _selectedId = a.id;
    _creating = false;
    _iconPickerOpen = false;
    _nameRequiredError = false;
    _nameCtrl.text = a.name;
    _subtitleCtrl.text = a.roleSubtitle;
    _promptCtrl.text = a.systemPrompt;
    _greetingCtrl.clear();
    unawaited(_loadGreeting(a.id));
    _iconSlug = a.iconSlug;
    _emojiCtrl.text = AssistantIcon.emojiFromSlug(a.iconSlug) ?? '';
    _defaultProviderId = a.defaultProviderId;
    _modelCtrl.text = a.defaultModelId;
    _temperatureMilli = a.temperatureMilli;
    _topPMilli = a.topPMilli;
    _maxTokensCtrl.text = a.maxOutputTokens?.toString() ?? '';
    _toolConfig = widget.controller.assistantToolsFor(a.id);
  }

  void _startNew() {
    _selectedId = null;
    _creating = true;
    _iconPickerOpen = false;
    _nameRequiredError = false;
    _nameCtrl.clear();
    _subtitleCtrl.clear();
    _promptCtrl.clear();
    _greetingCtrl.clear();
    _emojiCtrl.clear();
    _iconSlug = '';
    _defaultProviderId = '';
    _modelCtrl.clear();
    _temperatureMilli = null;
    _topPMilli = null;
    _maxTokensCtrl.clear();
    _toolConfig = AssistantToolConfig.empty;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _nameFocus.requestFocus();
    });
  }

  void _setEmojiIcon(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      setState(() => _iconSlug = '');
      return;
    }
    final first = trimmed.characters.first;
    final nextSlug = 'emoji:$first';
    setState(() => _iconSlug = nextSlug);
    if (!_emojiCtrl.value.composing.isValid && _emojiCtrl.text != first) {
      _emojiCtrl.value = TextEditingValue(
        text: first,
        selection: TextSelection.collapsed(offset: first.length),
      );
    }
  }

  /// Fills the opening message field when [assistantId] is still the one shown.
  Future<void> _loadGreeting(String assistantId) async {
    final text = await widget.controller.assistantGreeting(assistantId);
    if (mounted &&
        _selectedId == assistantId &&
        _greetingCtrl.text.isEmpty &&
        !_greetingCtrl.value.composing.isValid) {
      _greetingCtrl.text = text;
    }
  }

  Future<void> _save() async {
    final ctrl = widget.controller;
    final name = _nameCtrl.text;
    if (name.trim().isEmpty) {
      setState(() => _nameRequiredError = true);
      _nameFocus.requestFocus();
      return;
    }
    if (_nameRequiredError) {
      setState(() => _nameRequiredError = false);
    }
    // Snapshot form values before any await so rapid switching never mixes two assistants.
    final selectedId = _selectedId;
    final creating = _creating || selectedId == null;
    final subtitle = _subtitleCtrl.text;
    final prompt = _promptCtrl.text;
    final greeting = _greetingCtrl.text;
    final iconSlug = _iconSlug;
    final defaultProviderId = _defaultProviderId;
    final defaultModelId = _modelCtrl.text.trim();
    final temperatureMilli = _temperatureMilli;
    final topPMilli = _topPMilli;
    final rawMaxTokens = int.tryParse(_maxTokensCtrl.text.trim());
    final parsedMaxTokens = rawMaxTokens != null && rawMaxTokens > 0
        ? rawMaxTokens
        : null;
    final toolConfig = _toolConfig;
    if (creating) {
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
      if (ok && mounted && ctrl.assistants.isNotEmpty) {
        final created = ctrl.assistants.last;
        await ctrl.setAssistantGreeting(created.id, greeting);
        if (!toolConfig.isEmpty) {
          await ctrl.saveAssistantTools(created.id, toolConfig);
        }
        if (mounted) setState(() => _loadAssistant(created));
      }
      return;
    }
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
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 680;
        _lastWide = wide;
        final listPane = _buildList(theme, l10n, ctrl, phone: !wide);
        final editorPane = _buildEditor(theme, l10n, ctrl);

        if (!wide) {
          final showDetailOnly =
              ctrl.assistants.isEmpty || _creating || _mobileShowingDetail;
          if (!showDetailOnly) {
            return SmoothScrollable(
              builder: (_, scroll) => ListView(
                controller: scroll,
                padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
                children: [listPane],
              ),
            );
          }
          return SmoothScrollable(
            builder: (_, scroll) => ListView(
              controller: scroll,
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
              children: [
                if (ctrl.assistants.isNotEmpty) ...[
                  Row(
                    children: [
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsTabAssistants),
                        compact: true,
                        leading: BistreIcon(
                          BistreUiIcon.arrowBack,
                          size: 13,
                          color: theme.inkPrimary,
                        ),
                        onPressed: () => setState(() {
                          _creating = false;
                          _mobileShowingDetail = false;
                        }),
                      ),
                    ],
                  ),
                  const SizedBox(height: BistreSpacing.s12),
                ],
                editorPane,
              ],
            ),
          );
        }

        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 248,
              child: SmoothScrollable(
                builder: (_, scroll) => ListView(
                  controller: scroll,
                  padding: const EdgeInsetsDirectional.fromSTEB(16, 18, 12, 24),
                  children: [listPane],
                ),
              ),
            ),
            const FolioDivider(vertical: true),
            Expanded(
              child: SmoothScrollable(
                builder: (_, scroll) => ListView(
                  controller: scroll,
                  padding: settingsPagePadding(context, top: 22, bottom: 36),
                  children: [editorPane],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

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
          leading: BistreIcon(
            BistreUiIcon.plus,
            size: 14,
            color: (_creating && !phone)
                ? theme.onAccentWax
                : theme.accentBrass,
          ),
          onPressed: () => setState(() {
            _startNew();
            _mobileShowingDetail = true;
          }),
        ),
        const SizedBox(height: BistreSpacing.s12),
        if (phone && ctrl.assistants.isNotEmpty)
          BistreSettingsSection(
            children: [
              for (final a in ctrl.assistants)
                _AssistantListTile(
                  assistant: a,
                  selected: false,
                  cardRow: true,
                  onTap: () => setState(() {
                    _loadAssistant(a);
                    _mobileShowingDetail = true;
                  }),
                ),
            ],
          )
        else
          for (final a in ctrl.assistants) ...[
            _AssistantListTile(
              assistant: a,
              selected: !_creating && _selectedId == a.id,
              onTap: () => setState(() => _loadAssistant(a)),
            ),
            const SizedBox(height: 4),
          ],
      ],
    );
  }

  Widget _buildEditor(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tempVal = (_temperatureMilli ?? 700) / 1000.0;
    final topPVal = (_topPMilli ?? 1000) / 1000.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          _creating
              ? l10n.t(L10nKey.settingsAssistantsCreateTitle)
              : l10n.t(L10nKey.settingsAssistantsEditTitle),
          role: InkTextRole.titleLarge,
        ),
        const SizedBox(height: BistreSpacing.s16),
        // The page title names this card; no heading repeats it.
        BistreSettingsSection(
          children: [
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsNameLabel),
              bottom: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  QuillInput(
                    controller: _nameCtrl,
                    focusNode: _nameFocus,
                    placeholder: l10n.t(
                      L10nKey.settingsAssistantsNamePlaceholder,
                    ),
                    maxLines: 1,
                    submitOnEnter: false,
                    onChanged: (_) {
                      if (_nameRequiredError &&
                          _nameCtrl.text.trim().isNotEmpty) {
                        setState(() => _nameRequiredError = false);
                      }
                    },
                    onSubmitted: () => unawaited(_save()),
                  ),
                  if (_nameRequiredError) ...[
                    const SizedBox(height: 6),
                    InkText(
                      l10n.t(L10nKey.diagValidationInvalidInput),
                      role: InkTextRole.captionMeta,
                      color: theme.statusErr,
                    ),
                  ],
                ],
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
              bottom: QuillInput(
                controller: _subtitleCtrl,
                focusNode: _subtitleFocus,
                placeholder: l10n.t(
                  L10nKey.settingsAssistantsSubtitlePlaceholder,
                ),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsIconLabel),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AssistantIcon(
                    iconSlug: _iconSlug,
                    size: 18,
                    color: theme.accentBrass,
                  ),
                  const SizedBox(width: 8),
                  BistreIconButton(
                    icon: _iconPickerOpen
                        ? BistreUiIcon.chevronUp
                        : BistreUiIcon.chevronDown,
                    semanticsLabel: l10n.t(L10nKey.settingsAssistantsIconLabel),
                    onPressed: () =>
                        setState(() => _iconPickerOpen = !_iconPickerOpen),
                  ),
                ],
              ),
              bottom: _iconPickerOpen
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: EngravedButton(
                            label: l10n.t(
                              L10nKey.settingsAssistantsParamsDefault,
                            ),
                            compact: true,
                            onPressed: _iconSlug.isEmpty
                                ? null
                                : () => setState(() {
                                    _iconSlug = '';
                                    _emojiCtrl.clear();
                                  }),
                          ),
                        ),
                        const SizedBox(height: BistreSpacing.s8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            for (final preset in AssistantPresetIcon.values)
                              _AssistantIconTile(
                                semanticsLabel: preset.label,
                                selected: _iconSlug == preset.storedSlug,
                                onTap: () => setState(() {
                                  _iconSlug = preset.storedSlug;
                                  _emojiCtrl.clear();
                                }),
                                child: AssistantIcon(
                                  iconSlug: preset.storedSlug,
                                  size: 18,
                                  color: _iconSlug == preset.storedSlug
                                      ? theme.accentBrass
                                      : theme.inkPrimary,
                                ),
                              ),
                            for (final entry in LabIconCatalog.all.take(12))
                              _AssistantIconTile(
                                semanticsLabel: entry.displayName,
                                selected: _iconSlug == entry.slug,
                                onTap: () => setState(() {
                                  _iconSlug = entry.slug;
                                  _emojiCtrl.clear();
                                }),
                                child: LabIcon(iconSlug: entry.slug, size: 18),
                              ),
                          ],
                        ),
                        const SizedBox(height: BistreSpacing.s12),
                        InkText(
                          l10n.t(L10nKey.settingsAssistantCustomEmoji),
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                        ),
                        const SizedBox(height: 6),
                        SizedBox(
                          width: 220,
                          child: QuillInput(
                            controller: _emojiCtrl,
                            focusNode: _emojiFocus,
                            placeholder: l10n.t(
                              L10nKey.settingsAssistantCustomEmojiPlaceholder,
                            ),
                            semanticsLabel: l10n.t(
                              L10nKey.settingsAssistantCustomEmoji,
                            ),
                            maxLines: 1,
                            compact: true,
                            submitOnEnter: false,
                            onChanged: _setEmojiIcon,
                            onSubmitted: () {},
                          ),
                        ),
                      ],
                    )
                  : null,
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
              bottom: QuillInput(
                controller: _promptCtrl,
                focusNode: _promptFocus,
                placeholder: l10n.t(
                  L10nKey.settingsAssistantsPromptPlaceholder,
                ),
                maxLines: 6,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsPresetsLabel),
              bottom: PromptPresetsRow(controller: ctrl, prompt: _promptCtrl),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsGreeting),
              description: l10n.t(L10nKey.settingsAssistantsGreetingHint),
              bottom: QuillInput(
                controller: _greetingCtrl,
                focusNode: _greetingFocus,
                placeholder: l10n.t(
                  L10nKey.settingsAssistantsGreetingPlaceholder,
                ),
                maxLines: 4,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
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
                  _ProviderBindingOption(
                    label: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
                    selected: _defaultProviderId.isEmpty,
                    onTap: () => setState(() => _defaultProviderId = ''),
                  ),
                  for (final p in ctrl.providers)
                    _ProviderBindingOption(
                      label: p.name,
                      leading: LabIcon(
                        iconSlug: p.iconSlug,
                        customIconPath: p.customIconPath,
                        dialect: p.dialect,
                        providerName: p.name,
                        size: 15,
                      ),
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
                textController: _modelCtrl,
                focusNode: _modelFocus,
                placeholder: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
                onSelectedModel: (id) => setState(() => _modelCtrl.text = id),
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsTemperature),
              description: _temperatureMilli != null
                  ? tempVal.toStringAsFixed(2)
                  : l10n.t(L10nKey.settingsAssistantsModelDefaultNotSent),
              trailing: BistreSwitch(
                value: _temperatureMilli != null,
                semanticsLabel: l10n.t(L10nKey.settingsAssistantsTemperature),
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onChanged: (enabled) =>
                    setState(() => _temperatureMilli = enabled ? 700 : null),
              ),
              bottom: _temperatureMilli != null
                  ? BistreSlider(
                      value: tempVal,
                      min: 0.0,
                      max: 2.0,
                      step: 0.05,
                      semanticsLabel: l10n.t(
                        L10nKey.settingsAssistantsTemperature,
                      ),
                      onChanged: (v) => setState(
                        () => _temperatureMilli = (v * 1000).round(),
                      ),
                    )
                  : null,
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsMaxTokens),
              bottom: QuillInput(
                controller: _maxTokensCtrl,
                focusNode: _maxTokensFocus,
                placeholder: l10n.t(L10nKey.settingsAssistantsParamsDefault),
                maxLines: 1,
                submitOnEnter: false,
                onSubmitted: () {},
              ),
            ),
            BistreSettingRow(
              label: l10n.t(L10nKey.settingsAssistantsTopP),
              description: _topPMilli != null
                  ? topPVal.toStringAsFixed(2)
                  : l10n.t(L10nKey.settingsAssistantsModelDefaultNotSent),
              trailing: BistreSwitch(
                value: _topPMilli != null,
                semanticsLabel: l10n.t(L10nKey.settingsAssistantsTopP),
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onChanged: (enabled) =>
                    setState(() => _topPMilli = enabled ? 950 : null),
              ),
              bottom: _topPMilli != null
                  ? BistreSlider(
                      value: topPVal,
                      min: 0.05,
                      max: 1.0,
                      step: 0.05,
                      semanticsLabel: l10n.t(L10nKey.settingsAssistantsTopP),
                      onChanged: (v) =>
                          setState(() => _topPMilli = (v * 1000).round()),
                    )
                  : null,
            ),
          ],
        ),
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
          child: BistreActionBar(
            primary: EngravedButton(
              label: _creating
                  ? l10n.t(L10nKey.settingsAssistantsCreateAction)
                  : l10n.t(L10nKey.settingsAssistantsSaveAction),
              primary: true,
              onPressed: () => unawaited(_save()),
            ),
            secondary: [
              if (!_creating && _selectedId != null)
                EngravedButton(
                  label: l10n.t(L10nKey.settingsAssistantsDuplicate),
                  leading: BistreIcon(
                    BistreUiIcon.copy,
                    size: 13,
                    color: theme.inkSecondary,
                  ),
                  onPressed: () async {
                    final source = ctrl.assistants
                        .where((a) => a.id == _selectedId)
                        .firstOrNull;
                    if (source == null) return;
                    final ok = await ctrl.duplicateAssistant(
                      source.id,
                      l10n.t(
                        L10nKey.settingsAssistantsCopyName,
                        <String, Object?>{'name': source.name},
                      ),
                    );
                    final copy = ctrl.activeAssistant;
                    if (ok && mounted && copy != null) {
                      setState(() => _loadAssistant(copy));
                    }
                  },
                ),
              if (!_creating &&
                  _selectedId != null &&
                  ctrl.assistants.length > 1)
                EngravedButton(
                  label: l10n.t(L10nKey.settingsAssistantsDeleteAction),
                  leading: BistreIcon(
                    BistreUiIcon.trash,
                    size: 13,
                    color: theme.statusErr,
                  ),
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
          ),
        ),
      ],
    );
  }
}

class _AssistantIconTile extends StatefulWidget {
  const _AssistantIconTile({
    required this.semanticsLabel,
    required this.selected,
    required this.onTap,
    required this.child,
  });

  final String semanticsLabel;
  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<_AssistantIconTile> createState() => _AssistantIconTileState();
}

class _AssistantIconTileState extends State<_AssistantIconTile> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.semanticsLabel,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap();
              return null;
            },
          ),
        },
        child: TapTargetExpander(
          minSize: minTapTarget,
          child: PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: SizedBox.square(
                dimension: 36,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: widget.selected
                        ? theme.bgSurface
                        : (_hovered ? theme.hoverTint : theme.bgCanvas),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: _focused || widget.selected
                          ? theme.accentBrass
                          : theme.borderHairline,
                      width: _focused ? 2.0 : (widget.selected ? 1.5 : 1.0),
                    ),
                  ),
                  child: Center(child: widget.child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AssistantListTile extends StatefulWidget {
  const _AssistantListTile({
    required this.assistant,
    required this.selected,
    required this.onTap,
    this.cardRow = false,
  });

  final EngineAssistant assistant;
  final bool selected;
  final VoidCallback onTap;
  final bool cardRow;

  @override
  State<_AssistantListTile> createState() => _AssistantListTileState();
}

class _AssistantListTileState extends State<_AssistantListTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final a = widget.assistant;
    return RepaintBoundary(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: PressableArea(
            label: a.name,
            borderRadius: BorderRadius.circular(10),
            onPressed: widget.onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.cardRow
                    ? (_hovered ? theme.hoverTint : null)
                    : widget.selected
                    ? theme.bgElevated
                    : (_hovered ? theme.hoverTint : null),
                borderRadius: widget.cardRow
                    ? BorderRadius.zero
                    : BorderRadius.circular(10),
                border: !widget.cardRow && widget.selected
                    ? Border.all(color: theme.borderHairline)
                    : null,
                boxShadow: !widget.cardRow && widget.selected
                    ? theme.cardShadow
                    : null,
              ),
              child: Padding(
                padding: EdgeInsetsDirectional.symmetric(
                  horizontal: widget.cardRow ? BistreSpacing.s16 : 10,
                  vertical: widget.cardRow ? 12 : 9,
                ),
                child: Row(
                  children: [
                    AssistantIcon(
                      iconSlug: a.iconSlug,
                      size: 17,
                      color: widget.selected || widget.cardRow
                          ? theme.accentBrass
                          : theme.inkSecondary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkText(
                            a.name,
                            role: widget.selected || widget.cardRow
                                ? InkTextRole.labelStrong
                                : InkTextRole.bodyCompact,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (a.roleSubtitle.isNotEmpty)
                            InkText(
                              a.roleSubtitle,
                              role: InkTextRole.captionMeta,
                              color: theme.inkMuted,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                      ),
                    ),
                    if (widget.cardRow) ...[
                      const SizedBox(width: 8),
                      BistreIcon(
                        BistreUiIcon.chevronEnd,
                        size: 13,
                        color: theme.inkMuted,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProviderBindingOption extends StatefulWidget {
  const _ProviderBindingOption({
    required this.label,
    required this.selected,
    required this.onTap,
    this.leading,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget? leading;

  @override
  State<_ProviderBindingOption> createState() => _ProviderBindingOptionState();
}

class _ProviderBindingOptionState extends State<_ProviderBindingOption> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: PressFeedback(
        pressScale: kRowPressScale,
        hoverScale: 1,
        child: PressableArea(
          label: widget.label,
          onPressed: widget.onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: widget.selected || _hovered ? theme.hoverTint : null,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 10,
                vertical: 7,
              ),
              child: Row(
                children: [
                  if (widget.leading != null) ...[
                    widget.leading!,
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: InkText(
                      widget.label,
                      role: InkTextRole.bodyCompact,
                      color: widget.selected
                          ? theme.inkPrimary
                          : theme.inkSecondary,
                    ),
                  ),
                  if (widget.selected)
                    BistreIcon(
                      BistreUiIcon.check,
                      size: 13,
                      color: theme.accentBrass,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
