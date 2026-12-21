import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_prompts_control.dart';
import 'composer_slash_commands.dart';
import 'prompt_dialogs.dart';
import 'prompt_library_ops.dart';
import 'prompt_template_variables.dart';

/// Handles `/prompt:<id>` trigger selection via [hostKey], returning true if handled.
bool tryApplyPromptTriggerToken(
  FolioController ctrl,
  String token,
  GlobalKey<ComposerPromptHostState> hostKey,
) {
  if (!token.startsWith(kPromptTriggerTokenPrefix)) return false;
  final id = token.substring(kPromptTriggerTokenPrefix.length);
  final prompt = ctrl.userPromptTemplates.where((p) => p.id == id).firstOrNull;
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
  onSelectPrompt: (p) => hostKey.currentState?.selectPrompt(p),
  onOpenEditor: ({editing, initialBody = ''}) => hostKey.currentState
      ?.openEditor(editing: editing, initialBody: initialBody),
);

/// Coordinates prompt template insertion and editor modals over an [OverlayPortal].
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
    if (!canApplyAsyncComposerInsert(
      widget.controller,
      tc,
      () => mounted,
      expectedThreadId ?? widget.controller.activeThread?.id,
      expectedDraftEpoch ?? widget.controller.draftEpoch,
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
      final v = tc.value;
      final at = v.selection.isValid
          ? v.selection
          : TextSelection.collapsed(offset: v.text.length);
      tc.value = v.replaced(at, resolved);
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
          final (id, replace, tid, epoch) = (
            fill.id,
            _replaceSlashTrigger,
            _targetThreadId,
            _targetDraftEpoch,
          );
          _dismissModal();
          _applyPromptText(
            resolved,
            promptId: id,
            replaceSlashTrigger: replace,
            expectedThreadId: tid,
            expectedDraftEpoch: epoch,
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
