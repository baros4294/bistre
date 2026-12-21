import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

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
  late final TextEditingController _titleCtrl;
  late final TextEditingController _tagsCtrl;
  late final TextEditingController _bodyCtrl;
  final FocusNode _titleFocus = FocusNode();
  final FocusNode _tagsFocus = FocusNode();
  final FocusNode _bodyFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    final init = widget.initial;
    _titleCtrl = TextEditingController(text: init?.title ?? '');
    _tagsCtrl = TextEditingController(text: init?.tags.join(', ') ?? '');
    _bodyCtrl = TextEditingController(
      text: init != null ? init.body : widget.initialBody,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _titleFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _tagsCtrl.dispose();
    _bodyCtrl.dispose();
    _titleFocus.dispose();
    _tagsFocus.dispose();
    _bodyFocus.dispose();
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
    final l10n = BistreLocalizations.of(context);
    final mq = MediaQuery.sizeOf(context);
    final isEdit = widget.initial != null && widget.initial!.id.isNotEmpty;

    return BistreModalDialog(
      key: const Key('prompt_editor_dialog'),
      title: l10n.t(
        isEdit
            ? L10nKey.composerPromptsEditorEditTitle
            : L10nKey.composerPromptsEditorNewTitle,
      ),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onCancel,
      maxWidth: 520,
      maxHeight: (mq.height - 64).clamp(280.0, 620.0),
      reduceMotionOverride: widget.reduceMotionOverride,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(child: _buildFormFields(context)),
          ),
          const SizedBox(height: BistreSpacing.s16),
          _buildActions(l10n),
        ],
      ),
    );
  }

  Widget _buildFormFields(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkText(
          l10n.t(L10nKey.composerPromptsTitleLabel),
          role: InkTextRole.labelStrong,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: BistreSpacing.s4),
        QuillInput(
          key: const Key('prompt_editor_title_input'),
          controller: _titleCtrl,
          focusNode: _titleFocus,
          maxLines: 1,
          semanticsLabel: l10n.t(L10nKey.composerPromptsTitleLabel),
          placeholder: l10n.t(L10nKey.composerPromptsTitleHint),
          onChanged: (_) => setState(() {}),
          onSubmitted: _tagsFocus.requestFocus,
        ),
        const SizedBox(height: BistreSpacing.s12),
        InkText(
          l10n.t(L10nKey.composerPromptsTagsLabel),
          role: InkTextRole.labelStrong,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: BistreSpacing.s4),
        QuillInput(
          key: const Key('prompt_editor_tags_input'),
          controller: _tagsCtrl,
          focusNode: _tagsFocus,
          maxLines: 1,
          semanticsLabel: l10n.t(L10nKey.composerPromptsTagsLabel),
          placeholder: l10n.t(L10nKey.composerPromptsTagsHint),
          onSubmitted: _bodyFocus.requestFocus,
        ),
        const SizedBox(height: BistreSpacing.s12),
        InkText(
          l10n.t(L10nKey.composerPromptsBodyLabel),
          role: InkTextRole.labelStrong,
          color: theme.inkSecondary,
        ),
        const SizedBox(height: BistreSpacing.s4),
        QuillInput(
          key: const Key('prompt_editor_body_input'),
          controller: _bodyCtrl,
          focusNode: _bodyFocus,
          minLines: 4,
          maxLines: 8,
          submitOnEnter: false,
          semanticsLabel: l10n.t(L10nKey.composerPromptsBodyLabel),
          placeholder: l10n.t(
            L10nKey.composerPromptsBodyHint,
            const <String, Object?>{'example': '{{topic}}'},
          ),
          onChanged: (_) => setState(() {}),
          onSubmitted: _submit,
        ),
      ],
    );
  }

  Widget _buildActions(BistreLocalizationController l10n) => Wrap(
    alignment: WrapAlignment.end,
    spacing: BistreSpacing.s8,
    runSpacing: BistreSpacing.s8,
    children: [
      EngravedButton(
        label: l10n.t(L10nKey.threadCancel),
        onPressed: widget.onCancel,
      ),
      EngravedButton(
        key: const Key('prompt_editor_save_btn'),
        label: l10n.t(L10nKey.threadSave),
        primary: true,
        onPressed: _canSave ? _submit : null,
      ),
    ],
  );
}
