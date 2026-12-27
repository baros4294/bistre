import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'async_panel_cases.dart';
import 'streaming_panel_idle_cases.dart';
import 'thinking_frame_probe_cases.dart';

void main() {
  test('boot_snapshot collapses startup RPCs and EventsLagged reconciles full state', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    const thread = EngineThread(
      id: 't-snap',
      workspaceId: 'ws-default',
      title: 'Snapshot Thread',
      mode: 'act',
      createdAtMs: 1000,
      updatedAtMs: 2000,
    );
    const node = EngineNode(
      id: 'n-snap-1',
      threadId: 't-snap',
      role: 'assistant',
      content: 'Hydrated from single snapshot',
      createdAtMs: 1500,
    );
    const steering = EngineSteeringMessage(
      id: 'st-1',
      threadId: 't-snap',
      content: 'Follow up',
      status: 'queued',
      createdAtMs: 1600,
    );
    const checkpoint = EngineCheckpoint(
      id: 'cp-1',
      threadId: 't-snap',
      filePath: 'lib/main.dart',
      preHashBlake3: 'aaa',
      postHashBlake3: 'bbb',
      createdAtMs: 1700,
    );
    gw.on<EngineBootSnapshot>(
      'initAndLoadBootSnapshot',
      (_) => EngineBootSnapshot(
        health: const EngineHealth(
          coreVersion: kTestCoreVersion,
          schemaVersion: 15,
          walModeActive: true,
          threadCount: 1,
          nodeCount: 1,
          activeRuns: 0,
          statusKey: 'diag.ok',
        ),
        settings: gw.settings,
        providers: gw.providers,
        assistants: gw.assistants,
        threads: const <EngineThread>[thread],
        activeThreadId: thread.id,
        activeNodes: const <EngineNode>[node],
        activeHasEarlierNodes: true,
        activeThreadSpendMicros: 4200,
        activePendingSteering: const <EngineSteeringMessage>[steering],
        activeContextStartPin: node.id,
        activeCheckpoints: const <EngineCheckpoint>[checkpoint],
        activeDraft: 'Unsent draft text',
        eventCursor: 77,
      ),
    );
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('memory');

    expect(gw.callsTo('initAndLoadBootSnapshot').length, 1);
    expect(gw.callsTo('loadBootSnapshot'), isEmpty);
    expect(gw.callsTo('loadSettings'), isEmpty);
    expect(gw.callsTo('listProviders'), isEmpty);
    expect(gw.callsTo('listAssistants'), isEmpty);
    expect(gw.callsTo('listThreads'), isEmpty);
    expect(gw.callsTo('listNodesWindow'), isEmpty);
    expect(gw.callsTo('loadDraft'), isEmpty);
    expect(ctrl.activeThread?.id, 't-snap');
    expect(ctrl.visibleBranchNodes.single.content, node.content);
    expect(ctrl.restoredDraft, 'Unsent draft text');
    expect(ctrl.pinnedContextNodeId, node.id);
    expect(ctrl.checkpoints.single.id, 'cp-1');
    expect(ctrl.pendingSteering.single.id, 'st-1');
    expect(ctrl.session.bootEventCursor, 77);

    gw.calls.clear();
    ctrl.engineEventController.handleEngineEvent(const EventsLaggedEvent());
    await Future<void>.delayed(Duration.zero);
    expect(gw.callsTo('listThreads'), isNotEmpty);
    expect(gw.callsTo('listBackgroundTasks'), isNotEmpty);
    expect(gw.callsTo('listCheckpoints'), isNotEmpty);
    expect(gw.callsTo('listThreadGrounding'), isNotEmpty);
    expect(gw.callsTo('listChatFiles'), isNotEmpty);
  });

  testWidgets(
    'settled shell schedules zero idle frames across 10 s after cursor pause',
    (tester) async {
      await withShell(tester, (shell) async {
        final edFinder = find.descendant(
          of: find.byType(FolioComposer),
          matching: find.byType(EditableText),
        );
        await tester.tap(edFinder);
        await tester.pump();
        expect(
          tester.widget<EditableText>(edFinder).focusNode.hasFocus,
          isTrue,
        );
        expect(tester.widget<EditableText>(edFinder).showCursor, isTrue);

        // Advance past the 900 ms idle cursor pause window.
        for (var i = 0; i < 3; i++) {
          await tester.pump(const Duration(milliseconds: 500));
        }
        expect(tester.widget<EditableText>(edFinder).showCursor, isFalse);

        var scheduledDuringIdle = 0;
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 500));
          if (SchedulerBinding.instance.hasScheduledFrame) {
            scheduledDuringIdle++;
          }
        }
        expect(scheduledDuringIdle, 0);
        await tester.tap(edFinder);
        await tester.pump();
        expect(
          tester.widget<EditableText>(edFinder).focusNode.hasFocus,
          isTrue,
        );
        expect(tester.widget<EditableText>(edFinder).showCursor, isTrue);

        // Typing wakes the cursor immediately without losing focus.
        await tester.enterText(edFinder, 'Hello');
        await tester.pump();
        expect(tester.widget<EditableText>(edFinder).showCursor, isTrue);
        expect(tester.widget<EditableText>(edFinder).controller.text, 'Hello');
      });
    },
  );

  testWidgets(
    'MarkdownFolioView freezes prefix block builds across 100 streamed deltas',
    (tester) async {
      MarkdownFolioView.debugClearParseCache();
      final notifier = LiveTurnNotifier()..shouldPace = () => false;
      addTearDown(notifier.dispose);
      notifier.start('t1', 'n-stream');

      await pumpFresh(
        tester,
        ValueListenableBuilder<LiveTurn?>(
          valueListenable: notifier,
          builder: (_, turn, _) {
            if (turn == null || !turn.hasText) return const SizedBox.shrink();
            return SingleChildScrollView(
              child: MarkdownFolioView(
                markdown: '',
                streamRope: turn.textRope,
                streamId: turn.nodeId,
                streamVersion: turn.textVersion,
                onCopyCode: (_) {},
                isStreaming: true,
              ),
            );
          },
        ),
      );

      for (var i = 0; i < 40; i++) {
        final chunk = i % 8 == 7
            ? 'end of paragraph $i.\n\n'
            : 'word_$i token ';
        notifier.appendText('t1', chunk, nodeId: 'n-stream');
        await tester.pump();
      }
      final prefixCount = notifier.value!.textRope!.chunkCount;
      expect(prefixCount, greaterThanOrEqualTo(4));

      for (var i = 40; i < 100; i++) {
        notifier.appendText('t1', 'tail_$i ', nodeId: 'n-stream');
        await tester.pump();
      }
      expect(
        notifier.value!.textRope!.sliceFrom(
          notifier.value!.textRope!.length - 8,
        ),
        'tail_99 ',
      );
      expect(
        find.textContaining('tail_99', findRichText: true),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'ToolDiffViewer virtualizes 500-line diff without IntrinsicHeight and memoizes',
    (tester) async {
      clearTimelineMemoCaches();
      final diffBuf = StringBuffer('@@ -1,250 +1,250 @@\n');
      for (var i = 0; i < 250; i++) {
        diffBuf
          ..writeln('-old line $i')
          ..writeln('+new line $i');
      }
      final diffText = diffBuf.toString();

      await pumpFresh(
        tester,
        SizedBox(
          width: 780,
          child: ToolDiffViewer(
            callId: 'call-500',
            diffText: diffText,
            maxHeight: 220,
          ),
        ),
      );
      expect(find.byType(IntrinsicHeight), findsNothing);
      expect(find.byType(ListView), findsOneWidget);
      expect(find.textContaining('line ').evaluate().length, lessThan(40));
      final firstParseCount = debugDiffParseCount;
      expect(firstParseCount, 1);

      // Re-pumping the exact same diff must hit the LRU memo cache with zero re-parse.
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpFresh(
        tester,
        SizedBox(
          width: 780,
          child: ToolDiffViewer(
            callId: 'call-500',
            diffText: diffText,
            maxHeight: 220,
          ),
        ),
      );
      expect(debugDiffParseCount, firstParseCount);

      for (var i = 0; i < 80; i++) {
        final decoded = memoizedDecodeToolArgs('c-$i', '{"path":"file_$i.rs"}');
        expect(decoded['path'], 'file_$i.rs');
      }
      expect(debugTimelineMemoEntries, lessThanOrEqualTo(64 * 5));
    },
  );

  test(
    'DeltaBatchEvent decodes and dispatches every chunk without dropping 1..N',
    () async {
      final decoded = BistreEvent.fromJson(<String, Object?>{
        'kind': 'delta_batch',
        'thread_id': 't1',
        'chunks': <Map<String, Object?>>[
          <String, Object?>{'node_id': 'n1', 'text_delta': 'alpha '},
          <String, Object?>{'node_id': 'n1', 'text_delta': 'beta '},
          <String, Object?>{'node_id': 'n2', 'text_delta': 'side '},
          <String, Object?>{'node_id': 'n1', 'text_delta': 'gamma'},
        ],
      });
      expect(decoded, isA<DeltaBatchEvent>());
      final batch = decoded as DeltaBatchEvent;
      expect(batch.effectiveChunks.length, 3);
      expect(batch.effectiveChunks[0].textDelta, 'alpha beta ');
      expect(batch.effectiveChunks[1].nodeId, 'n2');
      expect(batch.effectiveChunks[2].textDelta, 'gamma');

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Batch');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.liveTurn.shouldPace = () => false;
      ctrl.engineEventController.handleEngineEvent(
        RunStartedEvent(threadId: thread.id, nodeId: 'n1'),
      );
      ctrl.engineEventController.handleEngineEvent(
        DeltaBatchEvent(
          threadId: thread.id,
          nodeId: 'n1',
          textDelta: 'one ',
          chunks: const <DeltaChunk>[
            DeltaChunk(nodeId: 'n1', textDelta: 'one '),
            DeltaChunk(nodeId: 'n1', textDelta: 'two '),
            DeltaChunk(nodeId: 'n1', textDelta: 'three'),
          ],
        ),
      );
      expect(ctrl.liveTurn.value?.text, 'one two three');
    },
  );

  test('CrashRecorder redacts extended PII and triggers/resets crash-loop safe mode', () async {
    const sample =
        'user=alice@example.org phone=+1 (555) 234-5678\n'
        'Set-Cookie: sid=supersecretcookie123; HttpOnly\n'
        r'path=D:\Users\alice\Docs\note.md /home/bob/key /root/.config'
        '\n{"prompt":"my secret prompt"}';
    final scrubbed = CrashRecorder.redactSecrets(sample);
    expect(scrubbed, isNot(contains('alice@example.org')));
    expect(scrubbed, isNot(contains('234-5678')));
    expect(scrubbed, isNot(contains('supersecretcookie123')));
    expect(scrubbed, isNot(contains('alice')));
    expect(scrubbed, isNot(contains('bob')));
    expect(scrubbed, isNot(contains('/root')));
    expect(scrubbed, isNot(contains('my secret prompt')));

    final dir = Directory.systemTemp.createTempSync('bistre_safemode_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final base = DateTime(2025, 1, 1, 12);
    CrashRecorder.recordStartupCrashSync(dir.path, now: base);
    CrashRecorder.recordStartupCrashSync(
      dir.path,
      now: base.add(const Duration(seconds: 10)),
    );
    expect(
      CrashRecorder.isSafeModeActive(
        dir.path,
        now: base.add(const Duration(seconds: 15)),
      ),
      isFalse,
    );
    CrashRecorder.recordStartupCrashSync(
      dir.path,
      now: base.add(const Duration(seconds: 20)),
    );
    expect(
      CrashRecorder.isSafeModeActive(
        dir.path,
        now: base.add(const Duration(seconds: 25)),
      ),
      isTrue,
    );

    // Verify controller enters and exits safe mode cleanly.
    CrashRecorder.recordStartupCrashSync(dir.path);
    CrashRecorder.recordStartupCrashSync(dir.path);
    CrashRecorder.recordStartupCrashSync(dir.path);
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap(dir.path);
    expect(ctrl.safeMode, isTrue);
    expect(ctrl.reduceMotionOverride, isTrue);
    ctrl.lifecycleController.exitSafeMode();
    expect(ctrl.safeMode, isFalse);
    expect(CrashRecorder.isSafeModeActive(dir.path), isFalse);
  });

  EngineThread mkThread(
    String id, {
    String ws = 'ws-default',
    String title = 'T',
    String topic = '',
    bool pinned = false,
    int updatedAtMs = 2000,
  }) => EngineThread(
    id: id,
    workspaceId: ws,
    title: title,
    topic: topic,
    mode: 'act',
    isPinned: pinned,
    createdAtMs: 1000,
    updatedAtMs: updatedAtMs,
  );

  test('filteredThreads and pinnedThreads memoize list identity and invalidate cleanly', () {
    final ctrl = FolioController(
      gateway: RecordingStubGateway(seedConnectedOpenAi: true),
      defaultThreadTitle: 'New chat',
    );
    addTearDown(ctrl.dispose);
    final t1 = mkThread('t1', title: 'Alpha', topic: 'design', pinned: true);
    final t2 = mkThread('t2', title: 'Beta', topic: 'alpha topic');
    final t3 = mkThread('t3', title: 'Gamma', pinned: true);
    ctrl.threadStore.threads = <EngineThread>[t1, t2, t3];

    expect(identical(ctrl.filteredThreads, ctrl.threads), isTrue);
    final pinned1 = ctrl.pinnedThreads;
    expect(identical(pinned1, ctrl.pinnedThreads), isTrue);
    expect(pinned1.map((t) => t.id).toList(), <String>['t1', 't3']);

    ctrl.setSidebarFilter('   ');
    expect(identical(ctrl.filteredThreads, ctrl.threads), isTrue);

    ctrl.setSidebarFilter('Alpha');
    final filtered1 = ctrl.filteredThreads;
    final pinnedFiltered1 = ctrl.pinnedThreads;
    expect(filtered1.map((t) => t.id).toList(), <String>['t1', 't2']);
    expect(pinnedFiltered1.map((t) => t.id).toList(), <String>['t1']);

    ctrl.setSidebarFilter('  alpha  ');
    expect(identical(ctrl.filteredThreads, filtered1), isTrue);
    expect(identical(ctrl.pinnedThreads, pinnedFiltered1), isTrue);

    ctrl.setSidebarFilter('gamma');
    expect(identical(ctrl.filteredThreads, filtered1), isFalse);
    expect(ctrl.filteredThreads.map((t) => t.id).toList(), <String>['t3']);

    ctrl.threadStore.threads = <EngineThread>[t1, t2];
    expect(ctrl.filteredThreads, isEmpty);
    expect(ctrl.pinnedThreads, isEmpty);
  });

  testWidgets(
    'SidebarDock(trailing: false) preserves child State across open, close, and overlay transitions',
    (tester) async {
      var initCount = 0;
      var disposeCount = 0;
      var open = false;
      var width = 1024.0;
      late StateSetter rebuild;

      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            rebuild = setState;
            return MediaQuery(
              data: MediaQueryData(size: Size(width, 768)),
              child: SidebarDock(
                open: open,
                minDockedContentWidth: 420,
                reduceMotionOverride: true,
                onDismissOverlay: () => setState(() => open = false),
                sidebar: const SizedBox(width: 240),
                child: _ChildIdentityProbe(
                  onInit: () => initCount++,
                  onDispose: () => disposeCount++,
                ),
              ),
            );
          },
        ),
        size: const Size(1024, 768),
        settle: true,
      );

      expect(
        tester.widget<SidebarDock>(find.byType(SidebarDock)).trailing,
        isFalse,
      );
      final initialState = tester.state<_ChildIdentityProbeState>(
        find.byType(_ChildIdentityProbe),
      );
      expect(initCount, 1);
      expect(disposeCount, 0);

      // Open docked-left: Expanded shifts from index 0 to index 1 without unmounting child.
      rebuild(() => open = true);
      await tester.pumpAndSettle();
      expect(
        identical(
          tester.state<_ChildIdentityProbeState>(
            find.byType(_ChildIdentityProbe),
          ),
          initialState,
        ),
        isTrue,
      );
      expect(initCount, 1);
      expect(disposeCount, 0);

      // Close docked-left.
      rebuild(() => open = false);
      await tester.pumpAndSettle();
      expect(
        identical(
          tester.state<_ChildIdentityProbeState>(
            find.byType(_ChildIdentityProbe),
          ),
          initialState,
        ),
        isTrue,
      );

      // Open narrow overlay (Row -> Stack reparenting via GlobalKey).
      rebuild(() {
        width = 500.0;
        open = true;
      });
      await tester.pumpAndSettle();
      expect(
        identical(
          tester.state<_ChildIdentityProbeState>(
            find.byType(_ChildIdentityProbe),
          ),
          initialState,
        ),
        isTrue,
      );
      expect(initCount, 1);
      expect(disposeCount, 0);

      // Return to wide docked-left (Stack -> Row reparenting).
      rebuild(() {
        width = 1024.0;
        open = true;
      });
      await tester.pumpAndSettle();
      expect(
        identical(
          tester.state<_ChildIdentityProbeState>(
            find.byType(_ChildIdentityProbe),
          ),
          initialState,
        ),
        isTrue,
      );
      expect(initCount, 1);
      expect(disposeCount, 0);
    },
  );

  testWidgets(
    'BistreThemeData emits single-pass shadows and FencedCodeCard emits zero box shadows',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        expect(theme.cardShadow.length, lessThanOrEqualTo(1));
        expect(theme.floatingShadow.length, lessThanOrEqualTo(1));
        final reduced = BistreThemeData.resolve(
          isDark: theme.isDark,
          themeId: preset.id,
          reducedEffects: true,
        );
        expect(reduced.cardShadow, isEmpty);
        expect(reduced.floatingShadow, isEmpty);
      }

      await pumpFresh(
        tester,
        FencedCodeCard(
          language: 'dart',
          code: 'void main() {}',
          onCopyCode: (_) {},
        ),
        settle: true,
      );
      final shadowed = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(FencedCodeCard),
              matching: find.byType(DecoratedBox),
            ),
          )
          .where((box) {
            final dec = box.decoration;
            return dec is BoxDecoration &&
                dec.boxShadow != null &&
                dec.boxShadow!.isNotEmpty;
          });
      expect(shadowed, isEmpty);
    },
  );

  registerAsyncPanelTests();
  registerThinkingToolFrameProbeTests();
  registerStreamingPanelIdlePerfTests();
}

class _ChildIdentityProbe extends StatefulWidget {
  const _ChildIdentityProbe({required this.onInit, required this.onDispose});

  final VoidCallback onInit;
  final VoidCallback onDispose;

  @override
  State<_ChildIdentityProbe> createState() => _ChildIdentityProbeState();
}

class _ChildIdentityProbeState extends State<_ChildIdentityProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
