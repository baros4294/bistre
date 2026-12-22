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
  for (final p in ctrl.userPromptTemplates) {
    if (p.id == id) {
      hostKey.currentState?.selectPrompt(p, replaceSlashTrigger: true);
      break;
    }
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
  EnginePromptTemplate? _fillPrompt, _editingPrompt;
  List<PromptVariableSpec> _fillVars = const <PromptVariableSpec>[];
  bool _replaceSlashTrigger = false, _editorOpen = false;
  String? _targetThreadId;
  int _targetDraftEpoch = 0;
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
    final tc = widget.textController, ctrl = widget.controller;
    if (!canApplyAsyncComposerInsert(
      ctrl,
      tc,
      () => mounted,
      expectedThreadId ?? ctrl.activeThread?.id,
      expectedDraftEpoch ?? ctrl.draftEpoch,
      requireEmpty: false,
    ))
      return;
    final v = tc.value;
    tc.value = replaceSlashTrigger
        ? TextEditingValue(
            text: resolved,
            selection: TextSelection.collapsed(offset: resolved.length),
          )
        : v.replaced(
            v.selection.isValid
                ? v.selection
                : TextSelection.collapsed(offset: v.text.length),
            resolved,
          );
    widget.onTextInserted(tc.text);
    widget.focusNode.requestFocus();
    if (promptId.isNotEmpty) {
      unawaited(ctrl.recordPromptTemplateUsage(promptId));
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
          final id = fill.id, replace = _replaceSlashTrigger;
          final tid = _targetThreadId, epoch = _targetDraftEpoch;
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
    return _editorOpen
        ? PromptEditorDialog(
            initial: _editingPrompt,
            initialBody: _editorInitialBody,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onCancel: _dismissModal,
            onSave: (draft) async {
              final saved = await widget.controller.savePromptTemplate(draft);
              if (saved == null) return false;
              if (mounted) _dismissModal();
              return true;
            },
          )
        : const SizedBox.shrink();
  }
}
