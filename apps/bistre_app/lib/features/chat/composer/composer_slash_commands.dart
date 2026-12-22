import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../shell/controller/folio_controller.dart';

/// Finalizes an active IME composition on Send-tap before reading committed text.
bool flushImeComposition(TextEditingController controller) {
  final value = controller.value;
  if (!isImeComposing(value)) return false;
  controller.value = value.copyWith(
    composing: TextRange.empty,
    selection: TextSelection.collapsed(offset: value.text.length),
  );
  return true;
}

final RegExp _kArgCommandRe = RegExp(
  r'^\s*/(compact|goal|btw|guide|draft)(?:\s+(\S[\s\S]*?))?\s*$',
);

/// Verifies an async composer insertion (`/skill`, `/draft`, clipboard paste) still targets
/// the same active thread and draft epoch before mutating [textController] (`A-095`).
bool canApplyAsyncComposerInsert(
  FolioController ctrl,
  TextEditingController textController,
  bool Function() isMounted,
  String? targetThreadId,
  int targetEpoch, {
  bool requireEmpty = true,
}) =>
    isMounted() &&
    ctrl.activeThread?.id == targetThreadId &&
    ctrl.draftEpoch == targetEpoch &&
    (!requireEmpty || textController.text.isEmpty) &&
    !isImeComposing(textController.value);

/// The commands that take the rest of the line: `/compact <what to keep>`, `/goal [goal]`
/// (alone it clears the goal), `/btw <question>`, `/guide <direction>` (regenerates the
/// last reply that way), and `/draft [note]` (writes your next message into the field).
/// Returns whether [text] was one.
Future<bool> runComposerArgumentCommand({
  required String text,
  required FolioController ctrl,
  required TextEditingController textController,
  required void Function(String sent) clearSentText,
  required bool Function() isMounted,
}) async {
  final trimmed = text.trim();
  if (trimmed == '/build' || trimmed == '/act') {
    clearSentText(text);
    await ctrl.setActiveThreadMode('act');
    return true;
  }
  if (trimmed == '/plan') {
    clearSentText(text);
    await ctrl.setActiveThreadMode('plan');
    return true;
  }
  if (trimmed == '/diff') {
    clearSentText(text);
    ctrl.openStudioDiff();
    return true;
  }
  final match = _kArgCommandRe.firstMatch(text);
  if (match == null) return false;
  final name = match.group(1)!;
  final rest = match.group(2)?.trim() ?? '';
  if (name != 'goal' && name != 'draft' && rest.isEmpty) return false;
  clearSentText(text);
  switch (name) {
    case 'compact':
      await ctrl.compactActiveThread(instructions: rest);
    case 'goal':
      await ctrl.setThreadGoal(rest);
    case 'guide':
      await ctrl.guideLastReply(rest);
    case 'draft':
      final targetThreadId = ctrl.activeThread?.id;
      final targetEpoch = ctrl.draftEpoch;
      final drafted = await ctrl.draftNextMessage(rest);
      // The draft lands only in the same thread's untouched field: switch or typing wins.
      if (drafted != null &&
          canApplyAsyncComposerInsert(
            ctrl,
            textController,
            isMounted,
            targetThreadId,
            targetEpoch,
          )) {
        textController.value = TextEditingValue(
          text: drafted,
          selection: TextSelection.collapsed(offset: drafted.length),
        );
      }
    case _:
      await ctrl.askSideQuestion(rest);
  }
  return true;
}
