import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'prompt_template_variables.dart';

Widget _promptDialogFrame(
  BuildContext context, {
  required Key key,
  required String title,
  required VoidCallback? onCancel,
  required Key primaryKey,
  required String primaryLabel,
  required VoidCallback? onPrimary,
  required bool reduceMotionOverride,
  required List<Widget> fields,
  String? footerHint,
}) {
  final l10n = BistreLocalizations.of(context);
  final theme = BistreTheme.of(context);
  return BistreModalDialog(
    key: key,
    title: title,
    closeLabel: l10n.t(L10nKey.shellClose),
    onClose: onCancel,
    maxWidth: 520,
    maxHeight: (MediaQuery.sizeOf(context).height - 64).clamp(280.0, 620.0),
    reduceMotionOverride: reduceMotionOverride,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: BistreSpacing.s16,
      children: [
        SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: BistreSpacing.s12,
            children: fields,
          ),
        ).flexible,
        Wrap(
          alignment: footerHint == null
              ? WrapAlignment.end
              : WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: BistreSpacing.s12,
          runSpacing: BistreSpacing.s8,
          children: [
            if (footerHint != null)
              InkText.caption(
                footerHint,
                key: const Key('prompt_dialog_keyboard_hint'),
                color: theme.inkMuted,
              ),
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: BistreSpacing.s8,
              children: [
                EngravedButton(
                  label: l10n.t(L10nKey.threadCancel),
                  onPressed: onCancel,
                ),
                EngravedButton(
                  key: primaryKey,
                  label: primaryLabel,
                  primary: true,
                  onPressed: onPrimary,
                ),
              ],
            ),
          ],
        ),
      ],
    ),
  );
}

Widget _labeledField(
  BistreThemeData theme, {
  required Key inputKey,
  required String label,
  required String placeholder,
  required TextEditingController controller,
  required FocusNode focusNode,
  required VoidCallback onSubmitted,
  ValueChanged<String>? onChanged,
  int minLines = 1,
  int maxLines = 1,
  bool submitOnEnter = true,
}) => Column(
  mainAxisSize: MainAxisSize.min,
  crossAxisAlignment: CrossAxisAlignment.stretch,
  spacing: BistreSpacing.s4,
  children: [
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
      onChanged: onChanged,
      onSubmitted: onSubmitted,
    ),
  ],
);

/// Pure-Widgets modal dialog for creating or editing a custom prompt template.
class PromptEditorDialog extends StatefulWidget {
  const PromptEditorDialog({
    super.key,
    this.initial,
    this.initialBody = '',
    required this.onSave,
    required this.onCancel,
    this.reduceMotionOverride = false,
  });

  final EnginePromptTemplate? initial;
  final String initialBody;
  final Future<bool> Function(EnginePromptTemplate) onSave;
  final VoidCallback onCancel;
  final bool reduceMotionOverride;

  @override
  State<PromptEditorDialog> createState() => _PromptEditorDialogState();
}

class _PromptEditorDialogState extends State<PromptEditorDialog> {
  late final TextEditingController _title, _tags, _body;
  final _focus = List<FocusNode>.generate(3, (_) => FocusNode());
  bool _saving = false, _saveFailed = false;

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    _title = TextEditingController(text: init?.title ?? '');
    _tags = TextEditingController(text: init?.tags.join(', ') ?? '');
    _body = TextEditingController(text: init?.body ?? widget.initialBody);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.first.requestFocus();
    });
  }

  @override
  void dispose() {
    for (final ChangeNotifier n in [_title, _tags, _body, ..._focus])
      n.dispose();
    super.dispose();
  }

  bool get _canSave =>
      _title.text.trim().isNotEmpty && _body.text.trim().isNotEmpty;

  Future<void> _submit() async {
    if (!_canSave || _saving) return;
    setState(() => (_saving = true, _saveFailed = false));
    var ok = false;
    try {
      final base = widget.initial;
      ok = await widget.onSave(
        EnginePromptTemplate(
          id: base?.id ?? '',
          title: _title.text.trim(),
          body: _body.text.trim(),
          tags: {
            for (final t in _tags.text.split(','))
              if (t.trim().isNotEmpty) t.trim().toLowerCase(),
          }.toList(growable: false),
          scope: base?.scope ?? 'user',
          createdAtMs: base?.createdAtMs ?? 0,
        ),
      );
    } finally {
      if (mounted) setState(() => (_saving = false, _saveFailed = !ok));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context),
        theme = BistreTheme.of(context);
    final isEdit = widget.initial != null && widget.initial!.id.isNotEmpty;
    return _promptDialogFrame(
      context,
      key: const Key('prompt_editor_dialog'),
      title: l10n.t(
        isEdit
            ? L10nKey.composerPromptsEditorEditTitle
            : L10nKey.composerPromptsEditorNewTitle,
      ),
      onCancel: _saving ? null : widget.onCancel,
      primaryKey: const Key('prompt_editor_save_btn'),
      primaryLabel: l10n.t(L10nKey.threadSave),
      onPrimary: _canSave && !_saving ? () => unawaited(_submit()) : null,
      reduceMotionOverride: widget.reduceMotionOverride,
      fields: [
        _labeledField(
          theme,
          inputKey: const Key('prompt_editor_title_input'),
          label: l10n.t(L10nKey.composerPromptsTitleLabel),
          placeholder: l10n.t(L10nKey.composerPromptsTitleHint),
          controller: _title,
          focusNode: _focus[0],
          onChanged: (_) => setState(() {}),
          onSubmitted: _focus[1].requestFocus,
        ),
        _labeledField(
          theme,
          inputKey: const Key('prompt_editor_tags_input'),
          label: l10n.t(L10nKey.composerPromptsTagsLabel),
          placeholder: l10n.t(L10nKey.composerPromptsTagsHint),
          controller: _tags,
          focusNode: _focus[1],
          onSubmitted: _focus[2].requestFocus,
        ),
        _labeledField(
          theme,
          inputKey: const Key('prompt_editor_body_input'),
          label: l10n.t(L10nKey.composerPromptsBodyLabel),
          placeholder: l10n.t(L10nKey.composerPromptsBodyHint, const {
            'example': '{{topic}}',
          }),
          controller: _body,
          focusNode: _focus[2],
          minLines: 4,
          maxLines: 8,
          submitOnEnter: false,
          onChanged: (_) => setState(() {}),
          onSubmitted: () => unawaited(_submit()),
        ),
        if (_saveFailed)
          KeyedSubtree(
            key: const Key('prompt_editor_error_banner'),
            child: buildDiagnosticBannerSurface(
              theme,
              l10n,
              dotColor: theme.statusErr,
              message: l10n.t(L10nKey.diagStorageIoError),
              reduceMotionOverride: widget.reduceMotionOverride,
              onDismiss: () => setState(() => _saveFailed = false),
            ),
          ),
      ],
    );
  }
}

/// Pure-Widgets modal dialog collecting values for `{{variable}}` placeholders with live preview.
class PromptVariableFillDialog extends StatefulWidget {
  const PromptVariableFillDialog({
    super.key,
    required this.template,
    required this.variables,
    required this.onInsert,
    required this.onCancel,
    this.reduceMotionOverride = false,
  });

  final EnginePromptTemplate template;
  final List<PromptVariableSpec> variables;
  final ValueChanged<String> onInsert;
  final VoidCallback onCancel;
  final bool reduceMotionOverride;

  @override
  State<PromptVariableFillDialog> createState() =>
      _PromptVariableFillDialogState();
}

class _PromptVariableFillDialogState extends State<PromptVariableFillDialog> {
  late final List<TextEditingController> _controllers;
  late final List<FocusNode> _focusNodes;

  @override
  void initState() {
    super.initState();
    _controllers = [
      for (final s in widget.variables)
        TextEditingController(text: s.defaultValue),
    ];
    _focusNodes = [for (final _ in widget.variables) FocusNode()];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _focusNodes.isNotEmpty) _focusNodes.first.requestFocus();
    });
  }

  @override
  void dispose() {
    for (final ChangeNotifier n in [..._controllers, ..._focusNodes])
      n.dispose();
    super.dispose();
  }

  String _resolved() => renderPromptTemplate(widget.template.body, {
    for (var i = 0; i < widget.variables.length; i++)
      widget.variables[i].name: _controllers[i].text,
  });

  void _confirm() => widget.onInsert(_resolved());

  void _handleFieldSubmit(int index) {
    final keys = HardwareKeyboard.instance;
    if (index >= widget.variables.length - 1 ||
        keys.isControlPressed ||
        keys.isMetaPressed) {
      _confirm();
      return;
    }
    _focusNodes[index + 1].requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context),
        theme = BistreTheme.of(context);
    return _promptDialogFrame(
      context,
      key: const Key('prompt_variable_fill_dialog'),
      title: l10n.t(L10nKey.composerPromptsFillTitle, {
        'title': widget.template.title,
      }),
      onCancel: widget.onCancel,
      primaryKey: const Key('prompt_variable_insert_btn'),
      primaryLabel: l10n.t(L10nKey.composerPromptsInsert),
      onPrimary: _confirm,
      reduceMotionOverride: widget.reduceMotionOverride,
      footerHint: l10n.t(
        widget.variables.length > 1
            ? L10nKey.composerPromptsFillHintMulti
            : L10nKey.composerPromptsFillHintSingle,
      ),
      fields: [
        for (final (i, v) in widget.variables.indexed)
          _labeledField(
            theme,
            inputKey: Key('prompt_var_input_${v.name}'),
            label: v.name,
            placeholder: v.defaultValue.isNotEmpty ? v.defaultValue : v.name,
            controller: _controllers[i],
            focusNode: _focusNodes[i],
            onChanged: (_) => setState(() {}),
            onSubmitted: () => _handleFieldSubmit(i),
          ),
        FolioSurface(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: BistreSpacing.s4,
            children: [
              InkText.caption(
                l10n.t(L10nKey.composerPromptsPreview),
                color: theme.inkMuted,
              ),
              InkText.compact(
                _resolved(),
                key: const Key('prompt_variable_preview'),
                color: theme.inkPrimary,
              ),
            ],
          ),
        ),
      ],
    );
  }
}
