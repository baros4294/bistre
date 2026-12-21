import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/kv_persistence_helper.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/sidebar_batch_actions.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapVisible;
import '../support/test_helpers.dart';

Future<void> _ensureMathFont(WidgetTester tester) async {
  await tester.runAsync(() async {
    final file = File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
        ? File('assets/fonts/noto-sans-math-regular.ttf')
        : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
    await MathFontGate.ensureLoaded(
      source: Future<ByteData>.value(
        ByteData.sublistView(file.readAsBytesSync()),
      ),
    );
    await Future<void>.delayed(Duration.zero);
  });
  await tester.pump();
}

void main() {
  testWidgets(
    'sidebar context menu opens exact thread in split view on wide desktop and hides on narrow viewport',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(
        title: 'API migration plan',
        updatedAtMs: 3000,
      );
      final target = gw.seedThread(
        title: 'SQLite WAL locking',
        updatedAtMs: 2000,
      );
      gw.seedNode(
        threadId: target.id,
        role: 'assistant',
        content: 'WAL allows concurrent readers.',
      );

      await withShell(t, gw: gw, (s) async {
        final side = find.byType(FolioSidebar);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        await t.tap(targetRow, buttons: kSecondaryButton);
        await pumpFrames(t);

        final openInSplit = find.text(s.t(L10nKey.threadOpenInSplitView));
        expect(openInSplit, findsOneWidget);
        await tapVisible(t, openInSplit);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, target.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.textContaining('WAL allows concurrent readers.'),
          ),
          findsOneWidget,
        );
      });

      final narrowGw = RecordingStubGateway(seedConnectedOpenAi: true);
      narrowGw.seedThread(title: 'API migration plan', updatedAtMs: 3000);
      narrowGw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 2000);
      await withShell(t, gw: narrowGw, (s) async {
        t.view.physicalSize = const Size(820, 800);
        await t.pumpAndSettle();
        final side = find.byType(FolioSidebar);
        expect(t.widget<FolioSidebar>(side).canSplitView, isFalse);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        final menu = t.widget<ContextMenuRegion>(
          find.ancestor(
            of: targetRow,
            matching: find.byType(ContextMenuRegion),
          ),
        );
        final labels = menu.entries.map((e) => e.label).toList();
        expect(labels, contains(s.t(L10nKey.threadRename)));
        expect(labels, isNot(contains(s.t(L10nKey.threadOpenInSplitView))));
      });
    },
  );

  testWidgets(
    'CommandPalette opens split view, header BistreDropdown switches thread, and close button uses shellClose',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(title: 'Primary thread', updatedAtMs: 3000);
      final second = gw.seedThread(title: 'Second thread', updatedAtMs: 2000);
      final third = gw.seedThread(title: 'Third thread', updatedAtMs: 1000);
      gw.seedNode(
        threadId: second.id,
        role: 'assistant',
        content: 'Second body text',
      );
      gw.seedNode(
        threadId: third.id,
        role: 'assistant',
        content: 'Third body text',
      );

      await withShell(t, gw: gw, (s) async {
        // Open Split View via CommandPalette (Ctrl+K).
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.keyK);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpFrames(t);
        await tapVisible(t, find.text(s.t(L10nKey.paletteSplitView)));
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        expect(pane, findsOneWidget);
        expect(s.controller.splitSecondaryThreadId, second.id);

        // Switch secondary thread via header BistreDropdown without changing primary thread.
        final dropdown = find.descendant(
          of: pane,
          matching: find.byType(BistreDropdown<String>),
        );
        expect(dropdown, findsOneWidget);
        await tapVisible(t, dropdown);
        await pumpFrames(t);
        await tapVisible(
          t,
          find.descendant(
            of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
            matching: find.text('Third thread'),
          ),
        );
        await pumpFrames(t);

        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, third.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: pane,
            matching: find.textContaining('Third body text'),
          ),
          findsOneWidget,
        );

        // Unknown thread ID fails closed without changing state.
        s.controller.setSplitSecondaryThread('non-existent-thread');
        expect(s.controller.splitSecondaryThreadId, third.id);

        // Close button exposes shellClose semantics label and closes split view.
        final closeBtn = find.descendant(
          of: pane,
          matching: find.byWidgetPredicate(
            (w) =>
                w is BistreIconButton &&
                w.icon == BistreUiIcon.close &&
                w.semanticsLabel == s.t(L10nKey.shellClose),
          ),
        );
        expect(closeBtn, findsOneWidget);
        await tapVisible(t, closeBtn);
        await pumpFrames(t);
        expect(s.controller.splitViewOpen, isFalse);
        expect(find.byType(SplitSecondaryPane), findsNothing);
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane renders Markdown with copy/save wiring, respects UiDisplayPrefs, and enables SelectableRegion',
    (t) async {
      await _ensureMathFont(t);
      final copied = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>?;
              copied.add(args?['text'] as String? ?? '');
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final ref = gw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 1000);
      final userNode = gw.seedNode(
        threadId: ref.id,
        role: 'user',
        content: '**SQLITE_BUSY** question',
      );
      gw.seedNode(
        threadId: ref.id,
        parentId: userNode.id,
        role: 'assistant',
        content:
            '## Recommended WAL Configuration\n\n'
            '- Journal mode: WAL\n\n'
            'See [SQLite docs](https://sqlite.org/wal.html) and \$x^2\$.\n\n'
            '| Pragma | Value |\n|---|---|\n| mode | WAL |\n\n'
            '```sql\nPRAGMA journal_mode=WAL;\n```',
      );

      await withShell(t, gw: gw, (s) async {
        s.controller.setSplitSecondaryThread(ref.id);
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        final selectable = find.descendant(
          of: pane,
          matching: find.byType(SelectableRegion),
        );
        expect(selectable, findsOneWidget);
        expect(
          t.widget<SelectableRegion>(selectable).selectionControls,
          isA<BistreSelectionControls>(),
        );

        final mdFinder = find.descendant(
          of: pane,
          matching: find.byType(MarkdownFolioView),
        );
        expect(mdFinder, findsNWidgets(2));
        final firstMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(firstMd.renderMath, isTrue);
        expect(firstMd.foldCodeBlocks, isFalse);
        expect(firstMd.onSaveCode, isNotNull);
        expect(firstMd.onOpenLink, isNotNull);

        // Copy code button inside secondary pane copies the fenced SQL block.
        final copyCodeBtn = find.descendant(
          of: pane,
          matching: find.bySemanticsLabel(s.t(L10nKey.chatCodeCopy)),
        );
        expect(copyCodeBtn, findsOneWidget);
        await tapVisible(t, copyCodeBtn);
        await pumpFrames(t);
        expect(copied.last, contains('PRAGMA journal_mode=WAL;'));

        // Respect UiDisplayPrefs: renderUserMarkdown, renderMathFormulas, autoCollapseCodeBlocks.
        await s.controller.saveUiPrefs(
          s.controller.uiPrefs.copyWith(
            renderUserMarkdown: false,
            renderMathFormulas: false,
            autoCollapseCodeBlocks: true,
          ),
        );
        await pumpFrames(t);

        expect(mdFinder, findsOneWidget);
        final assistantMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(assistantMd.renderMath, isFalse);
        expect(assistantMd.foldCodeBlocks, isTrue);
        expect(
          find.descendant(
            of: pane,
            matching: find.text('**SQLITE_BUSY** question'),
          ),
          findsOneWidget,
        );
        // Drain lazy NotoSansMath registration frame before unmounting.
        await t.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane stays overflow-free at 200% text scale, narrow split width, and RTL locale',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final rtlThread = gw.seedThread(
        title: 'A very long reference conversation title that must ellipsize cleanly without overflowing',
        updatedAtMs: 1000,
      );
      gw.seedNode(
        threadId: rtlThread.id,
        role: 'assistant',
        content: 'مرحبا بالعالم\n\n```sql\nSELECT 1;\n```',
      );

      await withShell(t, gw: gw, scale: 2.0, locale: 'ar', (s) async {
        t.view.physicalSize = const Size(980, 700);
        await pumpFrames(t);
        s.controller.setSplitSecondaryThread(rtlThread.id);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.byType(BistreDropdown<String>),
          ),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ModelPickerPopover loads 10 uncached providers with cap 6 and 1 catalog notify',
    (t) async {
      final gw = RecordingStubGateway();
      gw.providers
        ..clear()
        ..addAll(List<EngineProvider>.generate(10, _stubProvider));
      for (var i = 0; i < 10; i++) {
        gw.kvMeta['provider.cached_models:prov-$i'] = jsonEncode(
          <String, Object?>{
            'v': 1,
            'models': <Map<String, String>>[
              <String, String>{
                'id': 'test-chat-model-$i',
                'displayName': 'm-$i',
              },
            ],
          },
        );
      }
      final tracker = _DelayedRpcTracker();
      gw.on<String?>('getKvMeta', (call) {
        final key = call.arg(0) as String;
        return key.startsWith('provider.cached_models:')
            ? tracker.run(() => gw.kvMeta[key])
            : gw.kvMeta[key];
      });
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await c.bootstrap('/tmp/test');
      await t.pumpAndSettle();
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      var catalogNotifies = 0;
      void onCatalog() => catalogNotifies++;
      c.catalog.addListener(onCatalog);
      addTearDown(() => c.catalog.removeListener(onCatalog));

      await pumpThemed(
        t,
        ModelPickerPopover(controller: c, link: LayerLink(), onDismiss: () {}),
      );
      expect(tracker.inFlight, kMaxClientIpcConcurrency);
      expect(catalogNotifies, 0);
      await t.pump(const Duration(milliseconds: 25));
      expect(tracker.peakInFlight, kMaxClientIpcConcurrency);
      expect(catalogNotifies, 0);
      await t.pump(const Duration(milliseconds: 25));
      await t.pump();
      expect(tracker.totalCalls, 10);
      expect(catalogNotifies, 1);
      expect(c.modelsForProvider('prov-9').single.id, 'test-chat-model-9');

      await c.loadCachedModelsForProviders();
      expect(tracker.totalCalls, 10);
      c.catalog.modelsByProvider.remove('prov-0');
      final single = c.ensureCachedModelsLoaded('prov-0');
      await t.pump(const Duration(milliseconds: 25));
      await single;
      expect(catalogNotifies, 2);
    },
  );

  testWidgets(
    'loadAllAssistantTools runs 12 getKvMeta calls with cap 6 and isolates failures',
    (t) async {
      final gw = RecordingStubGateway();
      gw.assistants
        ..clear()
        ..addAll(List<EngineAssistant>.generate(12, _stubAssistant));
      for (var i = 0; i < 12; i++) {
        gw.kvMeta['${AssistantToolConfig.kvPrefix}asst-$i'] =
            const AssistantToolConfig(trustPreset: 'strict').toJsonString();
      }
      final tracker = _DelayedRpcTracker();
      var trackActive = false;
      gw.on<String?>('getKvMeta', (call) {
        final key = call.arg(0) as String;
        if (!trackActive || !key.startsWith(AssistantToolConfig.kvPrefix)) {
          return gw.kvMeta[key];
        }
        return tracker.run(() {
          if (key == '${AssistantToolConfig.kvPrefix}asst-3') {
            throw StateError('diag.storage.unavailable');
          }
          return gw.kvMeta[key];
        });
      });
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.catalog.assistantTools.clear();
        trackActive = true;
        final loadFuture = c.loadAllAssistantTools();
        await t.pump(const Duration(milliseconds: 25));
        expect(tracker.peakInFlight, kMaxClientIpcConcurrency);
        await t.pump(const Duration(milliseconds: 25));
        await loadFuture;
        expect(tracker.totalCalls, 12);
        expect(c.catalog.assistantTools.length, 11);
        expect(c.catalog.assistantTools.containsKey('asst-3'), isFalse);
        expect(c.assistantToolsFor('asst-11').trustPreset, 'strict');
      });
    },
  );

  testWidgets(
    'refreshMemorySkillsAndCron starts all 3 RPCs concurrently and finishes in 1 roundtrip',
    (t) async {
      final gw = RecordingStubGateway();
      final tracker = _DelayedRpcTracker();
      gw.on<List<EngineMemoryEntry>>(
        'listMemoryEntries',
        (_) => tracker.run(
          () => const <EngineMemoryEntry>[
            EngineMemoryEntry(
              id: 'm1',
              scope: 'global',
              scopeId: 'default',
              key: 'k1',
              content: 'Remember tests',
              updatedAtMs: 100,
            ),
          ],
        ),
      );
      gw.on<List<EngineCronJob>>(
        'listCronJobs',
        (_) => tracker.run(
          () => const <EngineCronJob>[
            EngineCronJob(
              id: 'c1',
              name: 'Daily',
              scheduleExpr: '0 9 * * *',
              prompt: 'Check status',
            ),
          ],
        ),
      );
      gw.on<List<EngineSkillIndex>>(
        'discoverWorkspaceSkills',
        (_) => tracker.run(
          () => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'lint',
              description: 'Run linter',
              path: 'skills/lint.md',
            ),
          ],
        ),
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        c.threadStore.workspaceRootPath = '/tmp/workspace';
        var catalogNotifies = 0;
        void onCatalog() => catalogNotifies++;
        c.catalog.addListener(onCatalog);
        addTearDown(() => c.catalog.removeListener(onCatalog));

        final refreshFuture = c.refreshMemorySkillsAndCron();
        await t.pump();
        expect(tracker.inFlight, 3);
        await t.pump(const Duration(milliseconds: 25));
        await refreshFuture;
        expect(catalogNotifies, 1);
        expect(c.memoryEntries.single.id, 'm1');
        expect(c.cronJobs.single.id, 'c1');
        expect(c.discoveredSkills.single.name, 'lint');

        c.threadStore.workspaceRootPath = '';
        final emptyFuture = c.refreshMemorySkillsAndCron();
        await t.pump(const Duration(milliseconds: 25));
        await emptyFuture;
        expect(gw.callsTo('discoverWorkspaceSkills'), hasLength(1));
        expect(c.discoveredSkills, isEmpty);
      });
    },
  );

  test('clearAllThreads sends 0 cancels for 100 idle threads, filters active runs, and parallelizes stats', () async {
    final gw = RecordingStubGateway();
    for (var i = 0; i < 100; i++) {
      gw.seedThread(title: 'Idle $i');
    }
    var statsHookActive = false;
    var statsInFlight = 0;
    final bothStarted = Completer<void>();
    final healthGate = Completer<EngineHealth>();
    final storageGate = Completer<EngineStorageStats>();
    const health = EngineHealth(
      coreVersion: '0.1.0',
      schemaVersion: 1,
      walModeActive: true,
      threadCount: 1,
      nodeCount: 0,
      activeRuns: 0,
      statusKey: 'ok',
    );
    const stats = EngineStorageStats(
      dataDir: '/tmp/test',
      dbSizeBytes: 1024,
      coreVersion: '0.1.0',
      schemaVersion: 1,
      walModeActive: true,
      threadCount: 1,
      nodeCount: 0,
      activeRuns: 0,
    );
    gw.on<EngineHealth>('getHealth', (_) {
      if (!statsHookActive) return health;
      if (++statsInFlight == 2 && !bothStarted.isCompleted) {
        bothStarted.complete();
      }
      return healthGate.future;
    });
    gw.on<EngineStorageStats>('getStorageStats', (_) {
      if (!statsHookActive) return stats;
      if (++statsInFlight == 2 && !bothStarted.isCompleted) {
        bothStarted.complete();
      }
      return storageGate.future;
    });
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    await c.bootstrap('/tmp/test');
    addTearDown(() async {
      c.dispose();
      await gw.shutdown();
    });

    statsHookActive = true;
    final clearFuture = c.clearAllThreads();
    await bothStarted.future.timeout(const Duration(seconds: 2));
    healthGate.complete(health);
    storageGate.complete(stats);
    await clearFuture;
    statsHookActive = false;
    expect(gw.callsTo('cancelActiveRun'), isEmpty);
    expect(
      (gw.callsTo('deleteThreadsBatch').single.arg(0) as List).length,
      100,
    );

    final seeded = List<EngineThread>.generate(
      5,
      (i) => gw.seedThread(title: 'Run $i'),
    );
    c.threadStore.threads = seeded;
    c.session.liveRuns[seeded[0].id] = 'n-live';
    c.session.startingRuns.add(seeded[1].id);
    c.session.agentRuns = <EngineAgentRun>[
      _stubAgentRun('r-done', seeded[2].id, 'completed'),
      _stubAgentRun('r-act', seeded[3].id, 'waiting_approval'),
    ];
    c.session.chatState.backgroundTasks = <EngineBackgroundTask>[
      _stubBgTask('bg-run', seeded[4].id, 'running'),
    ];
    await c.clearAllThreads();
    expect(
      gw.callsTo('cancelActiveRun').map((call) => call.arg(0)).toSet(),
      <String>{seeded[0].id, seeded[1].id, seeded[3].id, seeded[4].id},
    );
  });

  testWidgets(
    'deleteThreadsBatch skips cancels for 50 idle threads and cancels only 3 active with Undo',
    (t) async {
      final gw = RecordingStubGateway();
      final threads = List<EngineThread>.generate(
        50,
        (i) => gw.seedThread(title: 'Bulk $i'),
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final allIds = threads.map((th) => th.id).toList();
        await c.deleteThreadsBatch(allIds);
        await t.pump();
        expect(gw.callsTo('cancelActiveRun'), isEmpty);
        await c.undoDeleteThreadsBatch(allIds);
        await t.pump();
        expect(c.threads.map((th) => th.id), containsAll(allIds));

        c.session.liveRuns[threads[0].id] = 'n0';
        c.session.startingRuns.add(threads[1].id);
        c.session.chatState.backgroundTasks = <EngineBackgroundTask>[
          _stubBgTask('bg-active', threads[2].id, 'running'),
        ];
        final batch = threads.take(10).map((th) => th.id).toList();
        await c.deleteThreadsBatch(batch);
        await t.pump();
        expect(
          gw.callsTo('cancelActiveRun').map((call) => call.arg(0)).toSet(),
          <String>{threads[0].id, threads[1].id, threads[2].id},
        );
        await c.undoDeleteThreadsBatch(batch);
        await t.pump();
        expect(c.threads.map((th) => th.id), containsAll(batch));
        expect(gw.callsTo('deleteThreadsBatch'), isEmpty);
      });
    },
  );
}

class _DelayedRpcTracker {
  static const Duration _kLatency = Duration(milliseconds: 25);
  int inFlight = 0, peakInFlight = 0, totalCalls = 0;

  Future<T> run<T>(T Function() compute) {
    totalCalls++;
    if (++inFlight > peakInFlight) peakInFlight = inFlight;
    final completer = Completer<T>();
    Timer(_kLatency, () {
      inFlight--;
      try {
        completer.complete(compute());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

EngineProvider _stubProvider(int i) => EngineProvider(
  id: 'prov-$i',
  name: 'Provider $i',
  dialect: 'openai',
  baseUrl: 'https://example.invalid/v1',
  defaultModel: 'test-chat-model',
  keyHint: 'sk-***',
  hasApiKey: true,
  isEnabled: true,
  isBuiltin: false,
  useServerStateCache: false,
  createdAtMs: 1000,
  updatedAtMs: 1000,
);

EngineAssistant _stubAssistant(int i) => EngineAssistant(
  id: 'asst-$i',
  name: 'Assistant $i',
  roleSubtitle: 'Helper',
  systemPrompt: 'Helpful assistant $i',
  defaultMode: 'chat',
  badgeCode: 'A$i',
  isBuiltin: false,
  createdAtMs: 1000,
);

EngineAgentRun _stubAgentRun(String id, String threadId, String status) =>
    EngineAgentRun(
      id: id,
      threadId: threadId,
      mode: 'act',
      status: status,
      stepIndex: 0,
      maxSteps: 10,
      unattendedPolicy: 'pause_and_notify',
      lastHeartbeatMs: 1000,
      costMicros: 0,
      createdAtMs: 1000,
      updatedAtMs: 1000,
    );

EngineBackgroundTask _stubBgTask(String id, String threadId, String status) =>
    EngineBackgroundTask(
      id: id,
      threadId: threadId,
      label: 'task-$id',
      command: 'echo ok',
      status: status,
      startedAtMs: 1000,
    );
