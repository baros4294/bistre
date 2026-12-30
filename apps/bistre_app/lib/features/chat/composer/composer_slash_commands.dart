import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart' show ToastTone;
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
  r'^\s*/(btw|guide|draft)(?:\s+(\S[\s\S]*?))?\s*$',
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

typedef _BareCommandResolution = ({
  FutureOr<void> Function()? run,
  L10nKey? blockedNotice,
});

_BareCommandResolution? _bareCommandAction(
  String trimmed,
  FolioController ctrl,
  BistreLocalizationController l10n,
) => switch (trimmed) {
  '/compare' => (run: ctrl.toggleLatestForkCompare, blockedNotice: null),
  '/diff' => (run: ctrl.openStudioDiff, blockedNotice: null),
  '/clear' => (run: ctrl.createNewFolio, blockedNotice: null),
  '/rewind' =>
    ctrl.isStreaming
        ? (run: null, blockedNotice: L10nKey.composerSlashBusyStreaming)
        : !ctrl.visibleBranchNodes.any((n) => n.role == 'user')
        ? (run: null, blockedNotice: L10nKey.rewindEmptyTurns)
        : (run: ctrl.openRewindMenu, blockedNotice: null),
  '/fork' =>
    ctrl.isStreaming
        ? (run: null, blockedNotice: L10nKey.composerSlashBusyStreaming)
        : ctrl.visibleBranchNodes.isEmpty
        ? (run: null, blockedNotice: L10nKey.composerSlashForkEmpty)
        : (
            run: () => ctrl.threadController.branchIntoNewChat(
              ctrl.visibleBranchNodes.last.id,
            ),
            blockedNotice: null,
          ),
  '/continue' =>
    ctrl.isStreaming
        ? (run: null, blockedNotice: L10nKey.composerSlashBusyStreaming)
        : ctrl.visibleBranchNodes.isEmpty
        ? (run: null, blockedNotice: L10nKey.composerSlashContinueEmpty)
        : (
            run: () {
              final last = ctrl.lastVisibleByRole('assistant');
              return last != null
                  ? ctrl.messageMutationController.continueTurn(last)
                  : ctrl.submitPassage(l10n.t(L10nKey.chatFixContinueMessage));
            },
            blockedNotice: null,
          ),
  _ => null,
};

/// Runs bare slash commands, enabled `/<skill>` tokens, and argument commands
/// (`/btw <question>`, `/guide <direction>`, `/draft [note]`).
/// Returns whether [text] was handled locally.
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
      if (bare.blockedNotice case final notice?) {
        ctrl.showToast(notice, tone: ToastTone.warn);
        return true;
      }
      clearSentText(text);
      await bare.run!();
      return true;
    }
    final skill = ctrl.catalog.enabledInvokableSkills
        .where((s) => s.name == trimmed.substring(1))
        .firstOrNull;
    if (skill != null) {
      final tid = ctrl.activeThread?.id, epoch = ctrl.draftEpoch;
      final initialText = textController.text;
      final body = await ctrl.memoryCronController.loadSkillBody(
        skill.path,
        threadId: tid,
      );
      if (body.trim().isEmpty) {
        if (ctrl.activeThread?.id == tid && ctrl.lastDiagnosticKey == null) {
          ctrl.fail('diag.storage.not_found', threadId: tid);
        }
        return true;
      }
      if (canApplyAsyncComposerInsert(
            ctrl,
            textController,
            isMounted,
            tid,
            epoch,
            requireEmpty: false,
          ) &&
          textController.text == initialText) {
        clearSentText(text);
        textController.setTextCollapsed('$body\n');
      }
      return true;
    }
  }
  final match = _kArgCommandRe.firstMatch(text);
  if (match == null) return false;
  final name = match.group(1)!, rest = match.group(2)?.trim() ?? '';
  if (name != 'draft' && rest.isEmpty) return false;
  clearSentText(text);
  switch (name) {
    case 'guide':
      await ctrl.messageMutationController.guideLastReply(rest);
    case 'draft':
      final tid = ctrl.activeThread?.id, epoch = ctrl.draftEpoch;
      final drafted = await ctrl.composerDraftController.draftNextMessage(rest);
      if (drafted != null) insert(tid, epoch, drafted);
    case _:
      await ctrl.messageMutationController.askSideQuestion(rest);
  }
  return true;
}
