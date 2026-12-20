import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/markdown_block_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming_fast_paths.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/platform/crash_recorder.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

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
    gw.on<EngineBootSnapshot?>(
      'loadBootSnapshot',
      (_) => EngineBootSnapshot(
        health: const EngineHealth(
          coreVersion: '2.5.0',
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
    await ctrl.bootstrap('memory');

    expect(gw.callsTo('loadBootSnapshot').length, 1);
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
    ctrl.handleEngineEvent(const EventsLaggedEvent());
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

      MarkdownFolioView.debugStreamBlockBuildCount = 0;
      for (var i = 40; i < 100; i++) {
        notifier.appendText('t1', 'tail_$i ', nodeId: 'n-stream');
        await tester.pump();
      }
      // 60 tail deltas must rebuild only the trailing block (~60), never the 5 frozen prefix blocks (~360+).
      expect(
        MarkdownFolioView.debugStreamBlockBuildCount,
        lessThanOrEqualTo(66),
      );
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

  test('double-dollar delimiters inside open or closed code fences never parse as math', () {
    MarkdownFolioView.debugClearParseCache();
    final parser = IncrementalMarkdownParser();
    const openFencePart1 = 'Intro text.\n\n```bash\necho ';
    const openFencePart2 =
        r'$$'
        '\n'
        r'x = $$a+b$$'
        '\n';
    final s1 = parser.appendDelta(
      streamId: 'fence-math',
      version: 1,
      delta: openFencePart1,
    );
    final s2 = parser.appendDelta(
      streamId: 'fence-math',
      version: 2,
      delta: openFencePart2,
    );
    expect(spansContainMath(s1), isFalse);
    expect(spansContainMath(s2), isFalse);

    final doc1 = MarkdownFolioView.debugParse(openFencePart1);
    final doc2 = MarkdownFolioView.debugParse(openFencePart1 + openFencePart2);
    expect(doc1.hasMath, isFalse);
    expect(doc2.hasMath, isFalse);
    expect(doc2.blocks.whereType<MdMathBlock>(), isEmpty);
    expect(doc2.blocks.last, isA<MdCodeBlock>());

    const withRealMath =
        '$openFencePart1$openFencePart2```\n\n'
        r'$$a^2+b^2=c^2$$'
        '\n';
    final doc3 = MarkdownFolioView.debugParse(withRealMath);
    expect(doc3.hasMath, isTrue);
    expect(doc3.blocks.whereType<MdMathBlock>().length, 1);
  });

  test(
    'IncrementalMarkdownParser 64 KB stream stays linear with bounded caches',
    () {
      MarkdownFolioView.debugClearParseCache();
      clearSyntaxHighlightCaches();
      final parser = IncrementalMarkdownParser();
      const chunkCount = 266;
      const payloadPerChunk = 256;
      final lineBody = 'a' * (payloadPerChunk - 14);
      var totalChars = 0;
      for (var i = 0; i < chunkCount; i++) {
        final delta = 'P$i $lineBody.\n\n';
        totalChars += delta.length;
        parser.appendDelta(
          streamId: 'linear-64k',
          version: i + 1,
          delta: delta,
        );
      }
      expect(totalChars, greaterThanOrEqualTo(64 * 1024));
      expect(parser.debugTotalWorkSteps, lessThan(totalChars * 8));
      expect(parser.caches.totalEntries, lessThanOrEqualTo(1024));
      expect(
        MarkdownFolioView.debugParseCacheChars,
        lessThanOrEqualTo(MarkdownFolioView.parseCacheMaxChars),
      );
      expect(
        debugCodeSpanCacheBytes,
        lessThanOrEqualTo(kMaxCodeSpanCacheBytes),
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

  testWidgets(
    'ChatInspectorDrawer debounces prompt typing and commits slider on drag end',
    (tester) async {
      await withShell(tester, (shell) async {
        shell.controller.toggleInspector();
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        shell.gateway.calls.clear();

        final promptField = find
            .descendant(
              of: find.byType(ChatInspectorDrawer),
              matching: find.byType(EditableText),
            )
            .at(1);
        for (final text in const ['H', 'He', 'Hel', 'Hell', 'Hello prompt']) {
          await tester.enterText(promptField, text);
          await tester.pump(const Duration(milliseconds: 40));
        }
        // Debounce has not elapsed yet: zero per-keystroke RPC floods.
        expect(shell.gateway.callsTo('updateThread'), isEmpty);

        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        expect(shell.gateway.callsTo('updateThread').length, 1);
        expect(
          shell.controller.activeThread?.systemPromptOverride,
          'Hello prompt',
        );

        shell.gateway.calls.clear();
        final tempSlider = find
            .descendant(
              of: find.byType(ChatInspectorDrawer),
              matching: find.byType(BistreSlider),
            )
            .first;
        await tester.ensureVisible(tempSlider);
        await tester.pump();
        final rect = tester.getRect(tempSlider);
        final gesture = await tester.startGesture(rect.center);
        for (var step = 0; step < 5; step++) {
          await gesture.moveBy(const Offset(12, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(shell.gateway.callsTo('updateThread'), isEmpty);
        await gesture.up();
        await tester.pumpAndSettle(const Duration(milliseconds: 250));
        expect(shell.gateway.callsTo('updateThread').length, 1);
      });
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
      await ctrl.bootstrap('memory');
      ctrl.liveTurn.shouldPace = () => false;
      ctrl.handleEngineEvent(
        RunStartedEvent(threadId: thread.id, nodeId: 'n1'),
      );
      ctrl.handleEngineEvent(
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
    await ctrl.bootstrap(dir.path);
    expect(ctrl.safeMode, isTrue);
    expect(ctrl.reduceMotionOverride, isTrue);
    ctrl.exitSafeMode();
    expect(ctrl.safeMode, isFalse);
    expect(CrashRecorder.isSafeModeActive(dir.path), isFalse);
  });
}
