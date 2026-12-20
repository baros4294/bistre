import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
List<String> _texts(ShellHarness s) =>
    s.controller.visibleBranchNodes.map((n) => n.content).toList();
Future<void> _settle(WidgetTester t) => pumpFrames(t, 6);
const _tap = tapVisible;
const _open = openChatShell;

void main() {
  test('plain text drops Markdown marks and keeps lines, lists, and code', () {
    expect(
      markdownToPlainText(
        '# Plan\n> **Bold** and *soft* with `code`\n- see [docs](https://x.y)\n'
        '```dart\nfinal a_b = 2 * 3;\n```\nsnake_case_name stays, `__init__` too',
      ),
      'Plan\nBold and soft with code\n- see docs\nfinal a_b = 2 * 3;\n'
      'snake_case_name stays, __init__ too',
    );
  });

  testWidgets('exclude context, edit reply, confirm regen, history limit', (
    t,
  ) async {
    final gw = seedTripGateway();
    await _open(t, gw, (s) async {
      final reply = s.controller.visibleBranchNodes.last;
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionExcludeContext)));
      expect(s.controller.isExcluded(reply.id), isTrue);
      expect(find.text(s.t(L10nKey.chatExcludedNote)), findsOne);
      final left = gw.callsTo('setNodeExcluded').single;
      expect((left.args['nodeId'], left.args['excluded']), (reply.id, true));
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionIncludeContext)));
      expect(s.controller.isExcluded(reply.id), isFalse);
      expect(find.text(s.t(L10nKey.chatExcludedNote)), findsNothing);

      final editBtn = iconButtonByLabel(s.t(L10nKey.chatActionEditReply));
      if (editBtn.evaluate().isEmpty) {
        await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      }
      await _tap(t, editBtn);
      await t.enterText(_ed('Porto.'), 'Porto, then Braga.');
      await _tap(t, _btn(s.t(L10nKey.chatActionSaveVersion)));
      expect(gw.callsTo('editReply').single.args['nodeId'], reply.id);
      final shown = s.controller.visibleBranchNodes.last;
      expect(
        (shown.content, shown.usageMeta?.editedFrom, shown.parentId),
        ('Porto, then Braga.', reply.id, reply.parentId),
      );

      await s.controller.saveUiPrefs(
        s.controller.uiPrefs.copyWith(confirmBeforeRegenerating: true),
        quiet: true,
      );
      await _settle(t);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)).last);
      expect(gw.callsTo('regenerateReply'), isEmpty);
      await _tap(
        t,
        iconButtonByLabel(s.t(L10nKey.chatActionRegenerateConfirm)).last,
      );
      expect(gw.callsTo('regenerateReply'), hasLength(1));

      await s.controller.setHistoryMessageLimit(20);
      expect(
        (
          s.controller.historyMessageLimit,
          await gw.getKvMeta(kHistoryLimitKvKey),
        ),
        (20, '20'),
      );
      await s.controller.setHistoryMessageLimit(7);
      expect(await gw.getKvMeta(kHistoryLimitKvKey), '20');
    });
  });

  testWidgets('branch, rewind, clear, and long user message Show more', (
    t,
  ) async {
    final gw = seedTripGateway(twoTurns: true);
    await _open(t, gw, (s) async {
      final src = s.controller.activeThread?.id;
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionBranchNewChat)));
      expect(gw.callsTo('forkThread').single.args['threadId'], src);
      expect(s.controller.activeThread?.id, isNot(src));
      expect(_texts(s), ['Where to?', 'Lisbon.', 'And then?', 'Porto.']);
      expect(s.controller.toastKey, L10nKey.toastBranched);

      await s.controller.rewindLastTurn();
      await _settle(t);
      expect(_texts(s), ['Where to?', 'Lisbon.']);
      await s.controller.clearActiveMessages();
      await _settle(t);
      expect(_texts(s), isEmpty);
      expect(
        (s.controller.activeThread?.title, s.controller.toastKey),
        ('Trip', L10nKey.toastMessagesCleared),
      );
    });

    final long = List<String>.generate(400, (i) => 'line $i').join('\n');
    await _open(t, seedTripGateway(twoTurns: true, secondQ: long), (s) async {
      final more = _btn(s.t(L10nKey.chatActionShowMore));
      expect(more, findsOne);
      expect(find.textContaining('line 399', findRichText: true), findsOne);
      final text = find.textContaining('line 0', findRichText: true);
      final clip = find
          .ancestor(of: text, matching: find.byType(ClipRect))
          .first;
      expect(
        t.getSize(clip).height,
        lessThanOrEqualTo(kCollapsedMessageHeight + 1),
      );
      await _tap(t, more);
      expect(_btn(s.t(L10nKey.chatActionShowLess)), findsOne);
      expect(t.getSize(text).height, greaterThan(kCollapsedMessageHeight * 4));
    });
  });

  testWidgets(
    'FloatingVoicePill, RunsDockPanel error, and PassageItem actions expose live regions',
    (t) async {
      mockHostChannel(t, (_) => null);
      final sem = t.ensureSemantics();
      try {
        final gw = seedTripGateway()
          ..on<EngineInspectedRequest>(
            'inspectNextRequest',
            (_) => throw StateError('diag.provider.headers_invalid'),
          )
          ..on<String>(
            'startLiveVoiceSession',
            (_) => throw StateError('diag.voice.mic_unavailable'),
          );
        await _open(t, gw, (s) async {
          final c = s.controller;
          (bool, String) liveState(Finder f) {
            final n = t.getSemantics(f);
            return (n.getSemanticsData().flagsCollection.isLiveRegion, n.label);
          }

          // PassageItem copy & regenerate confirmations announce immediately.
          final passageLive = find.descendant(
            of: find.byType(PassageItem).last,
            matching: find.byType(BistreLiveStatus),
          );
          await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionCopy)).last);
          expect(liveState(passageLive), (true, s.t(L10nKey.chatActionCopied)));

          await c.saveUiPrefs(
            c.uiPrefs.copyWith(confirmBeforeRegenerating: true),
            quiet: true,
          );
          await t.pump(const Duration(milliseconds: 1600));
          await _tap(
            t,
            iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)).last,
          );
          expect(liveState(passageLive), (
            true,
            s.t(L10nKey.chatActionRegenerateConfirm),
          ));

          // FloatingVoicePill announces paused status and immediate error.
          await c.pauseDictation();
          await t.pump();
          final voiceLive = find.descendant(
            of: find.byType(FloatingVoicePill),
            matching: find.byType(BistreLiveStatus),
          );
          expect(liveState(voiceLive), (true, s.t(L10nKey.voicePillPaused)));
          await c.escalateDictationToLiveVoice();
          await t.pump();
          expect(liveState(voiceLive), (
            true,
            s.l10n.tRawKey('diag.voice.mic_unavailable'),
          ));
          await c.stopLiveVoice();
          await c.stopDictation();

          // RunsDockPanel Next request error announces immediately.
          c.toggleStudioPane();
          await _settle(t);
          await _tap(t, find.text(s.t(L10nKey.studioTabPrompt)));
          await c.refreshPromptInspector();
          await _settle(t);
          final runsLive = find.descendant(
            of: find.byType(RunsDockPanel),
            matching: find.byType(BistreLiveStatus),
          );
          expect(liveState(runsLive), (
            true,
            s.t(L10nKey.diagProviderHeadersInvalid),
          ));
        });
      } finally {
        sem.dispose();
      }
    },
  );
}
