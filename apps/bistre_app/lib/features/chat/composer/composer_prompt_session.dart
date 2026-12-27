import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_prompts_control.dart';
import 'composer_slash_commands.dart';
import 'prompt_dialogs.dart';
import 'prompt_library_ops.dart';

/// Handles `/prompt:<id>` trigger selection via [hostKey], returning true if handled.
bool tryApplyPromptTriggerToken(
  FolioController ctrl,
  String token,
  GlobalKey<ComposerPromptHostState> hostKey,
) {
  if (!token.startsWith(kPromptTriggerTokenPrefix)) return false;
  final id = token.substring(kPromptTriggerTokenPrefix.length);
  final match = ctrl.userPromptTemplates.where((p) => p.id == id).firstOrNull;
  if (match != null) {
    hostKey.currentState?.selectPrompt(match, replaceSlashTrigger: true);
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
  EnginePromptTemplate? _editingPrompt;
  bool _editorOpen = false;
  String _editorInitialBody = '';

  void selectPrompt(
    EnginePromptTemplate template, {
    bool replaceSlashTrigger = false,
  }) {
    _applyPromptText(template.body, template.id, replaceSlashTrigger);
  }

  void openEditor({EnginePromptTemplate? editing, String initialBody = ''}) {
    setState(() {
      _editorOpen = true;
      _editingPrompt = editing;
      _editorInitialBody = initialBody;
    });
    _portal.show();
  }

  void _dismissModal() {
    if (_portal.isShowing) _portal.hide();
    setState(() {
      _editingPrompt = null;
      _editorOpen = false;
      _editorInitialBody = '';
    });
    widget.focusNode.requestFocus();
  }

  void _applyPromptText(
    String resolved,
    String promptId,
    bool replaceSlashTrigger, [
    String? expectedThreadId,
    int? expectedDraftEpoch,
  ]) {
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
    tc.setTextCollapsed(resolved, atCursor: !replaceSlashTrigger);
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

  List<String> _workspaceTags() {
    final seen = <String>{};
    for (final p in widget.controller.catalog.library.promptTemplates) {
      for (final t in p.tags) {
        final norm = t.trim().toLowerCase();
        if (norm.isNotEmpty) seen.add(norm);
      }
    }
    return seen.toList()..sort();
  }

  Widget _buildOverlay(BuildContext context) => _editorOpen
      ? PromptEditorDialog(
          initial: _editingPrompt,
          initialBody: _editorInitialBody,
          availableTags: _workspaceTags(),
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
