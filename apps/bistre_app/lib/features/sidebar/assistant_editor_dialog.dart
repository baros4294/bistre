import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_status_mark.dart';
import '../../design/controls/bistre_two_press_confirm.dart';
import '../../design/overlays/bistre_modal_dialog.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';

/// Pure-Widgets modal dialog for creating or editing a custom assistant.
class AssistantEditorDialog extends StatefulWidget {
  const AssistantEditorDialog({
    super.key,
    required this.controller,
    required this.onClose,
    this.initial,
  });

  final FolioController controller;
  final VoidCallback onClose;
  final EngineAssistant? initial;

  @override
  State<AssistantEditorDialog> createState() => _AssistantEditorDialogState();
}

class _AssistantEditorDialogState extends State<AssistantEditorDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initial?.name ?? '',
  );
  late final TextEditingController _subtitle = TextEditingController(
    text: widget.initial?.roleSubtitle ?? '',
  );
  late final TextEditingController _prompt = TextEditingController(
    text: widget.initial?.systemPrompt ?? '',
  );
  late final TextEditingController _model = TextEditingController(
    text: widget.initial?.defaultModelId ?? '',
  );
  late final TextEditingController _temp = TextEditingController(
    text: _formatMilli(widget.initial?.temperatureMilli),
  );
  late final TextEditingController _maxTokens = TextEditingController(
    text: widget.initial?.maxOutputTokens?.toString() ?? '',
  );
  late final TextEditingController _topP = TextEditingController(
    text: _formatMilli(widget.initial?.topPMilli),
  );
  final List<FocusNode> _focus = List<FocusNode>.generate(
    7,
    (_) => FocusNode(),
  );
  late String _providerId = _initialProviderId();
  bool _saving = false;
  bool _saveFailed = false;

  bool get _isEdit => widget.initial != null;

  String _initialProviderId() {
    final saved = widget.initial?.defaultProviderId ?? '';
    if (saved.isEmpty) return '';
    final exists = widget.controller.providers.any((p) => p.id == saved);
    return exists ? saved : '';
  }

  static String _formatMilli(int? milli) {
    if (milli == null) return '';
    final raw = (milli / 1000.0).toStringAsFixed(2);
    return raw.replaceFirst(RegExp(r'\.?0+$'), '');
  }

  static (bool valid, int? value) _parseDecimalMilli(
    String raw,
    double maxValue,
  ) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return (true, null);
    final parsed = double.tryParse(trimmed);
    if (parsed == null || !parsed.isFinite || parsed < 0 || parsed > maxValue) {
      return (false, null);
    }
    return (true, (parsed * 1000).round());
  }

  static (bool valid, int? value) _parsePositiveInt(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return (true, null);
    final parsed = int.tryParse(trimmed);
    if (parsed == null || parsed <= 0) return (false, null);
    return (true, parsed);
  }

  bool get _canSave =>
      _name.text.trim().isNotEmpty &&
      _parseDecimalMilli(_temp.text, 2.0).$1 &&
      _parsePositiveInt(_maxTokens.text).$1 &&
      _parseDecimalMilli(_topP.text, 1.0).$1;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.first.requestFocus();
    });
  }

  @override
  void dispose() {
    for (final ChangeNotifier n in [
      _name,
      _subtitle,
      _prompt,
      _model,
      _temp,
      _maxTokens,
      _topP,
      ..._focus,
    ]) {
      n.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_canSave || _saving) return;
    final (_, tempMilli) = _parseDecimalMilli(_temp.text, 2.0);
    final (_, maxTokens) = _parsePositiveInt(_maxTokens.text);
    final (_, topPMilli) = _parseDecimalMilli(_topP.text, 1.0);
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      final existing = widget.initial;
      if (existing != null) {
        ok = await widget.controller.updateAssistant(
          assistantId: existing.id,
          name: _name.text.trim(),
          roleSubtitle: _subtitle.text.trim(),
          systemPrompt: _prompt.text.trim(),
          defaultProviderId: _providerId,
          defaultModelId: _model.text.trim(),
          temperatureMilli: tempMilli,
          clearTemperature: tempMilli == null,
          maxOutputTokens: maxTokens,
          clearMaxOutputTokens: maxTokens == null,
          topPMilli: topPMilli,
          clearTopP: topPMilli == null,
        );
      } else {
        ok = await widget.controller.createCustomAssistant(
          name: _name.text.trim(),
          roleSubtitle: _subtitle.text.trim(),
          systemPrompt: _prompt.text.trim(),
          defaultProviderId: _providerId,
          defaultModelId: _model.text.trim(),
          temperatureMilli: tempMilli,
          maxOutputTokens: maxTokens,
          topPMilli: topPMilli,
        );
      }
    } finally {
      if (mounted) {
        setState(() => (_saving = false, _saveFailed = !ok));
        if (ok) widget.onClose();
      }
    }
  }

  Future<void> _duplicate(BistreLocalizationController l10n) async {
    final existing = widget.initial;
    if (existing == null || _saving) return;
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      final copyName = l10n.t(L10nKey.settingsAssistantsCopyName, {
        'name': existing.name,
      });
      ok = await widget.controller.duplicateAssistant(existing.id, copyName);
    } finally {
      if (mounted) {
        setState(() => (_saving = false, _saveFailed = !ok));
        if (ok) widget.onClose();
      }
    }
  }

  Future<void> _delete() async {
    final existing = widget.initial;
    if (existing == null || _saving) return;
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      ok = await widget.controller.deleteAssistant(existing.id);
    } finally {
      if (mounted) {
        setState(() => (_saving = false, _saveFailed = !ok));
        if (ok) widget.onClose();
      }
    }
  }

  Widget _field(
    BistreThemeData theme, {
    required Key inputKey,
    required String label,
    required String placeholder,
    required TextEditingController controller,
    required FocusNode focusNode,
    VoidCallback? onSubmitted,
    int minLines = 1,
    int maxLines = 1,
    bool submitOnEnter = true,
  }) => bistreColumn([
    InkText.label(label, color: theme.inkSecondary),
    QuillInput(
      key: inputKey,
      controller: controller,
      focusNode: focusNode,
      minLines: minLines,
      maxLines: maxLines,
      submitOnEnter: submitOnEnter,
      semanticsLabel: label,
      placeholder: placeholder,
      onChanged: (_) => setState(() {}),
      onSubmitted: onSubmitted ?? () {},
    ),
  ], spacing: BistreSpacing.s4);

  Widget _buildModelSection(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final providerOptions = <BistreDropdownOption<String>>[
      BistreDropdownOption<String>(
        value: '',
        label: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
      ),
      for (final p in widget.controller.providers)
        BistreDropdownOption<String>(value: p.id, label: p.name),
    ];
    return bistreColumn([
      bistreColumn([
        InkText.label(
          l10n.t(L10nKey.settingsAssistantsDefaultProvider),
          color: theme.inkSecondary,
        ),
        BistreDropdown<String>(
          key: const Key('assistant_editor_provider_dropdown'),
          expand: true,
          alignStart: true,
          semanticsLabel: l10n.t(L10nKey.settingsAssistantsDefaultProvider),
          options: providerOptions,
          selected: _providerId,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
          onSelected: (v) => setState(() => _providerId = v),
        ),
      ], spacing: BistreSpacing.s4),
      _field(
        theme,
        inputKey: const Key('assistant_editor_model_input'),
        label: l10n.t(L10nKey.settingsAssistantsDefaultModel),
        placeholder: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
        controller: _model,
        focusNode: _focus[3],
        onSubmitted: _focus[4].requestFocus,
      ),
      bistreRow(
        [
          _field(
            theme,
            inputKey: const Key('assistant_editor_temp_input'),
            label: l10n.t(L10nKey.settingsAssistantsTemperature),
            placeholder: l10n.t(L10nKey.settingsAssistantsParamsDefault),
            controller: _temp,
            focusNode: _focus[4],
            onSubmitted: _focus[5].requestFocus,
          ).exp,
          _field(
            theme,
            inputKey: const Key('assistant_editor_max_tokens_input'),
            label: l10n.t(L10nKey.settingsAssistantsMaxTokens),
            placeholder: l10n.t(L10nKey.settingsAssistantsParamsDefault),
            controller: _maxTokens,
            focusNode: _focus[5],
            onSubmitted: _focus[6].requestFocus,
          ).exp,
          _field(
            theme,
            inputKey: const Key('assistant_editor_top_p_input'),
            label: l10n.t(L10nKey.settingsAssistantsTopP),
            placeholder: l10n.t(L10nKey.settingsAssistantsParamsDefault),
            controller: _topP,
            focusNode: _focus[6],
            onSubmitted: () => unawaited(_submit()),
          ).exp,
        ],
        spacing: BistreSpacing.s8,
        max: true,
      ),
    ], spacing: BistreSpacing.s12);
  }

  Widget _buildFooter(BistreLocalizationController l10n) {
    final canDelete = _isEdit && widget.controller.assistants.length > 1;
    final secondaryActions = <Widget>[
      if (_isEdit)
        EngravedButton(
          key: const Key('assistant_editor_duplicate_btn'),
          label: l10n.t(L10nKey.settingsAssistantsDuplicate),
          compact: true,
          icon: BistreUiIcon.copy,
          onPressed: _saving ? null : () => unawaited(_duplicate(l10n)),
        ),
      if (canDelete)
        BistreTwoPressConfirmButton.labeled(
          key: const Key('assistant_editor_delete_btn'),
          icon: BistreUiIcon.trash,
          label: l10n.t(L10nKey.settingsAssistantsDeleteAction),
          confirmLabel: l10n.t(L10nKey.settingsAssistantsDeleteConfirm),
          enabled: !_saving,
          onConfirmed: () => unawaited(_delete()),
        ),
    ];
    final primaryActions = bistreRow([
      EngravedButton(
        key: const Key('assistant_editor_cancel_btn'),
        label: l10n.t(L10nKey.threadCancel),
        onPressed: _saving ? null : widget.onClose,
      ),
      EngravedButton(
        key: const Key('assistant_editor_save_btn'),
        label: l10n.t(
          _isEdit
              ? L10nKey.settingsAssistantsSaveAction
              : L10nKey.settingsAssistantsCreateAction,
        ),
        primary: true,
        onPressed: _canSave && !_saving ? () => unawaited(_submit()) : null,
      ),
    ], spacing: BistreSpacing.s8);

    return bistreWrap(
      [
        if (secondaryActions.isNotEmpty)
          bistreWrap(
            secondaryActions,
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s8,
          ),
        primaryActions,
      ],
      spacing: BistreSpacing.s12,
      runSpacing: BistreSpacing.s8,
      alignment: secondaryActions.isEmpty
          ? WrapAlignment.end
          : WrapAlignment.spaceBetween,
      center: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final titleKey = _isEdit
        ? L10nKey.settingsAssistantsEditTitle
        : L10nKey.settingsAssistantsCreateTitle;
    return BistreModalDialog(
      key: const Key('assistant_editor_dialog'),
      title: l10n.t(titleKey),
      icon: BistreUiIcon.assistant,
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: _saving ? null : widget.onClose,
      showDivider: true,
      maxWidth: 520,
      maxHeight: (MediaQuery.sizeOf(context).height - 64).clamp(320.0, 660.0),
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'assistant_editor_dialog',
      footer: _buildFooter(l10n),
      child: SingleChildScrollView(
        child: bistreColumn([
          _field(
            theme,
            inputKey: const Key('assistant_editor_name_input'),
            label: l10n.t(L10nKey.settingsAssistantsNameLabel),
            placeholder: l10n.t(L10nKey.settingsAssistantsNamePlaceholder),
            controller: _name,
            focusNode: _focus[0],
            onSubmitted: _focus[1].requestFocus,
          ),
          _field(
            theme,
            inputKey: const Key('assistant_editor_subtitle_input'),
            label: l10n.t(L10nKey.settingsAssistantsSubtitleLabel),
            placeholder: l10n.t(L10nKey.settingsAssistantsSubtitlePlaceholder),
            controller: _subtitle,
            focusNode: _focus[1],
            onSubmitted: _focus[2].requestFocus,
          ),
          _field(
            theme,
            inputKey: const Key('assistant_editor_prompt_input'),
            label: l10n.t(L10nKey.settingsAssistantsInstructionsLabel),
            placeholder: l10n.t(L10nKey.settingsAssistantsPromptPlaceholder),
            controller: _prompt,
            focusNode: _focus[2],
            minLines: 4,
            maxLines: 8,
            submitOnEnter: false,
          ),
          FolioSurface(child: _buildModelSection(theme, l10n)),
          if (_saveFailed)
            KeyedSubtree(
              key: const Key('assistant_editor_error_banner'),
              child: buildDiagnosticBannerSurface(
                theme,
                l10n,
                dotColor: theme.statusErr,
                message: l10n.t(L10nKey.diagStorageIoError),
                reduceMotionOverride: widget.controller.reduceMotionOverride,
                onDismiss: () => setState(() => _saveFailed = false),
              ),
            ),
        ], spacing: BistreSpacing.s12),
      ),
    );
  }
}
