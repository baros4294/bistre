import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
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

final RegExp _kSettingsSlashVerbRe = RegExp(
  r'^/(?:theme|font-size|layout|density|trust|budget|private|enter-sends|motion|thinking|compact-at|persistent|code-wrap|locale)\s+\S',
  caseSensitive: false,
);

/// Verifies an async composer insertion (`/skill`, `/draft`, clipboard paste) still targets
/// the same active thread and draft epoch before mutating [textController].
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

FutureOr<void> Function()? _bareCommandAction(
  String trimmed,
  FolioController ctrl,
  BistreLocalizationController l10n,
) {
  final canAct = !ctrl.isStreaming && ctrl.visibleBranchNodes.isNotEmpty;
  return switch (trimmed) {
    '/compact' => ctrl.compactActiveThread,
    '/tree' => ctrl.openSessionTree,
    '/diff' => ctrl.openStudioDiff,
    '/clear' => ctrl.createNewFolio,
    '/rewind' => () {
      if (!ctrl.isStreaming &&
          ctrl.visibleBranchNodes.any((n) => n.role == 'user')) {
        ctrl.openRewindMenu();
      }
    },
    '/fork' =>
      () => canAct
          ? ctrl.branchIntoNewChat(ctrl.visibleBranchNodes.last.id)
          : null,
    '/continue' => () {
      if (!canAct) return null;
      final last = ctrl.lastVisibleByRole('assistant');
      return last != null
          ? ctrl.continueTurn(last)
          : ctrl.submitPassage(l10n.t(L10nKey.chatFixContinueMessage));
    },
    '/summarize' => () => canAct ? ctrl.summarizeIntoNewChat() : null,
    _ => null,
  };
}

/// Runs bare slash commands, enabled `/<skill>` tokens, and argument commands
/// (`/compact [what to keep]`, `/goal [goal]`, `/btw <question>`, `/guide <direction>`,
/// `/draft [note]`). Returns whether [text] was handled locally.
Future<bool> runComposerArgumentCommand({
  required String text,
  required FolioController ctrl,
  required TextEditingController textController,
  required BistreLocalizationController l10n,
  required void Function(String sent) clearSentText,
  required bool Function() isMounted,
}) async {
  void insert(String? tid, int epoch, String value) {
    if (canApplyAsyncComposerInsert(
      ctrl,
      textController,
      isMounted,
      tid,
      epoch,
    )) {
      textController.setTextCollapsed(value);
    }
  }

  final trimmed = text.trim();
  if (trimmed.startsWith('/') && !trimmed.contains(' ')) {
    final bare = _bareCommandAction(trimmed, ctrl, l10n);
    if (bare != null) {
      clearSentText(text);
      await bare();
      return true;
    }
    final skill = ctrl.catalog.enabledInvokableSkills
        .where((s) => s.name == trimmed.substring(1))
        .firstOrNull;
    if (skill != null) {
      clearSentText(text);
      final tid = ctrl.activeThread?.id, epoch = ctrl.draftEpoch;
      final body = await ctrl.loadSkillBody(skill.path);
      if (body.trim().isNotEmpty) insert(tid, epoch, '$body\n');
      return true;
    }
  }
  if (_kSettingsSlashVerbRe.hasMatch(trimmed)) {
    clearSentText(text);
    await ctrl.applySlashSetting(trimmed);
    return true;
  }
  final match = _kArgCommandRe.firstMatch(text);
  if (match == null) return false;
  final name = match.group(1)!, rest = match.group(2)?.trim() ?? '';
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
      final tid = ctrl.activeThread?.id, epoch = ctrl.draftEpoch;
      final drafted = await ctrl.draftNextMessage(rest);
      if (drafted != null) insert(tid, epoch, drafted);
    case _:
      await ctrl.askSideQuestion(rest);
  }
  return true;
}
