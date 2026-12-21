import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/app/app_appearance.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/content_direction.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/provider_quick_setup_card.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart'
    show ProviderModelsList;
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_projects.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart'
    show seedProjectGateway, sendKeyChord;
import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled, tapVisible;
import '../support/test_helpers.dart';

Finder _headerSem(String label) => find.descendant(
  of: find.byType(ChatHeaderActions),
  matching: find.bySemanticsLabel(label),
);

BistreIconButton _headerIconBtn(WidgetTester t, String label) => t.widget(
  find
      .ancestor(of: _headerSem(label), matching: find.byType(BistreIconButton))
      .first,
);

Future<void> _drainMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.microtask(() {});
  }
}

void _wireTitleAndForkStubs(RecordingStubGateway gw) {
  gw.on<EngineThread>('generateThreadTitle', (c) {
    final tid = c.arg(0)! as String;
    final i = gw.threads.indexWhere((t) => t.id == tid);
    final o = gw.threads[i];
    return gw.threads[i] = EngineThread(
      id: o.id,
      workspaceId: o.workspaceId,
      title: 'Generated title',
      mode: o.mode,
      assistantId: o.assistantId,
      isPinned: o.isPinned,
      createdAtMs: o.createdAtMs,
      updatedAtMs: ++gw.clock,
    );
  });
  gw.on<EngineThread>('forkThread', (c) {
    final ts = ++gw.clock;
    final fork = EngineThread(
      id: 'thread-fork-${gw.threads.length + 1}',
      workspaceId: 'ws-default',
      title: 'Branched chat',
      mode: 'act',
      createdAtMs: ts,
      updatedAtMs: ts,
    );
    gw.threads.add(fork);
    return fork;
  });
}

void main() {
  testWidgets(
    'unseen completed reply stays marked unread after restart until opened',
    (t) async {
      final (gw, unseen, never, seen) = await seedUnreadRunsGateway();
      await withShell(t, gw: gw, (s) async {
        final c = s.controller, rs = c.threadRunState;
        const idle = ThreadRunState.idle;
        expect(
          (c.activeThread?.id, rs(unseen.id), rs(seen.id), rs(never.id)),
          (seen.id, ThreadRunState.doneUnread, idle, idle),
        );
        await pumpAct(t, () => c.selectThread(unseen.id), false);
        expect(
          (
            rs(unseen.id),
            await gw.getKvMeta('thread.last_viewed_rev:${unseen.id}'),
          ),
          (idle, '1'),
        );
      });
    },
  );

  testWidgets(
    'title generation dispatches, surfaces failures, follows direction, and uses locale',
    (t) async {
      const det = FolioController.extractDiagnosticDetail;
      const p = 'diag.provider.request_failed:http_400;reason=';
      expect(
        det(StateError('AnyhowException(${p}Step list required)')),
        'http_400;reason=Step list required',
      );
      expect(
        FolioController.extractDiagnosticReason(
          det('Exception: ${p}Field (x) invalid'),
        ),
        'Field (x) invalid',
      );
      expect(
        det('AnyhowException(diag.ota.verify_failed:sig_mismatch)'),
        'sig_mismatch',
      );

      final gw1 = seedTitleGen(
        title: 'Freshly Generated Title',
        msgs: const [
          'Tell me about Rust traits',
          'Traits define shared behavior.',
        ],
      );
      await withShell(t, gw: gw1, (s) async {
        final regen = iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle));
        expect(regen, findsAtLeastNWidgets(1));
        await tapVisible(t, regen.first);
        expect(gw1.callsTo('generateThreadTitle'), hasLength(1));
        expect(s.controller.activeThread?.title, 'Freshly Generated Title');
        expect(find.text('Freshly Generated Title'), findsWidgets);
      });
      final gw2 = seedTitleGen(title: 'Auto First Turn Title');
      await withShell(t, gw: gw2, (s) async {
        final ok = await s.controller.submitPassage(
          'How does Rust ownership prevent data races?',
        );
        await t.pumpAndSettle();
        expect(
          (ok, s.controller.activeThread?.title),
          (true, 'Auto First Turn Title'),
        );
        expect(gw2.callsTo('generateThreadTitle'), hasLength(1));
      });
      const why = 'Model rejected title request';
      final gw3 = seedTitleGen(
        err: 'AnyhowException($p$why)',
        msgs: const ['Explain Raft consensus'],
      );
      await withShell(t, gw: gw3, (s) async {
        await tapVisible(
          t,
          iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle)).first,
        );
        expect(find.byType(ComposerNotice), findsOne);
        expect(s.controller.lastDiagnosticReason, why);
        expect(find.textContaining(why), findsOne);
      });
      const ar = 'مرحبا بالعالم';
      await pumpThemed(
        t,
        const OwnDirection(text: ar, child: Text(ar)),
        withOverlay: false,
      );
      final dir = find
          .ancestor(
            of: find.byType(Text),
            matching: find.byType(Directionality),
          )
          .first;
      expect(t.widget<Directionality>(dir).textDirection, TextDirection.rtl);
      await withShell(t, (s) async {
        s.controller.defaultThreadTitle = 'محادثة جديدة';
        await pumpAct(t, s.controller.createNewFolio);
        expect(s.controller.activeThread?.title, 'محادثة جديدة');
      });
    },
  );

  testWidgets(
    'BistreApp CTA, Settings, provider CRUD, streaming DAG, Unlimited budget, OTA, and RTL',
    (t) async {
      final gw = seedTitleGen(
        title: 'Bistre Chat',
        connected: false,
        thread: false,
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        void has(List<String> xs) {
          for (final x in xs) expect(find.text(x), findsOne);
        }

        Future<void> tapAll(List<String> xs) async {
          for (final x in xs) await tapVisible(t, find.text(x));
        }

        Finder edIn(String k) => find.descendant(
          of: find.byKey(Key(k)),
          matching: find.byType(EditableText),
        );

        expect(find.bySemanticsLabel('Send'), findsNothing);
        has(const [
          'Connect an AI provider',
          'Connect and start chatting',
          'Open full provider settings',
        ]);
        await tapVisible(t, find.text('Open full provider settings'));
        expect(find.text('Back to chat'), findsOne);
        for (final n in 'OpenAI,Google Gemini,Anthropic,OpenRouter'.split(','))
          expect(find.text(n), findsWidgets);
        await t.enterText(
          edIn('provider_api_key_input'),
          'sk-test-demo-key-9988',
        );
        await tapAll(const ['Save key', 'Load models']);
        await tapVisible(
          t,
          find.descendant(
            of: find.byType(ProviderModelsList),
            matching: find.text(kTestChatModel),
          ),
        );
        await pumpAct(t, c.dismissToast);
        await tapVisible(t, find.text('Anthropic').first);
        await tapAll(const ['Delete provider', 'Click again to delete']);
        expect(find.text('Anthropic'), findsNothing);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.trust));
        final sw = find.byType(BistreSwitch).first;
        await tapVisible(t, sw);
        expect(t.widget<BistreSwitch>(sw).value, isTrue);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.updates));
        await tapVisible(t, find.text('Check for updates'));
        has(const ['Update available: v2.6.0', 'Verified']);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        await t.enterText(edIn('composer_input'), 'Xin chào từ Bistre: مرحبا');
        await t.pump();
        await tapVisible(t, find.bySemanticsLabel('Send'));
        has(const ['Reply draft #1', 'fn main() {}']);
        await tapVisible(t, find.bySemanticsLabel('Try again').last);
        has(const ['Reply draft #2', '2 / 2']);
        await tapVisible(t, find.bySemanticsLabel('Previous version'));
        has(const ['Reply draft #1', '1 / 2']);
        await pumpAct(t, c.toggleInspector);
        expect(find.text('Export Markdown'), findsOne);
        await pumpAct(t, c.toggleInspector);
        const mods = [LogicalKeyboardKey.controlLeft];
        await sendKeyChord(t, mods, LogicalKeyboardKey.keyK);
        expect(find.text('Quick actions'), findsOne);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        c.dismissToast();
        await openSettingsOn(s, SettingsTab.appearance);
        await scrollSettingsTo(t, find.text('Tiếng Việt'));
        await tapVisible(t, find.text('Tiếng Việt'));
        expect(find.text('Quay lại trò chuyện'), findsOne);
        await scrollSettingsTo(t, find.text('العربية'));
        await tapVisible(t, find.text('العربية'));
        final ar = find.text('العودة إلى المحادثة');
        expect(ar, findsOne);
        expect(Directionality.of(t.element(ar)), TextDirection.rtl);
        c.closeSettings();
      });
    },
  );

  testWidgets(
    'branch mutations guard stale switches, regen undo cancels target thread, and delete cleans split pane',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final a = gw.seedThread(title: 'Alpha', updatedAtMs: 2000);
      final b = gw.seedThread(title: 'Beta', updatedAtMs: 1000);
      final uA = gw.seedNode(threadId: a.id, role: 'user', content: 'Q-A');
      final rA = gw.seedNode(
        threadId: a.id,
        parentId: uA.id,
        role: 'assistant',
        content: 'R-A',
      );
      gw.seedNode(threadId: b.id, role: 'user', content: 'Q-B');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        expect(c.activeThread?.id, a.id);

        // Stale edit completing after switching to Beta must not overwrite Beta's nodes.
        gw.gate('editUserNodeAndStream');
        final editFut = c.editUserMessageAndResend(uA.id, 'Edited Q-A');
        await c.selectThread(b.id);
        await pumpFrames(t);
        gw.release('editUserNodeAndStream');
        await editFut;
        await pumpFrames(t);
        expect(c.activeThread?.id, b.id);
        expect(c.visibleBranchNodes.single.content, 'Q-B');

        // Regenerate on Alpha, switch to Beta, tap Undo toast: cancels Alpha, never Beta.
        await c.selectThread(a.id);
        await pumpFrames(t);
        await c.regenerateFromAssistantNode(rA);
        gw.emit(RunStartedEvent(threadId: a.id, nodeId: 'r-new'));
        gw.emit(RunStartedEvent(threadId: b.id, nodeId: 'b-live'));
        await c.selectThread(b.id);
        await pumpFrames(t);
        c.toast.value?.onAction?.call();
        await pumpFrames(t);
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          contains(a.id),
        );
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          isNot(contains(b.id)),
        );

        // Deleting a thread open in SplitSecondaryPane clears its maps and closes split view.
        c.toggleSplitView(secondaryThreadId: a.id);
        c.attachLocalFile('/tmp/alpha.txt', threadId: a.id);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (true, a.id));
        await c.deleteThread(a.id);
        await pumpFrames(t);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (false, null));
        expect(c.isThreadStreaming(a.id), isFalse);
      });
    },
  );

  testWidgets(
    'context menu Move to project relocates single chat and clears back',
    (t) async {
      final (gw, loose, _) = _seedSidebarFixture();
      await withShell(t, gw: gw, (s) async {
        final row = _sidebarText(loose.title);
        expect(row, findsOneWidget);

        await t.tap(row, buttons: kSecondaryButton);
        await t.pumpAndSettle();

        final moveEntry = find.text(s.t(L10nKey.threadMoveToProject));
        expect(moveEntry, findsOneWidget);
        await t.tap(moveEntry);
        await t.pumpAndSettle();

        expect(find.byType(SidebarProjectPickerDialog), findsOneWidget);
        await t.tap(
          find.descendant(
            of: find.byType(SidebarProjectPickerDialog),
            matching: find.text('Novel'),
          ),
        );
        await t.pumpAndSettle();
        expect(
          s.controller.threads.firstWhere((x) => x.id == loose.id).workspaceId,
          'p1',
        );

        await t.tap(_sidebarText(loose.title), buttons: kSecondaryButton);
        await t.pumpAndSettle();
        await t.tap(find.text(s.t(L10nKey.threadMoveToProject)));
        await t.pumpAndSettle();
        await t.tap(
          find.descendant(
            of: find.byType(SidebarProjectPickerDialog),
            matching: find.text(s.t(L10nKey.chatInspectorNoProject)),
          ),
        );
        await t.pumpAndSettle();
        expect(
          s.controller.threads.firstWhere((x) => x.id == loose.id).workspaceId,
          'ws-default',
        );
      });
    },
  );

  testWidgets('selection mode supports bulk move, pin/unpin, and select all', (
    t,
  ) async {
    final (gw, t1, t2) = _seedSidebarFixture();
    await withShell(t, gw: gw, (s) async {
      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
      await t.pumpAndSettle();
      expect(find.byType(SidebarBulkActionBar), findsOneWidget);

      await t.tap(_sidebarText(t1.title));
      await t.tap(_sidebarText(t2.title));
      await t.pumpAndSettle();

      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkMove)));
      await t.pumpAndSettle();
      await t.tap(
        find.descendant(
          of: find.byType(SidebarProjectPickerDialog),
          matching: find.text('Novel'),
        ),
      );
      await t.pumpAndSettle();

      expect(gw.callsTo('moveThreadsToProjectBatch'), hasLength(1));
      expect(
        s.controller.threads.firstWhere((x) => x.id == t1.id).workspaceId,
        'p1',
      );
      expect(
        s.controller.threads.firstWhere((x) => x.id == t2.id).workspaceId,
        'p1',
      );
      expect(find.byType(SidebarBulkActionBar), findsNothing);

      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkSelectAll)));
      await t.pumpAndSettle();
      await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkPin)));
      await t.pumpAndSettle();

      expect(gw.callsTo('setThreadsPinnedBatch'), hasLength(1));
      expect(s.controller.threads.every((x) => x.isPinned), isTrue);
    });
  });

  testWidgets(
    'bulk delete supports 8s Undo restore and commits atomically on expiry',
    (t) async {
      final (gw, t1, t2) = _seedSidebarFixture();
      await withShell(t, gw: gw, (s) async {
        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
        await t.pumpAndSettle();
        await t.tap(_sidebarText(t1.title));
        await t.tap(_sidebarText(t2.title));
        await t.pumpAndSettle();

        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkDelete)));
        await t.pumpAndSettle();

        expect(gw.callsTo('deleteThreadsBatch'), isEmpty);
        expect(s.controller.threads.any((x) => x.id == t1.id), isFalse);
        expect(s.controller.threads.any((x) => x.id == t2.id), isFalse);

        final undo = find.text(s.t(L10nKey.toastUndo));
        expect(undo, findsOneWidget);
        await t.tap(undo);
        await t.pumpAndSettle();

        expect(gw.callsTo('deleteThreadsBatch'), isEmpty);
        expect(s.controller.threads.any((x) => x.id == t1.id), isTrue);
        expect(s.controller.threads.any((x) => x.id == t2.id), isTrue);

        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
        await t.pumpAndSettle();
        await t.tap(_sidebarText(t1.title));
        await t.tap(_sidebarText(t2.title));
        await t.pumpAndSettle();
        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarBulkDelete)));
        await t.pump();

        for (var i = 0; i < 9; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        await t.pumpAndSettle();

        expect(gw.callsTo('deleteThreadsBatch'), hasLength(1));
        expect(gw.threads.any((x) => x.id == t1.id), isFalse);
        expect(gw.threads.any((x) => x.id == t2.id), isFalse);
      });
    },
  );

  testWidgets(
    'selectThread batches deferred extras into at most one rebuild per region',
    (tester) async {
      final (gw, first, second) = seedThreadPair(
        'First',
        'Second',
        firstMsg: 'hello',
      );
      final firstId = first.id;
      final secondId = second.id;
      gw
        ..kvMeta['thread_spend_limit:$secondId'] = '2500000'
        ..on<List<EngineGroundingSource>>(
          'listThreadGrounding',
          (c) => c.arg(0) == secondId ? _kTestGrounding : const [],
        )
        ..on<List<EngineChatFile>>(
          'listChatFiles',
          (c) => c.arg(0) == secondId ? _kTestChatFiles : const [],
        )
        ..on<List<EngineBackgroundTask>>(
          'listBackgroundTasks',
          (c) => c.args['threadId'] == secondId ? _kTestBgTasks : const [],
        );

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        expect(ctrl.activeThread?.id, firstId);
        for (final m in _kGatedExtras) {
          gw.gate(m);
        }

        await ctrl.selectThread(secondId);
        await tester.pump();

        final counter = _RegionRebuildCounter()..attach();

        // Release each deferred extra on a separate frame to simulate staggered FFI completions.
        for (var i = 0; i < _kGatedExtras.length - 1; i++) {
          gw.release(_kGatedExtras[i]);
          await tester.pump();
          expect(counter.feed, 0);
          expect(counter.composer, 0);
          expect(counter.sidebar, 0);
          expect(counter.header, 0);
        }

        gw.release(_kGatedExtras.last);
        await tester.pump();
        await tester.pump();

        expect(counter.feed, lessThanOrEqualTo(1));
        expect(counter.composer, lessThanOrEqualTo(1));
        expect(counter.sidebar, lessThanOrEqualTo(1));
        expect(counter.header, lessThanOrEqualTo(1));
        expect(ctrl.groundingFor('n1'), hasLength(1));
        expect(ctrl.chatFiles, hasLength(1));
        expect(ctrl.backgroundTasks, hasLength(1));
        expect(ctrl.activeChatSpendLimitMicros, 2500000);
      });
    },
  );

  testWidgets(
    'SidebarChatEntriesCache invalidates on workspace change and RTL renders cleanly',
    (t) async {
      final (gw, loose, _) = _seedSidebarFixture();
      await withShell(t, gw: gw, locale: 'ar', (s) async {
        final cache = SidebarChatEntriesCache();
        final before = cache.resolve(
          ctrl: s.controller,
          threads: s.controller.threads,
          collapsedProjects: const <String>{},
          withProjects: true,
        );
        expect(
          before.whereType<ChatListThread>().any(
            (e) => e.thread.id == loose.id && e.inProject,
          ),
          isFalse,
        );

        await pumpAct(
          t,
          () => s.controller.moveThreadToProject(loose.id, 'p1'),
        );
        final after = cache.resolve(
          ctrl: s.controller,
          threads: s.controller.threads,
          collapsedProjects: const <String>{},
          withProjects: true,
        );
        expect(
          after.whereType<ChatListThread>().any(
            (e) => e.thread.id == loose.id && e.inProject,
          ),
          isTrue,
        );

        await t.tap(find.bySemanticsLabel(s.t(L10nKey.sidebarSelectChats)));
        await t.pumpAndSettle();
        expect(find.byType(SidebarBulkActionBar), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  Finder editableIn(String key) => find.descendant(
    of: find.byKey(Key(key)),
    matching: find.byType(EditableText),
  );

  testWidgets(
    'inline quick-setup connects starter provider, hides card, and focuses composer',
    (t) async {
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, (s) async {
        expect(find.byType(FolioComposer), findsNothing);
        expect(find.byType(ProviderQuickSetupCard), findsOneWidget);
        for (final label in const [
          'OpenAI',
          'Google Gemini',
          'Anthropic',
          'OpenRouter',
          'Local or custom server',
        ]) {
          expect(find.text(label), findsOneWidget);
        }
        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_chip_anthropic')),
        );
        expect(find.text('Paste your Anthropic API key'), findsOneWidget);
        final editable = editableIn('quick_setup_api_key_input');
        expect(t.widget<EditableText>(editable).obscureText, isTrue);
        await tapVisible(t, find.byKey(const Key('quick_setup_toggle_key')));
        expect(t.widget<EditableText>(editable).obscureText, isFalse);

        await t.enterText(editable, 'sk-ant-inline-test-1234');
        await t.pump();
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        await t.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(find.byType(ProviderQuickSetupCard), findsNothing);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(
          t
              .widget<EditableText>(editableIn('composer_input'))
              .focusNode
              .hasFocus,
          isTrue,
        );
      });
    },
  );

  testWidgets(
    'deferred thread extras discard stale completions after switching threads',
    (tester) async {
      final (gw, first, second) = seedThreadPair(
        'First',
        'Second',
        firstMsg: 'hello',
      );
      final firstId = first.id;
      final secondId = second.id;
      gw.on<List<EngineChatFile>>(
        'listChatFiles',
        (c) => c.arg(0) == secondId ? _kTestChatFiles : const [],
      );

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        gw.gate('listChatFiles');

        await ctrl.selectThread(secondId);
        await tester.pump();

        await ctrl.selectThread(firstId);
        await tester.pump();

        gw.release('listChatFiles');
        await tester.pump();
        await tester.pump();

        expect(ctrl.activeThread?.id, firstId);
        expect(ctrl.chatFiles, isEmpty);
      });
    },
  );

  testWidgets(
    'catalog and backgroundTasks mutations do not rebuild FolioMessageFeed or FolioSidebar',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineChatFile>>('listChatFiles', (_) => _kTestChatFiles)
        ..on<List<EngineBackgroundTask>>(
          'listBackgroundTasks',
          (_) => _kTestBgTasks,
        );

      await withShell(tester, gw: gw, (shell) async {
        final ctrl = shell.controller;
        final counter = _RegionRebuildCounter()..attach();

        ctrl.catalog.notify();
        await tester.pump();
        await ctrl.refreshChatFiles();
        await tester.pump();

        ctrl.session.chatState.backgroundTasks = _kTestBgTasks;
        ctrl.session.notify();
        await tester.pump();
        await ctrl.refreshBackgroundTasks();
        await tester.pump();

        expect(counter.feed, 0);
        expect(counter.sidebar, 0);
        expect(counter.composer, 0);

        ctrl.threadStore.notify();
        await tester.pump();
        expect(counter.feed, greaterThan(0));

        counter.reset();
        ctrl.session.notifySidebarRun();
        await tester.pump();
        expect(counter.sidebar, greaterThan(0));
        expect(counter.feed, 0);
      });
    },
  );

  test(
    'non-preference notifications skip currentAppearance and syncContextUsage',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = _CountingFolioController(gateway: gw);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await ctrl.bootstrap('memory');
      final initialAppearance = ctrl.appearance.value;
      ctrl
        ..appearanceBuildCount = 0
        ..contextUsageSyncCount = 0;

      ctrl.notify(StoreMask.catalog);
      ctrl.notify(StoreMask.run);
      ctrl.notify(StoreMask.media);
      ctrl.notify(StoreMask.thread);
      ctrl.toggleInspector();
      await ctrl.refreshBackgroundTasks();
      await ctrl.refreshChatFiles();

      expect(ctrl.appearanceBuildCount, 0);
      expect(ctrl.contextUsageSyncCount, 0);
      expect(identical(ctrl.appearance.value, initialAppearance), isTrue);

      ctrl.toggleTheme();
      expect(ctrl.appearanceBuildCount, 1);
      expect(ctrl.contextUsageSyncCount, 0);
      expect(ctrl.appearance.value, isNot(equals(initialAppearance)));

      ctrl.notify(StoreMask.thread | StoreMask.contextUsage);
      expect(ctrl.appearanceBuildCount, 1);
      expect(ctrl.contextUsageSyncCount, 1);
    },
  );

  test('loadAgentWorkspaceConfig and loadThreadKvExtras batch KV reads concurrently', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'First', updatedAtMs: 100);
    final n1 = gw.seedNode(threadId: t1.id, role: 'user', content: 'Pinned');
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    await _drainMicrotasks();

    final wsPending = <String, Completer<String?>>{};
    gw.on<String?>('getKvMeta', (call) {
      final key = call.arg(0)! as String;
      return wsPending.putIfAbsent(key, Completer<String?>.new).future;
    });
    final wsFuture = c.loadAgentWorkspaceConfig();
    await _drainMicrotasks();
    expect(wsPending.keys.toSet(), <String>{
      'agent.workspace_root',
      'agent.web_search',
      'agent.tool_permissions',
      'agent.mcp_servers',
    });
    wsPending['agent.workspace_root']!.complete('/tmp/ws');
    wsPending['agent.web_search']!.complete('https://search.example.invalid');
    wsPending['agent.tool_permissions']!.complete('{"bash":"allow"}');
    wsPending['agent.mcp_servers']!.complete(
      jsonEncode(<Map<String, Object?>>[
        <String, Object?>{
          'id': 'mcp-1',
          'name': 'Docs',
          'endpoint': 'https://mcp.example.invalid',
          'enabled': true,
        },
      ]),
    );
    await wsFuture;
    expect(
      (c.appWorkspaceRootPath, c.webSearchEndpoint, c.mcpServers.single.id),
      ('/tmp/ws', 'https://search.example.invalid', 'mcp-1'),
    );

    wsPending.clear();
    gw.calls.clear();
    final gen = c.threadStore.threadGeneration;
    final emptyExtras = c.loadThreadKvExtras(t1.id, gen);
    await _drainMicrotasks();
    expect(wsPending.keys.toSet(), <String>{
      'thread_pinned_nodes:${t1.id}',
      'thread_spend_limit:${t1.id}',
      'thread_reply_prefill:${t1.id}',
    });
    wsPending['thread_pinned_nodes:${t1.id}']!.complete('[]');
    wsPending['thread_spend_limit:${t1.id}']!.complete('250000');
    wsPending['thread_reply_prefill:${t1.id}']!.complete('draft prefill');
    await emptyExtras;
    expect(gw.callsTo('listPinnedNodes'), isEmpty);
    expect(
      (c.threadStore.replyPrefill, c.threadStore.activeChatSpendLimitMicros),
      ('draft prefill', 250000),
    );

    wsPending.clear();
    gw.calls.clear();
    final pinnedExtras = c.loadThreadKvExtras(t1.id, gen);
    await _drainMicrotasks();
    wsPending['thread_pinned_nodes:${t1.id}']!.complete(
      jsonEncode(<String>[n1.id]),
    );
    wsPending['thread_spend_limit:${t1.id}']!.complete('');
    wsPending['thread_reply_prefill:${t1.id}']!.complete('with pin');
    await pinnedExtras;
    expect(gw.callsTo('listPinnedNodes').length, 1);
    expect(c.threadStore.pinnedNodeIds, <String>{n1.id});

    wsPending.clear();
    final staleExtras = c.loadThreadKvExtras(t1.id, gen);
    await _drainMicrotasks();
    c.threadStore.threadGeneration++;
    wsPending['thread_pinned_nodes:${t1.id}']!.complete('[]');
    wsPending['thread_spend_limit:${t1.id}']!.complete('999');
    wsPending['thread_reply_prefill:${t1.id}']!.complete('stale');
    await staleExtras;
    expect(c.threadStore.replyPrefill, 'with pin');

    c.dispose();
    await gw.shutdown();
  });

  test(
    'createNewFolio and onAppResumed dispatch independent reads concurrently',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..seedThread(title: 'Older', updatedAtMs: 5);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await c.bootstrap('/tmp/test');
      await _drainMicrotasks();
      gw.calls.clear();

      gw
        ..gate('listNodesWindow')
        ..gate('getHealth')
        ..gate('getStorageStats');
      final createFuture = c.createNewFolio(title: 'Fresh folio');
      await _drainMicrotasks();
      expect(gw.callsTo('listThreads'), isEmpty);
      expect(
        (
          gw.callsTo('listNodesWindow').length,
          gw.callsTo('getHealth').length,
          gw.callsTo('getStorageStats').length,
        ),
        (1, 1, 1),
      );
      gw
        ..release('listNodesWindow')
        ..release('getHealth')
        ..release('getStorageStats');
      await createFuture;
      expect(c.activeThread?.title, 'Fresh folio');

      final tid = c.activeThread!.id;
      c.session.liveRuns[tid] = 'live-node-1';
      gw.calls.clear();
      gw
        ..gate('notifyPowerEvent')
        ..gate('listAgentRuns')
        ..gate('pendingToolApprovals');
      final resumeFuture = c.onAppResumed();
      await _drainMicrotasks();
      expect(
        (
          gw.callsTo('notifyPowerEvent').length,
          gw.callsTo('listAgentRuns').length,
          gw.callsTo('pendingToolApprovals').length,
        ),
        (1, 1, 1),
      );
      gw
        ..release('notifyPowerEvent')
        ..release('listAgentRuns')
        ..release('pendingToolApprovals');
      await resumeFuture;
      expect(c.session.liveRuns, isEmpty);

      c.session.liveRuns[tid] = 'live-node-2';
      gw.calls.clear();
      gw.on<int>(
        'notifyPowerEvent',
        (_) => throw StateError('diag.power.unavailable'),
      );
      await c.onAppResumed();
      expect(
        (
          gw.callsTo('listAgentRuns').length,
          gw.callsTo('pendingToolApprovals').length,
        ),
        (1, 1),
      );
      expect(c.session.liveRuns, isEmpty);

      c.dispose();
      await gw.shutdown();
    },
  );

  test('all eight single-thread mutations update in place with zero listThreads calls', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    gw.assistants.add(
      const EngineAssistant(
        id: 'assistant-2',
        name: 'Reviewer',
        roleSubtitle: 'Code review',
        systemPrompt: 'Be concise.',
        defaultMode: 'act',
        badgeCode: 'RV',
        isBuiltin: false,
        createdAtMs: 1,
      ),
    );
    _wireTitleAndForkStubs(gw);
    gw.on<EngineNode>(
      'sendAndStreamReply',
      (call) => gw.seedNode(
        threadId: call.named['threadId']! as String,
        parentId: call.named['parentId'] as String?,
        role: 'user',
        content: call.named['userContent']! as String,
      ),
    );
    gw
      ..seedThread(title: 'First', updatedAtMs: 20)
      ..seedThread(title: 'Second', updatedAtMs: 10)
      ..clock = 100;
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    await _drainMicrotasks();
    gw.calls.clear();

    await c.createNewFolio(title: 'Third');
    final createdId = c.activeThread!.id;
    expect(c.threads.first.id, createdId);

    await c.renameThread(createdId, 'Renamed third');
    expect(c.activeThread?.title, 'Renamed third');

    await c.togglePinThread(createdId);
    expect(c.activeThread?.isPinned, isTrue);

    await c.updateActiveThreadOverrides(
      providerIdOverride: 'openai',
      modelIdOverride: kTestChatModel,
    );
    expect(c.activeThread?.modelIdOverride, kTestChatModel);

    await c.selectAssistant('assistant-2');
    expect(c.activeThread?.assistantId, 'assistant-2');

    expect(await c.submitPassage('Hello world'), isTrue);
    final userNodeId = c.nodes.firstWhere((n) => n.role == 'user').id;

    await c.regenerateThreadTitle(createdId);
    expect(c.activeThread?.title, 'Generated title');

    await c.branchIntoNewChat(userNodeId);
    expect(c.activeThread?.title, 'Branched chat');
    expect(gw.callsTo('listThreads'), isEmpty);

    c.dispose();
    await gw.shutdown();
  });

  test('upsertThread enforces SQLite ordering, skips pending deletes, and scales to 500 threads', () async {
    final store = ThreadStore(defaultThreadTitle: 'New chat');
    EngineThread make(String id, int ts, {bool pinned = false}) => EngineThread(
      id: id,
      workspaceId: 'ws-default',
      title: id,
      mode: 'act',
      isPinned: pinned,
      createdAtMs: ts,
      updatedAtMs: ts,
    );
    store
      ..threads = <EngineThread>[
        make('t3', 150, pinned: true),
        make('t2', 200),
        make('t1', 100),
      ]
      ..activeThread = make('t1', 100);
    store.upsertThread(make('t1', 300), reorder: true);
    expect(store.threads.map((t) => t.id).toList(), <String>['t3', 't1', 't2']);
    store.upsertThread(make('t2', 400, pinned: true), reorder: true);
    expect(store.threads.map((t) => t.id).toList(), <String>['t2', 't3', 't1']);
    store.upsertThread(make('t2', 400), reorder: true);
    expect(store.threads.map((t) => t.id).toList(), <String>['t3', 't2', 't1']);
    store.pendingThreadDeletes.register('t4');
    store.upsertThread(make('t4', 500), reorder: true);
    expect(store.threads.any((t) => t.id == 't4'), isFalse);
    store.dispose();

    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    for (var i = 1; i <= 500; i++) {
      gw.seedThread(title: 'Thread $i', updatedAtMs: i * 10);
    }
    gw.clock = 6000;
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    await _drainMicrotasks();
    gw.calls.clear();

    final targetId = c.threads.last.id;
    await c.renameThread(targetId, 'Updated 1');
    await c.togglePinThread(targetId);
    await c.updateActiveThreadOverrides(
      threadId: targetId,
      modelIdOverride: kTestChatModel,
    );
    await c.createNewFolio(title: 'Thread 501');
    await c.submitPassage('Scale check');

    expect(gw.callsTo('listThreads'), isEmpty);
    expect((c.threads.length, c.threads.first.id), (501, targetId));
    expect(
      (c.threads.first.isPinned, c.threads[1].title),
      (true, 'Thread 501'),
    );

    c.dispose();
    await gw.shutdown();
  });

  testWidgets(
    'inline quick-setup connects local server, preserves errors, and adapts to 200% RTL',
    (t) async {
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, (s) async {
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        expect(find.text('Paste an API key to continue.'), findsOneWidget);
        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_chip_custom')),
        );
        await t.enterText(
          editableIn('quick_setup_server_url_input'),
          'not-a-url',
        );
        await t.pump();
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        expect(
          find.text(
            'Enter a valid server URL starting with http:// or https://.',
          ),
          findsOneWidget,
        );
        expect(
          t
              .widget<EditableText>(editableIn('quick_setup_server_url_input'))
              .controller
              .text,
          'not-a-url',
        );
        await t.enterText(
          editableIn('quick_setup_server_url_input'),
          'http://127.0.0.1:11434/v1',
        );
        await t.enterText(
          editableIn('quick_setup_model_input'),
          kTestLocalModel,
        );
        await t.pump();
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        await t.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(s.controller.providers.last.dialect, 'custom_openai');
        expect(s.controller.providers.last.defaultModel, kTestLocalModel);
        expect(
          t
              .widget<EditableText>(editableIn('composer_input'))
              .focusNode
              .hasFocus,
          isTrue,
        );
      });

      for (final (layout, locale) in const [
        (ShellLayout.phone, 'en'),
        (ShellLayout.phone, 'ar'),
        (ShellLayout.desktop, 'ar'),
      ]) {
        await withShell(
          t,
          gw: RecordingStubGateway(),
          layout: layout,
          scale: 2.0,
          locale: locale,
          (s) async {
            expect(find.byType(ProviderQuickSetupCard), findsOneWidget);
            expect(t.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'ContextGaugeRing omits bare 0 label when limit is null or zero and used is 0',
    (t) async {
      await pumpFresh(
        t,
        const ContextGaugeRing(usage: EngineContextBreakdown.empty),
      );
      expect(find.text('0'), findsNothing);
      await pumpFresh(
        t,
        const ContextGaugeRing(
          usage: EngineContextBreakdown.empty,
          limitTokens: 0,
        ),
      );
      expect(find.text('0'), findsNothing);
      await pumpFresh(
        t,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 240, count: 2),
            ],
            totalSent: 240,
          ),
        ),
      );
      expect(find.text('240'), findsOneWidget);
    },
  );

  testWidgets(
    'Desktop header exposes search, inspector, split view, and shortcut tooltips',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        final searchLabel = s.t(L10nKey.shellHeaderSearchMessages);
        final inspectorLabel = s.t(L10nKey.chatInspectorTitle);
        final splitLabel = s.t(L10nKey.paletteSplitView);
        final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
        final searchTooltip = formatHeaderTooltip(
          s.l10n,
          searchLabel,
          c.shortcutFor('search'),
        );
        final actionsTooltip = formatHeaderTooltip(
          s.l10n,
          actionsLabel,
          c.shortcutFor('palette'),
        );

        expect(_headerSem(searchLabel), findsOneWidget);
        expect(_headerSem(inspectorLabel), findsOneWidget);
        expect(_headerSem(splitLabel), findsOneWidget);
        expect(_headerSem(actionsLabel), findsOneWidget);
        expect(_headerIconBtn(t, searchLabel).tooltip, searchTooltip);
        expect(searchTooltip, contains(c.shortcutFor('search')));
        expect(
          find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.byWidgetPredicate(
              (w) => w is HoverHint && w.message == actionsTooltip,
            ),
          ),
          findsOneWidget,
        );
        expect(_headerIconBtn(t, searchLabel).active, isFalse);

        await tapSettled(t, _headerSem(searchLabel));
        expect(c.searchPanelOpen, isTrue);
        expect(_headerIconBtn(t, searchLabel).active, isTrue);
        await tapSettled(t, _headerSem(searchLabel));
        expect(c.searchPanelOpen, isFalse);

        await tapSettled(t, _headerSem(inspectorLabel));
        expect(c.inspectorOpen, isTrue);
        expect(_headerIconBtn(t, inspectorLabel).active, isTrue);
        await tapSettled(t, _headerSem(inspectorLabel));
        expect(c.inspectorOpen, isFalse);

        await tapSettled(t, _headerSem(splitLabel));
        expect(c.splitViewOpen, isTrue);
        expect(_headerIconBtn(t, splitLabel).active, isTrue);
        await tapSettled(t, _headerSem(splitLabel));
        expect(c.splitViewOpen, isFalse);
      });
    },
  );

  testWidgets(
    'Narrow desktop (< 960 dp) hides split view while keeping search and inspector',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        t.view.physicalSize = const Size(840, 820);
        if (c.sidebarOpen) c.toggleSidebar();
        await t.pumpAndSettle();

        final searchLabel = s.t(L10nKey.shellHeaderSearchMessages);
        final inspectorLabel = s.t(L10nKey.chatInspectorTitle);
        expect(_headerSem(s.t(L10nKey.paletteSplitView)), findsNothing);
        expect(_headerSem(searchLabel), findsOneWidget);
        expect(_headerSem(inspectorLabel), findsOneWidget);

        await tapSettled(t, _headerSem(inspectorLabel));
        expect(c.inspectorOpen, isTrue);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Phone header keeps compact controls and overflow menu triggers all chat actions',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final c = s.controller;
        final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
        final actions = find.byType(ChatHeaderActions);
        expect(_headerSem(s.t(L10nKey.studioTitle)), findsNothing);
        expect(_headerSem(s.t(L10nKey.sidebarSettings)), findsNothing);
        expect(
          find.descendant(of: actions, matching: find.byType(HoverHint)),
          findsNWidgets(2),
        );

        await tapSettled(t, _headerSem(actionsLabel));
        expect(
          find.text(s.t(L10nKey.shellHeaderSearchMessages)),
          findsOneWidget,
        );
        expect(find.text(s.t(L10nKey.chatInspectorTitle)), findsOneWidget);
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsOneWidget);
        expect(find.text(s.t(L10nKey.threadRegenerateTitle)), findsNothing);

        await tapSettled(t, find.text(s.t(L10nKey.shortcutPalette)));
        expect(c.commandPaletteOpen, isTrue);
        await popRoute(t);
        expect(c.commandPaletteOpen, isFalse);

        await c.submitPassage('Hello from phone');
        await t.pumpAndSettle();

        await tapSettled(t, _headerSem(actionsLabel));
        expect(find.text(s.t(L10nKey.threadPin)), findsOneWidget);
        expect(find.text(s.t(L10nKey.threadRegenerateTitle)), findsOneWidget);
        await tapSettled(t, find.text(s.t(L10nKey.threadPin)));
        expect(c.activeThread?.isPinned, isTrue);

        await tapSettled(t, _headerSem(actionsLabel));
        expect(find.text(s.t(L10nKey.threadUnpin)), findsOneWidget);
        await tapSettled(t, find.text(s.t(L10nKey.chatInspectorTitle)));
        expect(c.inspectorOpen, isTrue);
      });
    },
  );

  testWidgets(
    'Escape and Android Back dismiss overflow popover before underlying panels',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final c = s.controller;
        final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
        await tapSettled(t, _headerSem(actionsLabel));
        await tapSettled(t, find.text(s.t(L10nKey.shellHeaderSearchMessages)));
        expect(c.searchPanelOpen, isTrue);

        await tapSettled(t, _headerSem(actionsLabel));
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsOneWidget);

        await popRoute(t);
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsNothing);
        expect(c.searchPanelOpen, isTrue);

        await tapSettled(t, _headerSem(actionsLabel));
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsNothing);
        expect(c.searchPanelOpen, isTrue);

        await popRoute(t);
        expect(c.searchPanelOpen, isFalse);
      });
    },
  );

  testWidgets(
    'Header actions and overflow popover render cleanly at 200% text scale in RTL',
    (t) async {
      for (final layout in const <ShellLayout>[
        ShellLayout.desktop,
        ShellLayout.phone,
      ]) {
        await withShell(t, layout: layout, locale: 'ar', scale: 2.0, (s) async {
          final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
          expect(_headerSem(actionsLabel), findsOneWidget);
          await tapSettled(t, _headerSem(actionsLabel));
          expect(
            find.text(s.t(L10nKey.shellHeaderSearchMessages)),
            findsOneWidget,
          );
          expect(find.text(s.t(L10nKey.chatInspectorTitle)), findsOneWidget);
          expect(find.text(s.t(L10nKey.shortcutPalette)), findsOneWidget);
          expect(t.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'header search counter, CommandPalette, and TabSwitcherModal expose live regions',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        (bool, String) liveState(Finder f) {
          final n = t.getSemantics(f);
          return (n.getSemanticsData().flagsCollection.isLiveRegion, n.label);
        }

        final gw = seedTripGateway();
        for (var i = 0; i < 4; i++) {
          gw.seedThread(title: 'Topic $i', updatedAtMs: 500 + i);
        }
        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          c.toggleSearchPanel();
          await pumpFrames(t, 4);
          final searchInput = find.descendant(
            of: find.byWidgetPredicate(
              (w) =>
                  w is QuillInput &&
                  w.placeholder == s.t(L10nKey.shellSearchPlaceholder),
            ),
            matching: find.byType(EditableText),
          );
          await t.enterText(searchInput, 'Porto');
          await t.pump(const Duration(milliseconds: 300));
          await pumpFrames(t, 4);
          await t.pump(BistreLiveStatus.defaultDebounce);
          await pumpFrames(t, 2);
          final countText = s.t(L10nKey.shellSearchResults, {
            'count': c.searchHits.length,
          });
          expect(
            liveState(
              find.ancestor(
                of: find.text(countText),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, countText),
          );

          c.toggleCommandPalette();
          await pumpFrames(t, 4);
          await t.enterText(
            find.descendant(
              of: find.byType(CommandPalette),
              matching: find.byType(EditableText),
            ),
            'zzzz_no_match',
          );
          await t.pump(BistreLiveStatus.defaultDebounce);
          expect(
            liveState(
              find.descendant(
                of: find.byType(CommandPalette),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, s.t(L10nKey.paletteEmpty)),
          );
          c.toggleCommandPalette();
          await pumpFrames(t, 2);

          for (var i = 0; i < 3; i++) {
            await c.createNewFolio(title: 'Tab $i');
          }
          c.openTabSwitcher();
          await pumpFrames(t, 4);
          await t.enterText(
            find.descendant(
              of: find.byType(TabSwitcherModal),
              matching: find.byType(EditableText),
            ),
            'zzzz_no_match',
          );
          await t.pump(BistreLiveStatus.defaultDebounce);
          expect(
            liveState(
              find.descendant(
                of: find.byType(TabSwitcherModal),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, s.t(L10nKey.shellTabsNoMatches)),
          );
          c.closeTabSwitcher();
          await pumpFrames(t, 2);
        });
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets('MessageNavRail empty search exposes live-region semantics', (
    t,
  ) async {
    final sem = t.ensureSemantics();
    try {
      await pumpThemed(
        t,
        buildNavRail(const [
          EngineNode(
            id: 'n1',
            threadId: 't1',
            role: 'user',
            content: 'Hello world',
            createdAtMs: 1000,
          ),
          EngineNode(
            id: 'n2',
            threadId: 't1',
            parentId: 'n1',
            role: 'assistant',
            content: 'Hi there',
            createdAtMs: 1001,
          ),
        ], (_) {}),
      );
      final l10n = loadShellCatalogs();
      await tapVisible(t, iconButtonByLabel(l10n.t(L10nKey.chatNavMap)));
      await t.enterText(find.byType(EditableText).last, 'zzzz_no_match');
      await t.pump(BistreLiveStatus.defaultDebounce);
      final navEmpty = l10n.t(L10nKey.sidebarEmptyFiltered);
      final node = t.getSemantics(
        find.ancestor(
          of: find.text(navEmpty),
          matching: find.byType(BistreLiveStatus),
        ),
      );
      expect(
        (node.getSemanticsData().flagsCollection.isLiveRegion, node.label),
        (true, navEmpty),
      );
    } finally {
      sem.dispose();
    }
  });
}

Finder _sidebarText(String s) =>
    find.descendant(of: find.byType(FolioSidebar), matching: find.text(s));

(RecordingStubGateway, EngineThread, EngineThread) _seedSidebarFixture() {
  final (gw, _) = seedProjectGateway();
  final loose = gw.threads.firstWhere((t) => t.workspaceId != 'p1');
  final extra = gw.seedThread(title: 'Second Loose', updatedAtMs: 3000);
  return (gw, loose, extra);
}

class _CountingFolioController extends FolioController {
  _CountingFolioController({required super.gateway})
    : super(defaultThreadTitle: 'New chat');

  int appearanceBuildCount = 0;
  int contextUsageSyncCount = 0;

  @override
  AppAppearance currentAppearance() {
    appearanceBuildCount++;
    return super.currentAppearance();
  }

  @override
  void syncContextUsage() {
    contextUsageSyncCount++;
    super.syncContextUsage();
  }
}

class _RegionRebuildCounter {
  int feed = 0;
  int composer = 0;
  int sidebar = 0;
  int header = 0;

  void reset() {
    feed = 0;
    composer = 0;
    sidebar = 0;
    header = 0;
  }

  void attach() {
    final prev = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      prev?.call(element, builtOnce);
      final w = element.widget;
      if (w is FolioMessageFeed) feed++;
      if (w is FolioComposer) composer++;
      if (w is FolioSidebar) sidebar++;
      if (w is HeaderTitleRow) header++;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = prev);
  }
}

const _kGatedExtras = <String>[
  'getKvMeta',
  'listThreadGrounding',
  'listExcludedNodes',
  'listChatFiles',
  'listBackgroundTasks',
];

const _kTestGrounding = <EngineGroundingSource>[
  EngineGroundingSource(
    nodeId: 'n1',
    url: 'https://example.com',
    title: 'Doc',
    citedText: 'snippet',
  ),
];

const _kTestChatFiles = <EngineChatFile>[
  EngineChatFile(
    nodeId: 'n1',
    fromUser: true,
    name: 'notes.md',
    mimeType: 'text/markdown',
    sizeBytes: 42,
    blobRelPath: 'blobs/notes.md',
    createdAtMs: 1,
  ),
];

const _kTestBgTasks = <EngineBackgroundTask>[
  EngineBackgroundTask(
    id: 'bg1',
    threadId: 't2',
    label: 'Echo',
    command: 'echo hi',
    status: 'running',
    startedAtMs: 1,
  ),
];
