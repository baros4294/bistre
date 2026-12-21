import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'prompt_template_variables.dart';

/// Pure-Widgets modal dialog that collects values for `{{variable}}` / `{{variable|default}}`
/// placeholders with a live preview before inserting the resolved prompt into the composer.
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
    _controllers = <TextEditingController>[
      for (final spec in widget.variables)
        TextEditingController(text: spec.defaultValue),
    ];
    _focusNodes = <FocusNode>[
      for (var i = 0; i < widget.variables.length; i++) FocusNode(),
    ];
    if (_focusNodes.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _focusNodes.isNotEmpty) {
          _focusNodes.first.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    for (final f in _focusNodes) {
      f.dispose();
    }
    super.dispose();
  }

  Map<String, String> _currentValues() => <String, String>{
    for (var i = 0; i < widget.variables.length; i++)
      widget.variables[i].name: _controllers[i].text,
  };

  void _confirm() {
    final resolved = renderPromptTemplate(
      widget.template.body,
      _currentValues(),
    );
    widget.onInsert(resolved);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final mq = MediaQuery.sizeOf(context);
    final preview = renderPromptTemplate(
      widget.template.body,
      _currentValues(),
    );

    return BistreModalDialog(
      key: const Key('prompt_variable_fill_dialog'),
      title: l10n.t(L10nKey.composerPromptsFillTitle, <String, Object?>{
        'title': widget.template.title,
      }),
      closeLabel: l10n.t(L10nKey.shellClose),
      onClose: widget.onCancel,
      maxWidth: 520,
      maxHeight: (mq.height - 64).clamp(260.0, 620.0),
      reduceMotionOverride: widget.reduceMotionOverride,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              child: _buildFormBody(context, preview),
            ),
          ),
          const SizedBox(height: BistreSpacing.s16),
          _buildActions(l10n),
        ],
      ),
    );
  }

  Widget _buildFormBody(BuildContext context, String preview) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < widget.variables.length; i++) ...[
          InkText(
            widget.variables[i].name,
            role: InkTextRole.labelStrong,
            color: theme.inkSecondary,
          ),
          const SizedBox(height: BistreSpacing.s4),
          QuillInput(
            key: Key('prompt_var_input_${widget.variables[i].name}'),
            controller: _controllers[i],
            focusNode: _focusNodes[i],
            maxLines: 1,
            semanticsLabel: widget.variables[i].name,
            placeholder: widget.variables[i].defaultValue.isNotEmpty
                ? widget.variables[i].defaultValue
                : widget.variables[i].name,
            onChanged: (_) => setState(() {}),
            onSubmitted: _confirm,
          ),
          const SizedBox(height: BistreSpacing.s12),
        ],
        InkText(
          l10n.t(L10nKey.composerPromptsPreview),
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
        ),
        const SizedBox(height: BistreSpacing.s4),
        FolioSurface(
          child: InkText(
            preview,
            key: const Key('prompt_variable_preview'),
            role: InkTextRole.bodyCompact,
            color: theme.inkPrimary,
          ),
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
        key: const Key('prompt_variable_insert_btn'),
        label: l10n.t(L10nKey.composerPromptsInsert),
        primary: true,
        onPressed: _confirm,
      ),
    ],
  );
}
