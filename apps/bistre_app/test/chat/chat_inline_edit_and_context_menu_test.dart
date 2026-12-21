import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
Future<void> _settle(WidgetTester t) => pumpFrames(t, 6);
const _tap = tapVisible;
const _open = openChatShell;

void main() {
  testWidgets('inline edit keepalive and single-pass branch index', (t) async {
    final sem = t.ensureSemantics();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    await seedConversation(
      gw,
      title: 'Long',
      messages: 40,
      body: (i) => i.isEven
          ? 'question number $i'
          : 'answer number $i\n\n${'A long paragraph line. ' * 30}',
    );
    await withShell(t, gw: gw, (s) async {
      final feed = find.byType(CustomScrollView).last;
      final sc = find.descendant(of: feed, matching: find.byType(Scrollable));
      final pos = t.state<ScrollableState>(sc.first).position;
      pos.jumpTo(0);
      await pumpFrames(t, 4);
      final first = find.textContaining(
        'question number 0',
        findRichText: true,
      );
      await t.tap(first.first);
      await pumpFrames(t, 4);
      await t.tap(iconButtonByLabel(s.t(L10nKey.chatActionEdit)).first);
      await pumpFrames(t, 4);
      await t.enterText(
        _ed('question number 0'),
        'question number 0, reworded',
      );
      await t.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pump();
      pos.jumpTo(pos.maxScrollExtent);
      await pumpFrames(t, 4);
      expect(first, findsNothing);
      pos.jumpTo(0);
      await pumpFrames(t, 4);
      expect(_ed('question number 0, reworded'), findsOne);
    });
    sem.dispose();

    final gw3 = RecordingStubGateway(seedConnectedOpenAi: true);
    await seedConversation(
      gw3,
      title: 'Big',
      messages: 300,
      body: (i) => 'm$i',
    );
    await _open(t, gw3, layout: ShellLayout.desktop, (s) async {
      await s.controller.loadAllEarlierNodes();
      final before = s.controller.debugBranchIndexBuilds;
      for (final n in s.controller.visibleBranchNodes) {
        s.controller.branchInfoFor(n);
      }
      expect(s.controller.visibleBranchNodes, hasLength(300));
      expect(
        s.controller.debugBranchIndexBuilds - before,
        lessThanOrEqualTo(1),
      );
    });
  });

  testWidgets('user Regen Stop, Previous toast, Copy check, right-click menu', (
    t,
  ) async {
    final writes = mockClipboard(t);
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final th = gw.seedThread(title: 'Retry', updatedAtMs: 1000);
    final user = gw.seedNode(
      threadId: th.id,
      role: 'user',
      content: 'Try again',
    );
    await _open(t, gw, layout: ShellLayout.desktop, (s) async {
      gw.gate('regenerateReply');
      await t.tap(iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)));
      await t.pump();
      expect(s.controller.isStreaming, isTrue);
      expect(find.bySemanticsLabel(s.t(L10nKey.chatActionStop)), findsOne);
      gw.release('regenerateReply');
      await _settle(t);
      expect(gw.callsTo('regenerateReply').single.args['userNodeId'], user.id);

      EngineNode lastReply() => s.controller.visibleBranchNodes.lastWhere(
        (n) => n.role == 'assistant',
      );
      final before = lastReply();
      await s.controller.regenerateFromAssistantNode(before);
      await _settle(t);
      expect(
        (s.controller.toastKey, s.controller.toastActionKey),
        (L10nKey.toastRegenerated, L10nKey.toastRegeneratedPrevious),
      );
      expect(lastReply().id, isNot(before.id));
      await _tap(t, find.text(s.t(L10nKey.toastRegeneratedPrevious)));
      expect(
        (lastReply().id, s.controller.toastKey, s.controller.activeThread?.id),
        (before.id, null, th.id),
      );

      final copyBtn = iconButtonByLabel(s.t(L10nKey.chatActionCopy)).first;
      await t.tap(copyBtn);
      await t.pump();
      final check = iconButtonByLabel(s.t(L10nKey.chatActionCopied));
      expect(check, findsOne);
      await t.pump(const Duration(milliseconds: 1500));
      expect(check, findsNothing);

      final del = s.t(L10nKey.chatActionDelete);
      bool hasDel(Widget w) =>
          w is ContextMenuRegion && w.entries.any((e) => e.label == del);
      final msg = find
          .descendant(
            of: find.byType(FolioMessageFeed),
            matching: find.byWidgetPredicate(hasDel),
          )
          .last;
      await t.tapAt(
        t.getBottomLeft(msg) + const Offset(80, -16),
        buttons: kSecondaryButton,
      );
      await _settle(t);
      final copyItem = find.text(s.t(L10nKey.chatActionCopy));
      expect(copyItem, findsOne);
      expect(find.text(del), findsWidgets);
      await t.tap(copyItem);
      await _settle(t);
      expect(writes.last, isNotEmpty);
      expect(copyItem, findsNothing);

      final side = find.byType(FolioSidebar);
      final row = find
          .descendant(of: side, matching: find.byType(ContextMenuRegion))
          .first;
      await t.tap(row, buttons: kSecondaryButton);
      await _settle(t);
      final ren = find.text(s.t(L10nKey.threadRename));
      expect(ren, findsOne);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(t);
      expect(ren, findsNothing);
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

  testWidgets(
    'BistreDropdown moves roving platform focus, scrolls long menu, and restores trigger focus',
    (tester) async {
      var selected = 'opt-0';
      final options = <BistreDropdownOption<String>>[
        for (var i = 0; i < 14; i++)
          BistreDropdownOption<String>(value: 'opt-$i', label: 'Option $i'),
      ];
      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: Padding(
            padding: const EdgeInsetsDirectional.all(24),
            child: StatefulBuilder(
              builder: (_, setState) => BistreDropdown<String>(
                options: options,
                selected: selected,
                semanticsLabel: 'Choice',
                onSelected: (v) => setState(() => selected = v),
              ),
            ),
          ),
        ),
        settle: true,
      );
      final trigger = find.byType(BistreDropdown<String>);
      await tester.tap(trigger);
      await tester.pumpAndSettle();
      final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_0',
      );
      final menuScroll = tester
          .state<ScrollableState>(
            find.descendant(of: menu, matching: find.byType(Scrollable)),
          )
          .position;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_1',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_13',
      );
      expect(menuScroll.pixels, greaterThan(0));
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_0',
      );
      expect(menuScroll.pixels, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final triggerNode = Focus.of(
        tester.element(
          find.descendant(of: trigger, matching: find.byType(InkText)).first,
        ),
      );
      expect(triggerNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, 'opt-1');
      expect(triggerNode.hasFocus, isTrue);
    },
  );

  testWidgets(
    'CommandPalette keeps query focus, scrolls, and announces active entry on arrow navigation',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      for (var i = 0; i < 16; i++) {
        gw.seedThread(title: 'Topic $i', updatedAtMs: 1000 + i);
      }
      await withShell(tester, gw: gw, (shell) async {
        shell.controller.toggleCommandPalette();
        await tester.pumpAndSettle();
        final palette = find.byType(CommandPalette);
        String liveText() => tester
            .widget<BistreLiveStatus>(
              find.descendant(
                of: find.byType(BistreListboxLiveAnnouncement),
                matching: find.byType(BistreLiveStatus),
              ),
            )
            .announcement;
        final firstAnnouncement = liveText();
        expect(firstAnnouncement, isNotEmpty);
        for (var i = 0; i < 12; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pump();
        }
        await tester.pumpAndSettle();
        final editable = tester.widget<EditableText>(
          find.descendant(of: palette, matching: find.byType(EditableText)),
        );
        expect(editable.focusNode.hasFocus, isTrue);
        expect(liveText(), isNot(firstAnnouncement));
        final pos = tester
            .state<ScrollableState>(
              find
                  .descendant(of: palette, matching: find.byType(Scrollable))
                  .last,
            )
            .position;
        expect(pos.pixels, greaterThan(0));
      });
    },
  );
}
