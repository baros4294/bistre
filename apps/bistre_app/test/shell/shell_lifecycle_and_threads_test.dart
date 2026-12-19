import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/feed/content_direction.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show sendKeyChord;
import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

Finder _txt(String s) => find.text(s);
Finder _sem(String s) => find.bySemanticsLabel(s);
Finder _edIn(String k) => find.descendant(
  of: find.byKey(Key(k)),
  matching: find.byType(EditableText),
);
const _tap = tapVisible, _do = pumpAct;
Future<String> _titleOf(ShellHarness s, String id) async =>
    (await s.gateway.listThreads()).firstWhere((t) => t.id == id).title;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('sidebar day groups and phone/desktop/200%/RTL shell matrix', (
    t,
  ) async {
    final now = DateTime(2026, 3, 14, 10, 30);
    int d(int m, int day, [int h = 0]) =>
        DateTime(2026, m, day, h).millisecondsSinceEpoch;
    final dayGw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..seedThread(title: 'From yesterday', updatedAtMs: d(3, 13, 12))
      ..seedThread(title: 'From January', updatedAtMs: d(1, 2));
    await withShell(t, gw: dayGw, clock: () => now, (s) async {
      expect(_txt('From yesterday'), findsWidgets);
      expect(_txt(s.t(L10nKey.sidebarGroupYesterday)), findsOne);
      expect(_txt(s.t(L10nKey.sidebarGroupOlder)), findsOne);
    });
    for (final lo in ShellLayout.values)
      for (final sc in const [1.0, 2.0])
        for (final lc in const ['en', 'ar'])
          await withShell(t, layout: lo, scale: sc, locale: lc, (s) async {
            expect(t.takeException(), isNull, reason: '$lo x$sc $lc');
            expect(s.l10n.activeLocale, lc);
          });
  });

  testWidgets(
    'delete chat stops run, keeps Undo, flushes on close, preserves Default Models',
    (t) async {
      final (gw, chat, other) = seedThreadPair('Busy', 'Other');
      Iterable<Object?> args(String m) => gw.callsTo(m).map((c) => c.arg(0));
      void life(AppLifecycleState st) =>
          t.binding.handleAppLifecycleStateChanged(st);
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        gw.emit(RunStartedEvent(threadId: chat.id, nodeId: 'live'));
        await t.pump();
        await _do(t, () => c.deleteThread(chat.id), false);
        expect(args('cancelActiveRun'), contains(chat.id));
        expect(
          (c.threads.any((x) => x.id == chat.id), c.toastActionKey),
          (false, L10nKey.toastUndo),
        );
        final undo = _txt(s.t(L10nKey.toastUndo));
        expect(undo, findsOne);
        await _do(t, () => life(AppLifecycleState.inactive), false);
        expect(gw.callsTo('deleteThread'), isEmpty);
        await _tap(t, undo);
        expect(c.threads.any((x) => x.id == chat.id), isTrue);
        expect((await gw.listThreads()).map((x) => x.id), contains(chat.id));
        life(AppLifecycleState.resumed);
        await c.deleteThread(other.id);
        expect(gw.callsTo('deleteThread'), isEmpty);
        await c.flushPendingDeletes();
        expect(args('deleteThread'), [other.id]);
      });
      await withShell(t, gw: await seedZaiDefaultModelGateway(), (s) async {
        final c = s.controller;
        (String?, String, String) snap() => (
          c.activeProvider?.id,
          c.activeModelId,
          c.activeProviderModelDisplay,
        );
        expect(snap(), ('zai', 'alpha-pro', 'alpha-pro'));
        await c.deleteThread(c.activeThread!.id);
        await pumpFrames(t);
        expect(snap(), ('zai', 'alpha-pro', 'alpha-pro'));
      });
    },
  );

  test('deleteThread on only chat and clearAllThreads keep 1 open tab; failed boot recovers', () async {
    final gw = RecordingStubGateway();
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    expect((c.threads.length, c.openTabs.length), (1, 1));
    final onlyId = c.threads.first.id;
    await c.deleteThread(onlyId);
    final t0 = c.threads.first.id;
    expect(
      (c.threads.length, c.openTabs.length, c.openTabs.first.id),
      (1, 1, t0),
    );
    expect(t0, isNot(onlyId));
    await c.createNewFolio();
    expect(c.threads.length, 2);
    await c.clearAllThreads();
    expect((c.threads.length, c.openTabs.length), (1, 1));
    c.dispose();
    await gw.shutdown();

    final gw2 = seedFailingInitGateway();
    final c2 = FolioController(
      gateway: gw2,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    expect(c2.bootState, BootState.loading);
    await c2.bootstrap('memory');
    expect(c2.bootState, BootState.failed);
    await c2.retryBootstrap();
    expect((c2.bootState, c2.threads.isNotEmpty), (BootState.ready, true));
    c2.dispose();
    await gw2.shutdown();
  });

  testWidgets(
    'thread switch isolates Enter sends, late replies, mode updates, and slow node loads',
    (t) async {
      (RecordingStubGateway, EngineThread, EngineThread) ab() =>
          seedThreadPair('Chat A', 'Chat B', firstMsg: 'earlier message in A');
      for (final lo in ShellLayout.values) {
        final (gw, a, b) = ab();
        await withShell(t, layout: lo, gw: gw, (s) async {
          expect(s.controller.activeThread?.id, a.id);
          gw.gate('listNodesWindow');
          final sw = s.controller.selectThread(b.id);
          await t.pump();
          await t.enterText(find.byType(EditableText).last, 'meant for A');
          await _do(t, () => t.sendKeyEvent(LogicalKeyboardKey.enter), false);
          gw.release('listNodesWindow');
          await _do(t, () => sw);
          final sends = gw.callsTo('sendAndStreamReply').toList();
          for (final x in sends) {
            final p = x.args['parentId'],
                nodes = await gw.listNodes(x.args['threadId']! as String);
            expect(p == null || nodes.any((n) => n.id == p), isTrue);
          }
          expect(sends.where((x) => x.args['threadId'] == b.id), isEmpty);
          expect(s.controller.activeThread?.id, b.id);
        });
      }
      Future<void> gated(
        String rpc,
        Future<Object?> Function(FolioController) act,
        Future<void> Function(ShellHarness, EngineThread, EngineThread) check,
      ) async {
        final (gw, a, b) = ab();
        await withShell(t, gw: gw, (s) async {
          expect(s.controller.activeThread?.id, a.id);
          gw.gate(rpc);
          final pending = act(s.controller);
          await t.pump();
          await _do(t, () => s.controller.selectThread(b.id), false);
          gw.release(rpc);
          await _do(t, () => pending);
          await check(s, a, b);
        });
      }

      await gated('sendAndStreamReply', (c) => c.submitPassage('still for A'), (
        s,
        a,
        b,
      ) async {
        expect(s.controller.activeThread?.id, b.id);
        expect(s.controller.nodes.where((n) => n.threadId == a.id), isEmpty);
      });
      await gated('updateThread', (c) => c.setActiveThreadMode('plan'), (
        s,
        a,
        b,
      ) async {
        final c = s.controller;
        expect((c.activeThread?.id, c.activeThread?.mode), (b.id, b.mode));
        expect(
          (await s.gateway.listThreads()).firstWhere((x) => x.id == a.id).mode,
          'plan',
        );
      });
      final (c4, gw4, slowId, fastId, gate) = await bootSlowFastController();
      final sw = c4.selectThread(slowId);
      await c4.selectThread(fastId);
      gate.complete();
      await sw;
      expect(c4.activeThread?.id, fastId);
      expect(c4.nodes.every((n) => n.threadId == fastId), isTrue);
      c4.dispose();
      await gw4.shutdown();
    },
  );

  testWidgets(
    'inline title rename saves on Enter/blur, cancels on Esc/switch, and fits header',
    (t) async {
      final ed = find.byWidgetPredicate(
        (w) =>
            w is EditableText &&
            w.focusNode.debugLabel != 'composer' &&
            w.controller.text.startsWith('Trip'),
      );
      Future<void> run(
        String text,
        Future<void> Function(ShellHarness, EngineThread, EngineThread) fn, {
        ShellLayout lo = ShellLayout.desktop,
        bool stream = false,
      }) async {
        final (gw, a, b) = seedThreadPair('Trip', 'Other chat');
        await withShell(t, layout: lo, gw: gw, (s) async {
          final hdr = find.descendant(
            of: find.byType(BistreScaffold).first,
            matching: _txt('Trip'),
          );
          await _tap(t, hdr.first);
          expect(ed, findsOne);
          if (stream) {
            gw.emit(RunStartedEvent(threadId: a.id, nodeId: 'live'));
            await t.pump();
          }
          if (lo != ShellLayout.desktop || text == 'Trip to Hue') {
            expect(t.getSize(ed).width, lessThanOrEqualTo(420));
          }
          await t.enterText(ed, text);
          await fn(s, a, b);
        });
      }

      for (final lo in ShellLayout.values) {
        await run('Trip to Hue', lo: lo, (s, a, _) async {
          await t.testTextInput.receiveAction(TextInputAction.done);
          await t.pumpAndSettle();
          expect(await _titleOf(s, a.id), 'Trip to Hue');
          expect(_txt('Trip to Hue'), findsWidgets);
        });
      }
      await run('Trip plans', (s, a, _) async {
        await _do(t, () => t.tapAt(const Offset(640, 400)));
        expect(await _titleOf(s, a.id), 'Trip plans');
      });
      await run('Trip typo', stream: true, (s, a, _) async {
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pump(const Duration(milliseconds: 300));
        expect(await _titleOf(s, a.id), 'Trip');
        expect(s.gateway.callsTo('cancelActiveRun'), isEmpty);
        expect(ed, findsNothing);
      });
      await run('Trip half typed', (s, _, b) async {
        await _do(t, () => s.controller.selectThread(b.id));
        expect(ed, findsNothing);
        expect(await _titleOf(s, b.id), 'Other chat');
        expect(s.t(L10nKey.threadRenamePlaceholder), isNotEmpty);
      });
    },
  );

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
        await _do(t, () => c.selectThread(unseen.id), false);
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
        await _tap(t, regen.first);
        expect(gw1.callsTo('generateThreadTitle'), hasLength(1));
        expect(s.controller.activeThread?.title, 'Freshly Generated Title');
        expect(_txt('Freshly Generated Title'), findsWidgets);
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
        await _tap(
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
        await _do(t, s.controller.createNewFolio);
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
          for (final x in xs) expect(_txt(x), findsOne);
        }

        Future<void> tapAll(List<String> xs) async {
          for (final x in xs) await _tap(t, _txt(x));
        }

        expect(_sem('Send'), findsOne);
        has(const ['Connect an AI provider', 'Add API Key']);
        await _tap(t, _txt('Add API Key'));
        expect(_txt('Back to chat'), findsOne);
        for (final n in 'OpenAI,Google Gemini,Anthropic,OpenRouter'.split(','))
          expect(_txt(n), findsWidgets);
        await t.enterText(
          _edIn('provider_api_key_input'),
          'sk-test-demo-key-9988',
        );
        await tapAll(const ['Save key', 'Load models', kTestChatModel]);
        await _do(t, c.dismissToast);
        await _tap(t, _txt('Anthropic').first);
        await tapAll(const ['Delete provider', 'Click again to delete']);
        expect(_txt('Anthropic'), findsNothing);
        await _do(t, () => c.setSettingsTab(SettingsTab.trust));
        final sw = find.byType(BistreSwitch).first;
        await _tap(t, sw);
        expect(t.widget<BistreSwitch>(sw).value, isTrue);
        await _do(t, () => c.setSettingsTab(SettingsTab.updates));
        await _tap(t, _txt('Check for updates'));
        has(const ['Update available: v2.6.0', 'Verified']);
        await _do(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        await t.enterText(_edIn('composer_input'), 'Xin chào từ Bistre: مرحبا');
        await t.pump();
        await _tap(t, _sem('Send'));
        has(const ['Reply draft #1', 'fn main() {}']);
        await _tap(t, _sem('Try again').last);
        has(const ['Reply draft #2', '2 / 2']);
        await _tap(t, _sem('Previous version'));
        has(const ['Reply draft #1', '1 / 2']);
        await _do(t, c.toggleInspector);
        expect(_txt('Export Markdown'), findsOne);
        await _do(t, c.toggleInspector);
        const mods = [LogicalKeyboardKey.controlLeft];
        await sendKeyChord(t, mods, LogicalKeyboardKey.keyK);
        expect(_txt('Quick actions'), findsOne);
        await _do(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        c.dismissToast();
        await openSettingsOn(s, SettingsTab.appearance);
        await _tap(t, _txt('Tiếng Việt'));
        expect(_txt('Quay lại trò chuyện'), findsOne);
        await _tap(t, _txt('العربية'));
        final ar = _txt('العودة إلى المحادثة');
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
}
