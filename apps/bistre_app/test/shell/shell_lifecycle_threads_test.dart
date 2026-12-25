import 'dart:io';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/inline_editor_dialog.dart';
import 'package:bistre_app/features/shell/chrome/inline_title_editor.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show sendKeyChord;
import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';
import 'cold_start_handoffs_cases.dart';
import 'event_stream_reconnect_cases.dart';
import 'tray_quit_cases.dart';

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
          (c.threads.any((x) => x.id == chat.id), c.toast.value?.actionKey),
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

        c.openSettingsAt(
          SettingsTab.defaultModels,
          sectionKey: 'default_models',
        );
        expect(
          (c.settingsOpen, c.settingsTab, c.pendingSettingsSectionKey),
          (true, SettingsTab.defaultModels, 'default_models'),
        );
        c.clearPendingSettingsSectionKey();
        expect(c.pendingSettingsSectionKey, isNull);
        await t.pumpAndSettle();
      });
    },
  );

  registerEventStreamReconnectTests();
  registerColdStartHandoffsCases();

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
    'FolioShellScreen shows safe-mode banner after 3 startup crashes and Exit safe mode clears it',
    (t) async {
      final tempDir = Directory.systemTemp.createTempSync('bistre_safe_ui_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      for (var i = 0; i < CrashRecorder.safeModeCrashThreshold; i++) {
        CrashRecorder.recordStartupCrashSync(tempDir.path);
      }
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.bootstrap(tempDir.path);
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(ctrl.safeMode, isTrue);
        expect(CrashRecorder.isSafeModeActive(tempDir.path), isTrue);

        final banner = find.byKey(const Key('shell.safe_mode_banner'));
        expect(banner, findsOneWidget);
        final exitBtn = find.descendant(
          of: banner,
          matching: find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.shellSafeModeExit),
          ),
        );
        expect(exitBtn, findsOneWidget);
        await t.tap(exitBtn);
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(ctrl.safeMode, isFalse);
        expect(CrashRecorder.isSafeModeActive(tempDir.path), isFalse);
      });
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

  registerTrayQuitTests();

  testWidgets(
    'Settings keeps FolioMessageFeed, FencedCodeCard state, and scroll offset mounted offstage',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Code Thread', updatedAtMs: 5000);
      var parentId = '';
      for (var i = 0; i < 6; i++) {
        final u = gw.seedNode(
          threadId: thread.id,
          parentId: parentId.isEmpty ? null : parentId,
          role: 'user',
          content: 'Question $i\n${'detail line\n' * 8}',
        );
        final a = gw.seedNode(
          threadId: thread.id,
          parentId: u.id,
          role: 'assistant',
          content: i == 5
              ? '```dart\nvoid main() {\n  print("hello");\n}\n```'
              : 'Answer $i\n${'response line\n' * 8}',
        );
        parentId = a.id;
      }
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final feedFinder = find.byType(FolioMessageFeed);
        final codeFinder = find.byType(FencedCodeCard);
        final feedScroll = t.state<ScrollableState>(
          find
              .descendant(of: feedFinder, matching: find.byType(Scrollable))
              .first,
        );
        final targetOffset = (feedScroll.position.maxScrollExtent - 24.0).clamp(
          10.0,
          feedScroll.position.maxScrollExtent,
        );
        feedScroll.position.jumpTo(targetOffset);
        await t.pumpAndSettle();
        final feedStateBefore = t.state(feedFinder);
        final codeStateBefore = t.state(codeFinder);
        final offsetBefore = feedScroll.position.pixels;

        c.openSettings();
        await t.pumpAndSettle();
        expect(find.byType(SettingsWorkspace), findsOneWidget);
        expect(feedFinder, findsNothing);
        final offstageFeed = find.byType(FolioMessageFeed, skipOffstage: false);
        final offstageCode = find.byType(FencedCodeCard, skipOffstage: false);
        expect(offstageFeed, findsOneWidget);
        expect(identical(t.state(offstageFeed), feedStateBefore), isTrue);
        expect(identical(t.state(offstageCode), codeStateBefore), isTrue);
        expect(TickerMode.valuesOf(t.element(offstageFeed)).enabled, isFalse);

        c.closeSettings();
        await t.pumpAndSettle();
        expect(
          find.byType(SettingsWorkspace, skipOffstage: false),
          findsNothing,
        );
        expect(identical(t.state(feedFinder), feedStateBefore), isTrue);
        expect(identical(t.state(codeFinder), codeStateBefore), isTrue);
        expect(TickerMode.valuesOf(t.element(feedFinder)).enabled, isTrue);
        expect(feedScroll.position.pixels, offsetBefore);
      });
    },
  );

  testWidgets(
    'Settings excludes offstage chat from Tab focus and semantics, cancels title edit, and restores focus',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Original Title', updatedAtMs: 5000);
      gw.seedNode(threadId: thread.id, role: 'user', content: 'Hello chat');
      final semantics = t.ensureSemantics();
      try {
        await withShell(t, gw: gw, (s) async {
          final c = s.controller;
          final titleTrigger = find.descendant(
            of: find.byType(InlineTitleEditor),
            matching: find.text('Original Title'),
          );
          await t.tap(titleTrigger);
          await t.pumpAndSettle();
          final titleInput = find.descendant(
            of: find.byType(InlineTitleEditor),
            matching: find.byType(EditableText),
          );
          expect(titleInput, findsOneWidget);
          await t.enterText(titleInput, 'Unsaved Draft');
          await t.pump();

          c.openSettings();
          await t.pumpAndSettle();
          expect(c.activeThread?.title, 'Original Title');
          expect(find.bySemanticsLabel('Send'), findsNothing);
          expect(
            find.bySemanticsLabel(s.t(L10nKey.sidebarToggle)),
            findsNothing,
          );

          final composerFocus = t
              .widget<EditableText>(
                find.descendant(
                  of: find.byKey(
                    const Key('composer_input'),
                    skipOffstage: false,
                  ),
                  matching: find.byType(EditableText, skipOffstage: false),
                ),
              )
              .focusNode;
          for (var i = 0; i < 10; i++) {
            await t.sendKeyEvent(LogicalKeyboardKey.tab);
            await t.pump();
            expect(composerFocus.hasFocus, isFalse);
            final primary = FocusManager.instance.primaryFocus;
            if (primary?.context case final ctx?) {
              final inSettings =
                  ctx.findAncestorWidgetOfExactType<SettingsWorkspace>() !=
                  null;
              final isRootScope =
                  ctx.findAncestorWidgetOfExactType<SettingsWorkspace>() ==
                      null &&
                  primary is FocusScopeNode;
              expect(inSettings || isRootScope, isTrue);
            }
          }

          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await t.pumpAndSettle();
          expect(c.settingsOpen, isFalse);
          expect(
            find.descendant(
              of: find.byType(InlineTitleEditor),
              matching: find.byType(EditableText),
            ),
            findsNothing,
          );
          await sendKeyChord(t, const [
            LogicalKeyboardKey.controlLeft,
          ], LogicalKeyboardKey.keyK);
          expect(find.byType(CommandPalette), findsOneWidget);
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await t.pumpAndSettle();
          expect(find.byType(CommandPalette), findsNothing);
        });
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'InlineProjectEditorModal, InlineAssistantEditorModal, and FolioToastBanner render above SettingsWorkspace',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.openSettings();
        await t.pumpAndSettle();
        expect(find.byType(SettingsWorkspace), findsOneWidget);

        c.openProjectEditor('');
        await t.pumpAndSettle();
        expect(find.byType(InlineProjectEditorModal), findsOneWidget);
        c.dismissProjectEditor();
        await t.pumpAndSettle();
        expect(find.byType(InlineProjectEditorModal), findsNothing);

        c.openAssistantEditor();
        await t.pumpAndSettle();
        expect(find.byType(InlineAssistantEditorModal), findsOneWidget);
        c.dismissAssistantEditor();
        await t.pumpAndSettle();
        expect(find.byType(InlineAssistantEditorModal), findsNothing);

        c.showToast(L10nKey.toastCopied);
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(find.byType(FolioToastBanner), findsOneWidget);
        expect(find.byType(SettingsWorkspace), findsOneWidget);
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
