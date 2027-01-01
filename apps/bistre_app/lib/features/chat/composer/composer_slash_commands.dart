import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart' show ToastTone;
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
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
  '/compare' => (
    run: ctrl.branchCompareController.toggleLatestForkCompare,
    blockedNotice: null,
  ),
  '/diff' when BistreHostBridge.desktop != null => (
    run: ctrl.settingsController.openStudioDiff,
    blockedNotice: null,
  ),
  '/clear' => (run: ctrl.threadController.createNewFolio, blockedNotice: null),
  '/rewind' =>
    ctrl.isStreaming
        ? (run: null, blockedNotice: L10nKey.composerSlashBusyStreaming)
        : !ctrl.visibleBranchNodes.any((n) => n.role == 'user')
        ? (run: null, blockedNotice: L10nKey.rewindEmptyTurns)
        : (run: ctrl.settingsController.openRewindMenu, blockedNotice: null),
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
                  : ctrl.composerDraftController.submitPassage(
                      l10n.t(L10nKey.chatFixContinueMessage),
                    );
            },
            blockedNotice: null,
          ),
  _ => null,
};

String _canonicalSlashVerb(String raw) {
  final lower = raw.trim().toLowerCase();
  return lower == '/fontsize' ? '/font-size' : lower;
}

/// Finds the projected setting row matching [verb] (for example `/theme`).
EngineSettingRowSpec? findSlashSettingRow(FolioController ctrl, String verb) {
  final target = _canonicalSlashVerb(verb);
  for (final sec in ctrl.settingsController.settingsProjection.sections) {
    for (final row in sec.rows) {
      if (row.slashVerb?.toLowerCase() == target) return row;
    }
  }
  return null;
}

/// True when [token] matches one of the projected `/` settings slash verbs.
bool isSlashSettingVerb(FolioController ctrl, String token) =>
    findSlashSettingRow(ctrl, token) != null;

bool? _parseSlashBool(String raw) => switch (raw.trim().toLowerCase()) {
  'on' || 'true' || '1' || 'yes' => true,
  'off' || 'false' || '0' || 'no' => false,
  _ => null,
};

String _normalizeSlashChoiceAlias(String settingId, String lower) =>
    switch (settingId) {
      'theme' => switch (lower) {
        'light' || 'sepia' || 'warm_sepia' => 'day',
        'dark' || 'pure_black' || 'warm_dark' => 'night',
        _ => lower,
      },
      'trust_preset' => switch (lower) {
        'guided' || 'balanced' => 'guided_craft',
        'sandbox' => 'unchained_sandbox',
        _ => lower,
      },
      'reduce_motion_override' => switch (lower) {
        'on' || 'true' => 'reduced',
        'off' || 'false' => 'smooth',
        _ => lower,
      },
      _ => lower,
    };

EngineSettingMutation? _parseSlashSettingMutation(
  EngineSettingRowSpec row,
  String arg,
  BistreLocalizationController l10n,
) {
  final clean = arg.trim();
  if (clean.isEmpty) return null;
  final lower = clean.toLowerCase();
  return switch (row.control) {
    EngineToggleControlSpec() => switch (_parseSlashBool(clean)) {
      final b? => EngineSettingMutation.boolValue(row.id, b),
      null => null,
    },
    EngineSliderControlSpec(:final min, :final max) => switch (int.tryParse(
      clean,
    )) {
      final n? when n >= min && n <= max => EngineSettingMutation.intValue(
        row.id,
        n,
      ),
      _ => null,
    },
    EngineChoiceControlSpec(:final choices) => () {
      final target = _normalizeSlashChoiceAlias(row.id, lower);
      for (final c in choices) {
        final label = (c.literalLabel ?? l10n.tRawKey(c.labelKey))
            .trim()
            .toLowerCase();
        if (c.value.toLowerCase() == target ||
            label == target ||
            c.searchTerms.any((t) => t.trim().toLowerCase() == target)) {
          return EngineSettingMutation.textValue(row.id, c.value);
        }
      }
      return null;
    }(),
    EngineTextControlSpec() when row.id == 'wallet_daily_ceiling_micros' =>
      (lower == 'unlimited' || lower == 'off')
          ? EngineSettingMutation.textValue(row.id, 'unlimited')
          : ((FolioController.parseUsdToMicros(clean) ?? 0) > 0
                ? EngineSettingMutation.textValue(row.id, clean)
                : null),
    EngineTextControlSpec() => EngineSettingMutation.textValue(row.id, clean),
    EngineActionControlSpec() => null,
  };
}

Future<bool> _tryRunSlashSettingCommand({
  required String text,
  required String trimmed,
  required FolioController ctrl,
  required BistreLocalizationController l10n,
  required void Function(String sent) clearSentText,
}) async {
  if (!trimmed.startsWith('/')) return false;
  final wsIdx = trimmed.indexOf(RegExp(r'\s'));
  final verb = wsIdx < 0 ? trimmed : trimmed.substring(0, wsIdx);
  final arg = wsIdx < 0 ? '' : trimmed.substring(wsIdx + 1).trim();
  if (ctrl.settingsController.settingsProjection.sections.isEmpty) {
    await ctrl.settingsController.refreshSettingsProjection();
  }
  final row = findSlashSettingRow(ctrl, verb);
  if (row == null) return false;
  final canonicalVerb = row.slashVerb ?? verb;
  final mutation = _parseSlashSettingMutation(row, arg, l10n);
  if (mutation == null) {
    ctrl.showToast(
      L10nKey.composerSlashSettingUsage,
      args: <String, Object?>{'verb': canonicalVerb},
      tone: ToastTone.warn,
    );
    return true;
  }
  clearSentText(text);
  final ok = await ctrl.applySettingMutation(mutation, quiet: true);
  if (ok) {
    ctrl.showToast(
      L10nKey.composerSlashSettingUpdated,
      args: <String, Object?>{'setting': l10n.tRawKey(row.labelKey)},
    );
  }
  return true;
}

/// Runs bare slash commands, projected `/` settings verbs, enabled `/<skill>`
/// tokens, and argument commands (`/btw <question>`, `/guide <direction>`, `/draft [note]`).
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
  if (await _tryRunSlashSettingCommand(
    text: text,
    trimmed: trimmed,
    ctrl: ctrl,
    l10n: l10n,
    clearSentText: clearSentText,
  )) {
    return true;
  }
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
        if (ctrl.activeThread?.id == tid &&
            ctrl.session.lastDiagnosticKey == null) {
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
