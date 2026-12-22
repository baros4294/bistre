import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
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
  required VoidCallback onCancel,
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
      children: [
        SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: fields,
          ),
        ).flexible,
        const SizedBox(height: BistreSpacing.s16),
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

List<Widget> _labeledField(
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
  bool trailingGap = true,
}) => <Widget>[
  InkText.label(label, color: theme.inkSecondary),
  const SizedBox(height: BistreSpacing.s4),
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
  if (trailingGap) const SizedBox(height: BistreSpacing.s12),
];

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
  final ValueChanged<EnginePromptTemplate> onSave;
  final VoidCallback onCancel;
  final bool reduceMotionOverride;

  @override
  State<PromptEditorDialog> createState() => _PromptEditorDialogState();
}

class _PromptEditorDialogState extends State<PromptEditorDialog> {
  late final TextEditingController _titleCtrl, _tagsCtrl, _bodyCtrl;
  final _focus = List<FocusNode>.generate(3, (_) => FocusNode());

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    _titleCtrl = TextEditingController(text: init?.title ?? '');
    _tagsCtrl = TextEditingController(text: init?.tags.join(', ') ?? '');
    _bodyCtrl = TextEditingController(text: init?.body ?? widget.initialBody);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.first.requestFocus();
    });
  }

  @override
  void dispose() {
    for (final ChangeNotifier n in [
      _titleCtrl,
      _tagsCtrl,
      _bodyCtrl,
      ..._focus,
    ]) {
      n.dispose();
    }
    super.dispose();
  }

  bool get _canSave =>
      _titleCtrl.text.trim().isNotEmpty && _bodyCtrl.text.trim().isNotEmpty;

  void _submit() {
    if (!_canSave) return;
    final tags = _tagsCtrl.text
        .split(',')
        .map((t) => t.trim().toLowerCase())
        .where((t) => t.isNotEmpty)
        .toSet()
        .toList(growable: false);
    final base = widget.initial;
    widget.onSave(
      EnginePromptTemplate(
        id: base?.id ?? '',
        title: _titleCtrl.text.trim(),
        body: _bodyCtrl.text.trim(),
        tags: tags,
        scope: base?.scope ?? 'user',
        createdAtMs: base?.createdAtMs ?? 0,
      ),
    );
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
      onCancel: widget.onCancel,
      primaryKey: const Key('prompt_editor_save_btn'),
      primaryLabel: l10n.t(L10nKey.threadSave),
      onPrimary: _canSave ? _submit : null,
      reduceMotionOverride: widget.reduceMotionOverride,
      fields: [
        ..._labeledField(
          theme,
          inputKey: const Key('prompt_editor_title_input'),
          label: l10n.t(L10nKey.composerPromptsTitleLabel),
          placeholder: l10n.t(L10nKey.composerPromptsTitleHint),
          controller: _titleCtrl,
          focusNode: _focus[0],
          onChanged: (_) => setState(() {}),
          onSubmitted: _focus[1].requestFocus,
        ),
        ..._labeledField(
          theme,
          inputKey: const Key('prompt_editor_tags_input'),
          label: l10n.t(L10nKey.composerPromptsTagsLabel),
          placeholder: l10n.t(L10nKey.composerPromptsTagsHint),
          controller: _tagsCtrl,
          focusNode: _focus[1],
          onSubmitted: _focus[2].requestFocus,
        ),
        ..._labeledField(
          theme,
          inputKey: const Key('prompt_editor_body_input'),
          label: l10n.t(L10nKey.composerPromptsBodyLabel),
          placeholder: l10n.t(L10nKey.composerPromptsBodyHint, const {
            'example': '{{topic}}',
          }),
          controller: _bodyCtrl,
          focusNode: _focus[2],
          minLines: 4,
          maxLines: 8,
          submitOnEnter: false,
          trailingGap: false,
          onChanged: (_) => setState(() {}),
          onSubmitted: _submit,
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
    _focusNodes = List<FocusNode>.generate(
      widget.variables.length,
      (_) => FocusNode(),
    );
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
        for (var i = 0; i < widget.variables.length; i++)
          ..._labeledField(
            theme,
            inputKey: Key('prompt_var_input_${widget.variables[i].name}'),
            label: widget.variables[i].name,
            placeholder: widget.variables[i].defaultValue.isNotEmpty
                ? widget.variables[i].defaultValue
                : widget.variables[i].name,
            controller: _controllers[i],
            focusNode: _focusNodes[i],
            onChanged: (_) => setState(() {}),
            onSubmitted: () => _handleFieldSubmit(i),
          ),
        InkText.caption(
          l10n.t(L10nKey.composerPromptsPreview),
          color: theme.inkMuted,
        ),
        const SizedBox(height: BistreSpacing.s4),
        FolioSurface(
          child: InkText.compact(
            _resolved(),
            key: const Key('prompt_variable_preview'),
            color: theme.inkPrimary,
          ),
        ),
      ],
    );
  }
}
