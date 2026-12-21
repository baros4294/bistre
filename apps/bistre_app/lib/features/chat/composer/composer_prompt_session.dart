import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_prompts_control.dart';
import 'composer_slash_commands.dart';
import 'prompt_editor_dialog.dart';
import 'prompt_library_ops.dart';
import 'prompt_template_variables.dart';
import 'prompt_variable_fill_dialog.dart';

/// Handles `/prompt:<id>` trigger selection via [hostKey], returning true if handled.
bool tryApplyPromptTriggerToken(
  FolioController ctrl,
  String token,
  GlobalKey<ComposerPromptHostState> hostKey,
) {
  if (!token.startsWith(kPromptTriggerTokenPrefix)) return false;
  final promptId = token.substring(kPromptTriggerTokenPrefix.length);
  final prompt = ctrl.userPromptTemplates
      .where((p) => p.id == promptId)
      .firstOrNull;
  if (prompt != null) {
    hostKey.currentState?.selectPrompt(prompt, replaceSlashTrigger: true);
  }
  return true;
}

/// Builds the composer prompt-library quick-picker button wired to [hostKey].
Widget buildComposerPromptsButton(
  FolioController ctrl,
  TextEditingController textController,
  GlobalKey<ComposerPromptHostState> hostKey,
) => ComposerPromptsControl(
  controller: ctrl,
  currentDraftText: () => textController.text,
  onSelectPrompt: (prompt) => hostKey.currentState?.selectPrompt(prompt),
  onOpenEditor: ({editing, initialBody = ''}) => hostKey.currentState
      ?.openEditor(editing: editing, initialBody: initialBody),
);

/// Coordinates prompt template insertion (direct or via [PromptVariableFillDialog]) and
/// [PromptEditorDialog] over an [OverlayPortal] while honoring IME and draft-epoch guards.
class ComposerPromptHost extends StatefulWidget {
  const ComposerPromptHost({
    super.key,
    required this.controller,
    required this.textController,
    required this.focusNode,
    required this.onTextInserted,
    required this.child,
  });

  final FolioController controller;
  final TextEditingController textController;
  final FocusNode focusNode;
  final ValueChanged<String> onTextInserted;
  final Widget child;

  @override
  State<ComposerPromptHost> createState() => ComposerPromptHostState();
}

class ComposerPromptHostState extends State<ComposerPromptHost> {
  final OverlayPortalController _portal = OverlayPortalController();
  EnginePromptTemplate? _fillPrompt;
  List<PromptVariableSpec> _fillVars = const <PromptVariableSpec>[];
  bool _replaceSlashTrigger = false;
  String? _targetThreadId;
  int _targetDraftEpoch = 0;

  bool _editorOpen = false;
  EnginePromptTemplate? _editingPrompt;
  String _editorInitialBody = '';

  /// Handles selecting [template] from `/` menu or quick picker.
  void selectPrompt(
    EnginePromptTemplate template, {
    bool replaceSlashTrigger = false,
  }) {
    final vars = extractPromptVariables(template.body);
    if (vars.isEmpty) {
      _applyPromptText(
        template.body,
        promptId: template.id,
        replaceSlashTrigger: replaceSlashTrigger,
      );
      return;
    }
    setState(() {
      _editorOpen = false;
      _fillPrompt = template;
      _fillVars = vars;
      _replaceSlashTrigger = replaceSlashTrigger;
      _targetThreadId = widget.controller.activeThread?.id;
      _targetDraftEpoch = widget.controller.draftEpoch;
    });
    _portal.show();
  }

  /// Opens [PromptEditorDialog] to create a new prompt, save a draft, or edit a custom one.
  void openEditor({EnginePromptTemplate? editing, String initialBody = ''}) {
    setState(() {
      _fillPrompt = null;
      _editorOpen = true;
      _editingPrompt = editing;
      _editorInitialBody = initialBody;
    });
    _portal.show();
  }

  void _dismissModal() {
    if (_portal.isShowing) _portal.hide();
    setState(() {
      _fillPrompt = null;
      _fillVars = const <PromptVariableSpec>[];
      _editorOpen = false;
      _editingPrompt = null;
      _editorInitialBody = '';
    });
    widget.focusNode.requestFocus();
  }

  void _applyPromptText(
    String resolved, {
    required String promptId,
    required bool replaceSlashTrigger,
    String? expectedThreadId,
    int? expectedDraftEpoch,
  }) {
    final tc = widget.textController;
    final threadId = expectedThreadId ?? widget.controller.activeThread?.id;
    final draftEpoch = expectedDraftEpoch ?? widget.controller.draftEpoch;
    if (!canApplyAsyncComposerInsert(
      widget.controller,
      tc,
      () => mounted,
      threadId,
      draftEpoch,
      requireEmpty: false,
    )) {
      return;
    }
    if (replaceSlashTrigger) {
      tc.value = TextEditingValue(
        text: resolved,
        selection: TextSelection.collapsed(offset: resolved.length),
      );
    } else {
      final value = tc.value;
      final at = value.selection.isValid
          ? value.selection
          : TextSelection.collapsed(offset: value.text.length);
      tc.value = value.replaced(at, resolved);
    }
    widget.onTextInserted(tc.text);
    widget.focusNode.requestFocus();
    if (promptId.isNotEmpty) {
      unawaited(widget.controller.recordPromptTemplateUsage(promptId));
    }
  }

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: _portal,
    overlayChildBuilder: _buildOverlay,
    child: widget.child,
  );

  Widget _buildOverlay(BuildContext context) {
    final fill = _fillPrompt;
    if (fill != null) {
      return PromptVariableFillDialog(
        template: fill,
        variables: _fillVars,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onCancel: _dismissModal,
        onInsert: (resolved) {
          final id = fill.id;
          final replaceSlash = _replaceSlashTrigger;
          final threadId = _targetThreadId;
          final draftEpoch = _targetDraftEpoch;
          _dismissModal();
          _applyPromptText(
            resolved,
            promptId: id,
            replaceSlashTrigger: replaceSlash,
            expectedThreadId: threadId,
            expectedDraftEpoch: draftEpoch,
          );
        },
      );
    }
    if (_editorOpen) {
      return PromptEditorDialog(
        initial: _editingPrompt,
        initialBody: _editorInitialBody,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onCancel: _dismissModal,
        onSave: (draft) {
          _dismissModal();
          unawaited(widget.controller.savePromptTemplate(draft));
        },
      );
    }
    return const SizedBox.shrink();
  }
}
