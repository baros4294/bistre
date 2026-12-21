import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/feed/content_direction.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart'
    show ProviderModelsList;
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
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
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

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

        expect(find.bySemanticsLabel('Send'), findsOne);
        has(const ['Connect an AI provider', 'Add API Key']);
        await tapVisible(t, find.text('Add API Key'));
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
}

Finder _sidebarText(String s) =>
    find.descendant(of: find.byType(FolioSidebar), matching: find.text(s));

(RecordingStubGateway, EngineThread, EngineThread) _seedSidebarFixture() {
  final (gw, _) = seedProjectGateway();
  final loose = gw.threads.firstWhere((t) => t.workspaceId != 'p1');
  final extra = gw.seedThread(title: 'Second Loose', updatedAtMs: 3000);
  return (gw, loose, extra);
}
