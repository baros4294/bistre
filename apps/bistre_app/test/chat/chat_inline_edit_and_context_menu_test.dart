import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/wallet_cap_bump_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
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

(bool, String) _liveState(WidgetTester t, Finder finder) {
  final node = t.getSemantics(finder);
  return (node.getSemanticsData().flagsCollection.isLiveRegion, node.label);
}

Future<FolioController> _makeController({RecordingStubGateway? gateway}) async {
  final gw = gateway ?? RecordingStubGateway(seedConnectedOpenAi: true);
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
  await ctrl.bootstrap('memory');
  return ctrl;
}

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
    'VerticalFuzzyPicker exposes debounced live status on zero matches without moving focus',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        final l10n = await pumpFresh(
          t,
          Center(
            child: SizedBox(
              width: 320,
              child: VerticalFuzzyPicker<String>(
                items: const <String>['Alpha', 'Beta'],
                labelOf: (s) => s,
                searchFieldsOf: (s) => <String>[s],
                isSelected: (_) => false,
                onSelected: (_) {},
                searchPlaceholder: 'Filter items',
              ),
            ),
          ),
        );
        final input = find.descendant(
          of: find.byType(VerticalFuzzyPicker<String>),
          matching: find.byType(EditableText),
        );
        await t.tap(input);
        await t.pump();
        final focusBefore = FocusManager.instance.primaryFocus;
        await t.enterText(input, 'zzzz_no_match');
        await t.pump();
        await t.pump(BistreLiveStatus.defaultDebounce);

        final live = find.descendant(
          of: find.byType(VerticalFuzzyPicker<String>),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, live), (true, l10n.t(L10nKey.commonNoMatches)));
        expect(FocusManager.instance.primaryFocus, same(focusBefore));
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'ModelPickerPopover exposes debounced live status for disconnected and zero-match queries',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        Widget host(FolioController ctrl) {
          final link = LayerLink();
          return Stack(
            children: [
              CompositedTransformTarget(
                link: link,
                child: const SizedBox(width: 40, height: 24),
              ),
              ModelPickerPopover(
                controller: ctrl,
                link: link,
                onDismiss: () {},
              ),
            ],
          );
        }

        final disconnectedGw = RecordingStubGateway()
          ..on<List<EngineProvider>>(
            'listProviders',
            (_) => const <EngineProvider>[],
          );
        final disconnected = await _makeController(gateway: disconnectedGw);
        final l10n = await pumpFresh(t, host(disconnected));
        final live = find.descendant(
          of: find.byType(ModelPickerPopover),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, live), (
          true,
          l10n.t(L10nKey.providerStatusNotConnected),
        ));

        final connectedGw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<List<EngineProviderModel>>(
            'fetchProviderModels',
            (_) => const <EngineProviderModel>[
              EngineProviderModel(id: kTestChatModel, displayName: 'Chat 1'),
              EngineProviderModel(id: kTestMiniModel, displayName: 'Mini 1'),
              EngineProviderModel(
                id: kTestReasoningModel,
                displayName: 'Reason 1',
              ),
              EngineProviderModel(id: kTestProModel, displayName: 'Pro 1'),
              EngineProviderModel(id: kTestLocalModel, displayName: 'Local 1'),
            ],
          );
        final connected = await _makeController(gateway: connectedGw);
        await connected.fetchModelsForProvider('openai');
        await pumpFresh(t, host(connected));
        final searchInput = find.descendant(
          of: find.byType(ModelPickerPopover),
          matching: find.byType(EditableText),
        );
        await t.tap(searchInput);
        await t.pump();
        final focusBefore = FocusManager.instance.primaryFocus;
        await t.enterText(searchInput, 'zzz1');
        await t.pump();
        final firstMsg = l10n.t(L10nKey.chatModelNoMatches, <String, Object?>{
          'query': 'zzz1',
        });
        expect(_liveState(t, live), (true, firstMsg));
        await t.enterText(searchInput, 'zzz2');
        await t.pump(const Duration(milliseconds: 150));
        expect(_liveState(t, live), (true, firstMsg));
        await t.pump(BistreLiveStatus.defaultDebounce);
        expect(_liveState(t, live), (
          true,
          l10n.t(L10nKey.chatModelNoMatches, <String, Object?>{
            'query': 'zzz2',
          }),
        ));
        expect(FocusManager.instance.primaryFocus, same(focusBefore));
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'SidebarEmptyListState and SidebarBulkActionBar expose live regions immediately',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        final l10n = await pumpFresh(
          t,
          const SidebarEmptyListState(
            icon: BistreUiIcon.pin,
            emptyText: 'No pinned chats yet',
          ),
        );
        expect(
          _liveState(
            t,
            find.descendant(
              of: find.byType(SidebarEmptyListState),
              matching: find.byType(BistreLiveStatus),
            ),
          ),
          (true, 'No pinned chats yet'),
        );

        var count = 1;
        var confirming = false;
        late StateSetter setHostState;
        await pumpFresh(
          t,
          StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return Center(
                child: SizedBox(
                  width: 320,
                  child: SidebarBulkActionBar(
                    selectedCount: count,
                    allVisibleSelected: false,
                    allSelectedPinned: false,
                    isConfirmingDelete: confirming,
                    hasVisibleThreads: true,
                    onToggleSelectAll: () {},
                    onMove: () {},
                    onTogglePin: () {},
                    onDelete: () => setState(() => confirming = true),
                    onCancel: () {},
                  ),
                ),
              );
            },
          ),
        );

        String countLabel(int n) => l10n.t(
          L10nKey.sidebarBulkSelectedCount,
          <String, Object?>{'count': n},
        );
        final barLive = find.descendant(
          of: find.byType(SidebarBulkActionBar),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, barLive.first), (true, countLabel(1)));
        expect(_liveState(t, barLive.last), (true, ''));

        setHostState(() => count = 2);
        await t.pump();
        expect(_liveState(t, barLive.first), (true, countLabel(2)));

        await t.tap(find.text(l10n.t(L10nKey.sidebarBulkDelete)));
        await t.pump();
        expect(_liveState(t, barLive.last), (
          true,
          l10n.t(L10nKey.threadConfirmDelete),
        ));
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'ChatInspectorDrawer and WalletCapBumpBar announce confirmation and invalid amount immediately',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = await seedConversation(gw, title: 'Notes');
        final ctrl = await _makeController(gateway: gw);
        await ctrl.selectThread(thread.id);
        final l10n = await pumpFresh(
          t,
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: ChatInspectorDrawer(controller: ctrl),
          ),
        );
        final clearBtn = find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.chatInspectorClearMessages),
        );
        final drawerLive = find.descendant(
          of: find.byType(ChatInspectorDrawer),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, drawerLive), (true, ''));
        await t.ensureVisible(clearBtn);
        await t.tap(clearBtn);
        await t.pump();
        expect(_liveState(t, drawerLive), (
          true,
          l10n.t(L10nKey.chatInspectorClearConfirm),
        ));

        await pumpFresh(
          t,
          Center(
            child: SizedBox(
              width: 480,
              child: WalletCapBumpBar(controller: ctrl, isChatCap: false),
            ),
          ),
        );
        final bumpLive = find.descendant(
          of: find.byType(WalletCapBumpBar),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, bumpLive), (true, ''));
        final input = find.descendant(
          of: find.byKey(const ValueKey<String>('wallet_bump_custom_input')),
          matching: find.byType(EditableText),
        );
        await t.tap(input);
        await t.pump();
        final focusBefore = FocusManager.instance.primaryFocus;
        await t.enterText(input, 'not-a-number');
        await t.tap(find.byKey(const ValueKey<String>('wallet_bump_apply')));
        await t.pump();
        expect(_liveState(t, bumpLive), (
          true,
          l10n.t(L10nKey.settingsBudgetInvalidAmount),
        ));
        expect(FocusManager.instance.primaryFocus, same(focusBefore));
      } finally {
        sem.dispose();
      }
    },
  );
}
