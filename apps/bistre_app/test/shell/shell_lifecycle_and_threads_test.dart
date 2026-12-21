import 'dart:async';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

Finder _txt(String s) => find.text(s);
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

  test('applySettingsPatch serializes concurrent patches and quiet merges without clobbering', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final c = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    await c.bootstrap('memory');
    addTearDown(() async {
      c.dispose();
      await gw.shutdown();
    });

    gw.gate('saveSettings');
    final p1 = c.applySettingsPatch((s) => s.copyWith(fontSizePx: 18));
    final p2 = c.applySettingsPatch((s) => s.copyWith(theme: 'dark'));
    gw.release('saveSettings');
    await Future.wait(<Future<void>>[p1, p2]);
    expect((c.settings.fontSizePx, c.settings.theme), (18, 'dark'));
    final saved = gw.callsTo('saveSettings').last.arg(0)! as EngineSettings;
    expect((saved.fontSizePx, saved.theme), (18, 'dark'));

    await c.applySettingsPatch(
      (s) => s.copyWith(windowBoundsJson: '{"w":960}'),
      quiet: true,
    );
    await c.applySettingsPatch((s) => s.copyWith(layoutMode: 'open_folio'));
    expect(
      (c.settings.windowBoundsJson, c.settings.layoutMode),
      ('{"w":960}', 'open_folio'),
    );
    final merged = gw.callsTo('saveSettings').last.arg(0)! as EngineSettings;
    expect(
      (merged.windowBoundsJson, merged.layoutMode),
      ('{"w":960}', 'open_folio'),
    );
  });

  testWidgets(
    'CommandPalette arrow keys scroll selection into view and openSettingsAt routes section keys',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      for (var i = 0; i < 18; i++) {
        gw.seedThread(title: 'Topic $i', updatedAtMs: 1000 + i);
      }
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.toggleCommandPalette();
        await t.pumpAndSettle();
        expect(find.byType(CommandPalette), findsOneWidget);
        final pos = t
            .state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(CommandPalette),
                    matching: find.byType(Scrollable),
                  )
                  .last,
            )
            .position;
        expect(pos.pixels, 0.0);
        for (var i = 0; i < 14; i++) {
          await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await t.pump();
        }
        await t.pumpAndSettle();
        expect(pos.pixels, greaterThan(0.0));

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(find.byType(CommandPalette), findsNothing);

        c.openSettingsAt(SettingsTab.providers, sectionKey: 'default_models');
        expect(
          (c.settingsOpen, c.settingsTab, c.pendingSettingsSectionKey),
          (true, SettingsTab.providers, 'default_models'),
        );
        c.clearPendingSettingsSectionKey();
        expect(c.pendingSettingsSectionKey, isNull);
        await t.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'exhausted event resubscribes set diag.daemon.disconnected and reconnect restores',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Resilience');
      final controllers = <StreamController<BistreEvent>>[];
      gw.onSync('subscribeEvents', (_) {
        final ctrl = StreamController<BistreEvent>.broadcast();
        controllers.add(ctrl);
        return ctrl.stream;
      });
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(thread.id);
        await t.pump();
        for (var i = 0; i < SessionStore.kMaxEventResubscribes; i++) {
          await controllers.last.close();
          await t.pump(Duration(milliseconds: (250 << i) + 50));
        }
        await controllers.last.close();
        await t.pump();
        expect(ctrl.session.eventStreamDisconnected, isTrue);
        expect(ctrl.lastDiagnosticKey, 'diag.daemon.disconnected');
        expect(ctrl.lastDiagnosticKey, isNot('diag.runtime.not_initialized'));
        ctrl.session.liveRuns[thread.id] = 'stale-node';
        final subsBefore = controllers.length;
        await ctrl.reconnectEventStream();
        await t.pump();
        expect(gw.callsTo('reconnectEventStream'), hasLength(1));
        expect(controllers.length, greaterThan(subsBefore));
        expect(ctrl.session.eventStreamDisconnected, isFalse);
        expect(ctrl.lastDiagnosticKey, isNull);
        expect(ctrl.isThreadStreaming(thread.id), isFalse);
      });
    },
  );

  testWidgets(
    'ToastNotifier pauses, resumes, extends 10x, warns before expiry, and fires onExpire on replace/dismiss',
    (t) async {
      final clock = _SteppableStopwatch();
      final notifier = ToastNotifier(stopwatch: clock);
      addTearDown(notifier.dispose);
      Future<void> step(Duration d) async {
        clock.advance(d);
        await t.pump(d);
      }

      var expiredA = 0;
      notifier.show(
        ToastMessage(
          L10nKey.toastDeleted,
          extendable: true,
          extensionDuration: const Duration(milliseconds: 500),
          onExpire: () => expiredA++,
        ),
        const Duration(seconds: 6),
      );
      await step(const Duration(milliseconds: 500));
      notifier.pause();
      await step(const Duration(seconds: 1));
      expect((notifier.isPaused, expiredA), (true, 0));
      expect(notifier.remaining, const Duration(milliseconds: 5500));
      notifier.resume();
      await step(const Duration(milliseconds: 500));
      expect(notifier.value?.expiryWarning, isTrue);
      for (var i = 0; i < 10; i++) {
        expect(notifier.extend(), isTrue);
      }
      expect((notifier.canExtend, notifier.extend()), (false, false));
      expect(notifier.value?.expiryWarning, isFalse);
      for (var i = 0; i < 10; i++) {
        await step(const Duration(seconds: 1));
      }
      expect((expiredA, notifier.value), (1, null));

      var expiredB = 0;
      notifier.show(
        ToastMessage(L10nKey.toastDeleted, onExpire: () => expiredB++),
        const Duration(seconds: 1),
      );
      notifier.show(
        const ToastMessage(L10nKey.toastCopied),
        const Duration(seconds: 1),
      );
      expect(expiredB, 1);

      var expiredC = 0;
      notifier.show(
        ToastMessage(L10nKey.toastDeleted, onExpire: () => expiredC++),
        const Duration(seconds: 1),
      );
      notifier.dismiss(triggerExpire: true);
      expect((expiredC, notifier.value), (1, null));
    },
  );

  testWidgets(
    'EventStreamRestoredEvent clears disconnect notice and cancelStreamingFor clears stuck liveRuns',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Auto Restore');
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(thread.id);
        await t.pump();
        ctrl.session.liveRuns[thread.id] = 'live-node-1';
        gw.emit(
          const DiagnosticRaisedEvent(
            key: 'diag.daemon.disconnected',
            detailCode: 'daemon_lost',
          ),
        );
        await t.pump();
        expect(ctrl.session.eventStreamDisconnected, isTrue);
        expect(ctrl.lastDiagnosticKey, 'diag.daemon.disconnected');
        gw.emit(const EventStreamRestoredEvent());
        await t.pump();
        expect(ctrl.session.eventStreamDisconnected, isFalse);
        expect(ctrl.lastDiagnosticKey, isNull);
        expect(ctrl.isThreadStreaming(thread.id), isFalse);

        ctrl.session.liveRuns[thread.id] = 'node-a';
        ctrl.session.eventStreamDisconnected = true;
        await ctrl.cancelStreamingFor(thread.id);
        expect(ctrl.isThreadStreaming(thread.id), isFalse);

        ctrl.session.eventStreamDisconnected = false;
        ctrl.session.liveRuns[thread.id] = 'node-b';
        gw.on<bool>(
          'cancelActiveRun',
          (_) => Future<bool>.error(StateError('diag.daemon.unavailable')),
        );
        await ctrl.cancelStreamingFor(thread.id);
        expect(ctrl.isThreadStreaming(thread.id), isFalse);
        expect(ctrl.lastDiagnosticKey, 'diag.daemon.unavailable');
      });
    },
  );

  testWidgets(
    'ComposerNotice renders declarative Reconnect, Review run, Settings, and Retry actions',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Notice Actions');
      final userNode = gw.seedNode(
        threadId: thread.id,
        role: 'user',
        content: 'Hello',
      );
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(thread.id);
        await t.pump();
        Future<void> tapFixFor(
          String? tid,
          String diagKey,
          L10nKey buttonKey,
        ) async {
          ctrl.session.setDiagnosticFor(tid, diagKey);
          ctrl.notify();
          await t.pump();
          final btn = find.descendant(
            of: find.byType(ComposerNotice),
            matching: find.widgetWithText(EngravedButton, s.t(buttonKey)),
          );
          expect(btn, findsOneWidget);
          await t.tap(btn);
          await t.pump();
        }

        await tapFixFor(
          null,
          'diag.daemon.disconnected',
          L10nKey.chatFixReconnect,
        );
        await tapFixFor(
          null,
          'diag.daemon.unavailable',
          L10nKey.chatFixReconnect,
        );
        expect(gw.callsTo('reconnectEventStream'), hasLength(2));

        await tapFixFor(
          null,
          'diag.run.indeterminate_halt',
          L10nKey.chatFixReviewRun,
        );
        expect(ctrl.studioPaneOpen, isTrue);

        for (final key in const <String>[
          'diag.provider.body_invalid',
          'diag.provider.headers_invalid',
        ]) {
          await tapFixFor(null, key, L10nKey.settingsTabProviders);
          expect(ctrl.settingsOpen, isTrue);
          expect(ctrl.settingsTab, SettingsTab.providers);
          ctrl.closeSettings();
          await t.pump();
        }

        await tapFixFor(
          null,
          'diag.wallet.check_unavailable',
          L10nKey.chatFixSpendingLimit,
        );
        expect(ctrl.settingsTab, SettingsTab.trust);
        ctrl.closeSettings();
        await t.pump();

        for (final key in const <String>[
          'diag.network.captive_portal',
          'diag.storage.io_error',
        ]) {
          final before = gw.callsTo('regenerateReply').length;
          await tapFixFor(thread.id, key, L10nKey.chatActionRegenerate);
          expect(gw.callsTo('regenerateReply').length, before + 1);
          expect(
            gw.callsTo('regenerateReply').last.args['userNodeId'],
            userNode.id,
          );
          ctrl.session.startingRuns.remove(thread.id);
          ctrl.notify();
          await t.pump();
        }
      });
    },
  );

  testWidgets(
    'deleteMessageNode defers delete with Undo toast, reparents middle node, and restores on Undo',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Branch chat');
      final u1 = gw.seedNode(threadId: th.id, role: 'user', content: 'First');
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Middle reply',
      );
      final u2 = gw.seedNode(
        threadId: th.id,
        parentId: a1.id,
        role: 'user',
        content: 'Follow-up',
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [
          u1.id,
          a1.id,
          u2.id,
        ]);
        await _do(t, () => c.deleteMessageNode(a1.id), false);
        expect(gw.callsTo('deleteNode'), isEmpty);
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [u1.id, u2.id]);
        expect(c.visibleBranchNodes.last.parentId, u1.id);
        expect(
          (c.toast.value?.key, c.toastActionKey),
          (L10nKey.toastNodeDeleted, L10nKey.toastUndo),
        );
        final undo = _txt(s.t(L10nKey.toastUndo));
        expect(undo, findsOne);
        await _tap(t, undo);
        expect(gw.callsTo('deleteNode'), isEmpty);
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [
          u1.id,
          a1.id,
          u2.id,
        ]);
        expect(c.toast.value?.key, L10nKey.toastRestored);
        for (var i = 0; i < 8; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(gw.callsTo('deleteNode'), isEmpty);
      });
    },
  );

  testWidgets(
    'deleteMessageNode commits after 8s, tracks independent timers, and recovers on failure',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Timers');
      final u1 = gw.seedNode(threadId: th.id, role: 'user', content: 'Keep me');
      final a1 = gw.seedNode(
        threadId: th.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'Drop first',
      );
      final u2 = gw.seedNode(
        threadId: th.id,
        parentId: a1.id,
        role: 'user',
        content: 'Drop second',
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteMessageNode(a1.id), false);
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        await _do(t, () => c.deleteMessageNode(u2.id), false);
        expect(gw.callsTo('deleteNode'), isEmpty);
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [u1.id]);
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(
          gw.callsTo('deleteNode').map((x) => x.named['nodeId']).toList(),
          [a1.id],
        );
        for (var i = 0; i < 4; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(
          gw.callsTo('deleteNode').map((x) => x.named['nodeId']).toList(),
          [a1.id, u2.id],
        );
        expect(c.toast.value, isNull);

        gw.on<void>(
          'deleteNode',
          (_) => throw StateError('diag.storage.unavailable'),
        );
        await _do(t, () => c.deleteMessageNode(u1.id), false);
        expect(c.visibleBranchNodes, isEmpty);
        for (var i = 0; i < 8; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(c.lastDiagnosticKey, 'diag.storage.unavailable');
        expect(c.visibleBranchNodes.map((n) => n.id).toList(), [u1.id]);
      });
    },
  );

  testWidgets(
    'pending node deletes flush on pause and mutations, cancel on deleteThread and clearAllThreads',
    (t) async {
      final (gw, a, b) = seedThreadPair('Chat A', 'Chat B');
      final u1 = gw.seedNode(threadId: a.id, role: 'user', content: 'A1');
      final a1 = gw.seedNode(
        threadId: a.id,
        parentId: u1.id,
        role: 'assistant',
        content: 'A2',
      );
      final u2 = gw.seedNode(
        threadId: a.id,
        parentId: a1.id,
        role: 'user',
        content: 'A3',
      );
      final b1 = gw.seedNode(threadId: b.id, role: 'user', content: 'B1');
      List<Object?> deletedIds() =>
          gw.callsTo('deleteNode').map((x) => x.named['nodeId']).toList();
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteMessageNode(a1.id), false);
        expect(deletedIds(), isEmpty);
        await c.flushPendingDeletes();
        expect(deletedIds(), [a1.id]);

        await _do(t, () => c.deleteMessageNode(u2.id), false);
        expect(deletedIds(), [a1.id]);
        await _do(t, () => c.submitPassage('Next turn'));
        expect(deletedIds(), [a1.id, u2.id]);

        await _do(t, () => c.deleteMessageNode(u1.id), false);
        await _do(t, () => c.deleteThread(a.id), false);
        await _do(t, () => c.deleteMessageNode(b1.id), false);
        await _do(t, c.clearAllThreads, false);
        for (var i = 0; i < 8; i++) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(deletedIds(), [a1.id, u2.id]);
      });
    },
  );

  testWidgets(
    'Undo delete toast pauses on hover and focus, extends 10x, restores on Undo, and commits on dismiss',
    (t) async {
      final (gw, a, b) = seedThreadPair('First chat', 'Second chat');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteThread(a.id), false);
        expect((c.toast.value?.extendable, c.toast.isPaused), (true, false));

        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(t.getCenter(_txt(s.t(L10nKey.toastDeleted))));
        await t.pump();
        expect(c.toast.isPaused, isTrue);
        await mouse.moveTo(Offset.zero);
        await t.pump();
        expect(c.toast.isPaused, isFalse);

        final undoText = _txt(s.t(L10nKey.toastUndo));
        final undoFocus = Focus.of(t.element(undoText));
        undoFocus.requestFocus();
        await t.pump();
        expect(c.toast.isPaused, isTrue);
        undoFocus.unfocus();
        await t.pump();
        expect(c.toast.isPaused, isFalse);

        final extendBtn = _txt(s.t(L10nKey.toastExtendTime));
        expect(extendBtn, findsOneWidget);
        for (var i = 0; i < 10; i++) {
          await _tap(t, extendBtn);
        }
        expect((c.toast.value?.extensionsUsed, c.toast.canExtend), (10, false));
        expect(extendBtn, findsNothing);

        await _tap(t, undoText);
        expect(c.threads.any((x) => x.id == a.id), isTrue);
        expect(gw.callsTo('deleteThread'), isEmpty);

        await _do(t, () => c.deleteThread(b.id), false);
        final dismissBtn = find.descendant(
          of: find.byType(FolioToastBanner),
          matching: find.byType(BistreIconButton),
        );
        await _tap(t, dismissBtn);
        expect(
          gw.callsTo('deleteThread').map((call) => call.arg(0)),
          contains(b.id),
        );
      });
    },
  );

  testWidgets(
    'Undo delete toast commits superseded delete on replace, pauses for accessibleNavigation, and fits phone 200%',
    (t) async {
      final (gw, a, b) = seedThreadPair('Alpha', 'Beta');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await _do(t, () => c.deleteThread(a.id), false);
        c.showToast(L10nKey.toastCopied);
        await t.pump();
        expect(
          gw.callsTo('deleteThread').map((call) => call.arg(0)),
          contains(a.id),
        );

        t.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(accessibleNavigation: true);
        addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
        await t.pump();
        await _do(t, () => c.deleteThread(b.id), false);
        expect(c.toast.isPaused, isTrue);
      });
      expect(
        gw.callsTo('deleteThread').map((call) => call.arg(0)),
        contains(b.id),
      );

      final (phoneGw, p1, _) = seedThreadPair('Phone chat', 'Other');
      await withShell(t, layout: ShellLayout.phone, scale: 2.0, gw: phoneGw, (
        s,
      ) async {
        await _do(t, () => s.controller.deleteThread(p1.id), false);
        expect(_txt(s.t(L10nKey.toastUndo)), findsOneWidget);
        expect(_txt(s.t(L10nKey.toastExtendTime)), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );
}

class _SteppableStopwatch implements Stopwatch {
  Duration _elapsed = Duration.zero;
  bool _running = false;

  void advance(Duration d) {
    if (_running) _elapsed += d;
  }

  @override
  Duration get elapsed => _elapsed;
  @override
  int get elapsedMicroseconds => _elapsed.inMicroseconds;
  @override
  int get elapsedMilliseconds => _elapsed.inMilliseconds;
  @override
  int get elapsedTicks => _elapsed.inMicroseconds;
  @override
  int get frequency => 1000000;
  @override
  bool get isRunning => _running;
  @override
  void reset() => _elapsed = Duration.zero;
  @override
  void start() => _running = true;
  @override
  void stop() => _running = false;
}
