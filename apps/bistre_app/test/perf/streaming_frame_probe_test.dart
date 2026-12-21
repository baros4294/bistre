import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/feed_search_results.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import '../support/recording_stub_gateway.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

/// `just perf` streaming probe (Spec 11 §5): streams an ~87 KB code fence into a seeded chat in
/// 16 ms delta batches and reports build + layout + paint time per frame (p50/p95).
/// Widget-test frames exclude GPU rasterization, so this tracks UI-thread regressions; it is
/// not a device frame-time measurement. It runs twice: with semantics off (the default on a
/// device without assistive technology) and with semantics on (a screen reader is active).
void main() {
  for (final screenReader in <bool>[false, true]) {
    testWidgets(
      'streaming 87 KB code fence frame probe (screen reader: $screenReader)',
      (WidgetTester tester) async {
        final result = await _probe(tester, screenReader: screenReader);
        expect(result.frames, greaterThan(0));
        expect(result.streamedLen, result.expectedLen);
      },
      semanticsEnabled: screenReader,
    );
  }
  testWidgets('streaming 48 KB thinking + 40 tools + answer frame probe', (
    WidgetTester tester,
  ) async {
    final result = await _thinkingToolProbe(tester);
    expect(result.frames, greaterThan(0));
    expect(result.thinkingLen, result.expectedThinkingLen);
    expect(result.answerLen, result.expectedAnswerLen);
  }, semanticsEnabled: false);

  _registerAsyncPanelTests();
}

Future<({int frames, int streamedLen, int expectedLen})> _probe(
  WidgetTester tester, {
  required bool screenReader,
}) async {
  tester.view.physicalSize = const Size(1320, 820);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final l10n = loadDiskCatalogs();
  final gw = GalleryGateway(connected: true);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    isDevEnvironment: true,
  );
  await ctrl.bootstrap('memory');
  await tester.pumpWidget(
    BistreApp(l10nController: l10n, folioController: ctrl),
  );
  await tester.pumpAndSettle();

  final threadId = ctrl.activeThread!.id;
  gw.emit(RunStartedEvent(threadId: threadId, nodeId: 'probe'));
  await tester.pump();

  final line =
      '    let value_${'x' * 24} = compute_checkpoint(frames, budget);\n';
  final fence = StringBuffer('```rust\nfn probe() {\n');
  while (fence.length < 87 * 1024) {
    fence.write(line);
  }
  fence.write('}\n```\n');
  final text = fence.toString();

  const chunk = 480; // ~120 tok/s at 16 ms batches with ~4 chars per token
  final frameMicros = <int>[];
  final watch = Stopwatch();
  for (var i = 0; i < text.length; i += chunk) {
    final end = i + chunk > text.length ? text.length : i + chunk;
    gw.emit(
      DeltaBatchEvent(
        threadId: threadId,
        nodeId: 'probe',
        textDelta: text.substring(i, end),
      ),
    );
    watch
      ..reset()
      ..start();
    await tester.pump(const Duration(milliseconds: 16));
    watch.stop();
    frameMicros.add(watch.elapsedMicroseconds);
  }
  frameMicros.sort();
  double pct(double p) =>
      frameMicros[((frameMicros.length - 1) * p).round()] / 1000;
  final p50 = pct(0.50);
  final p95 = pct(0.95);
  // Machine-readable line parsed by `bistre_guard perf`.
  final prefix = screenReader ? 'stream_a11y' : 'stream';
  debugPrint(
    '[BISTRE_PERF] ${prefix}_frames=${frameMicros.length} ${prefix}_frame_p50_ms=${p50.toStringAsFixed(2)} ${prefix}_frame_p95_ms=${p95.toStringAsFixed(2)}',
  );
  // The reading pacer trails a fast stream by a fraction of a second; let it catch up.
  for (
    var k = 0;
    k < 60 && ctrl.liveTurn.value!.text.length < text.length;
    k++
  ) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  final streamedLen = ctrl.liveTurn.value?.text.length ?? -1;

  gw.emit(
    RunFinishedEvent(threadId: threadId, nodeId: 'probe', cancelled: false),
  );
  await tester.pumpAndSettle();
  ctrl.dispose();
  await gw.shutdown();
  return (
    frames: frameMicros.length,
    streamedLen: streamedLen,
    expectedLen: text.length,
  );
}

String _buildReasoningTrace(int targetBytes) {
  const stepLine =
      '- Inspecting frame scheduling invariants, rope chunk boundaries, and memoized tool payloads.\n';
  final buf = StringBuffer('### Reasoning trace\n\n');
  while (buf.length < targetBytes) {
    buf.write(stepLine);
  }
  return buf.toString();
}

Future<
  ({
    int frames,
    int thinkingLen,
    int expectedThinkingLen,
    int answerLen,
    int expectedAnswerLen,
  })
>
_thinkingToolProbe(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1320, 820);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final l10n = loadDiskCatalogs();
  final gw = GalleryGateway(connected: true);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    isDevEnvironment: true,
  );
  await ctrl.bootstrap('memory');
  await tester.pumpWidget(
    BistreApp(l10nController: l10n, folioController: ctrl),
  );
  await tester.pumpAndSettle();

  final threadId = ctrl.activeThread!.id;
  gw.emit(RunStartedEvent(threadId: threadId, nodeId: 'probe-think'));
  await tester.pump();

  final thinking = _buildReasoningTrace(48 * 1024);
  const thinkChunk = 480;
  final frameMicros = <int>[];
  final watch = Stopwatch();
  for (var i = 0; i < thinking.length; i += thinkChunk) {
    final end = i + thinkChunk > thinking.length
        ? thinking.length
        : i + thinkChunk;
    gw.emit(
      ThinkingDeltaEvent(
        threadId: threadId,
        nodeId: 'probe-think',
        delta: thinking.substring(i, end),
      ),
    );
    watch
      ..reset()
      ..start();
    await tester.pump(const Duration(milliseconds: 16));
    watch.stop();
    frameMicros.add(watch.elapsedMicroseconds);
  }

  for (var t = 0; t < 40; t++) {
    final toolName = t % 5 == 0
        ? 'edit'
        : t % 3 == 0
        ? 'shell'
        : 'read';
    final argsJson = toolName == 'shell'
        ? '{"command":"cargo test -p bistre-core -- step_$t"}'
        : '{"path":"apps/bistre_app/lib/features/chat/step_$t.dart","offset":1,"limit":120}';
    gw.emit(
      ToolExecutionUpdatedEvent(
        threadId: threadId,
        runId: 'run-probe',
        callId: 'call-$t',
        toolName: toolName,
        argumentsJson: argsJson,
        riskTier: toolName == 'read'
            ? 'tier0_read_only'
            : 'tier2_external_side_effect',
        status: 'completed',
        summary: '$toolName step_$t',
        outputText: 'ok $t',
        durationMs: 12,
      ),
    );
    watch
      ..reset()
      ..start();
    await tester.pump(const Duration(milliseconds: 16));
    watch.stop();
    frameMicros.add(watch.elapsedMicroseconds);
  }

  final answer = List<String>.filled(
    40,
    'Summary paragraph with verified checkpoints and stable streaming frames.\n\n',
  ).join();
  const ansChunk = 120;
  for (var i = 0; i < answer.length; i += ansChunk) {
    final end = i + ansChunk > answer.length ? answer.length : i + ansChunk;
    gw.emit(
      DeltaBatchEvent(
        threadId: threadId,
        nodeId: 'probe-think',
        textDelta: answer.substring(i, end),
      ),
    );
    watch
      ..reset()
      ..start();
    await tester.pump(const Duration(milliseconds: 16));
    watch.stop();
    frameMicros.add(watch.elapsedMicroseconds);
  }

  frameMicros.sort();
  double pct(double p) =>
      frameMicros[((frameMicros.length - 1) * p).round()] / 1000;
  debugPrint(
    '[BISTRE_PERF] thinking_tool_frames=${frameMicros.length} '
    'thinking_tool_frame_p50_ms=${pct(0.50).toStringAsFixed(2)} '
    'thinking_tool_frame_p95_ms=${pct(0.95).toStringAsFixed(2)}',
  );
  for (
    var k = 0;
    k < 60 &&
        (ctrl.liveTurn.value!.thinkingLength < thinking.length ||
            ctrl.liveTurn.value!.textLength < answer.length);
    k++
  ) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  final thinkingLen = ctrl.liveTurn.value?.thinkingLength ?? -1;
  final answerLen = ctrl.liveTurn.value?.textLength ?? -1;

  gw.emit(
    RunFinishedEvent(
      threadId: threadId,
      nodeId: 'probe-think',
      cancelled: false,
    ),
  );
  await tester.pumpAndSettle();
  ctrl.dispose();
  await gw.shutdown();
  return (
    frames: frameMicros.length,
    thinkingLen: thinkingLen,
    expectedThinkingLen: thinking.length,
    answerLen: answerLen,
    expectedAnswerLen: answer.length,
  );
}

const EngineWalletSpendBreakdown _kSampleBreakdown = EngineWalletSpendBreakdown(
  totalRequests: 4,
  totalInputTokens: 1500,
  totalOutputTokens: 500,
  totalCostMicros: 1250000,
  byModel: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'test-reasoning-model',
      requests: 1,
      inputTokens: 900,
      outputTokens: 300,
      costMicros: 900000,
    ),
    EngineSpendBreakdownRow(
      key: 'test-chat-model',
      requests: 3,
      inputTokens: 600,
      outputTokens: 200,
      costMicros: 350000,
    ),
  ],
  byProvider: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'openai',
      requests: 4,
      inputTokens: 1500,
      outputTokens: 500,
      costMicros: 1250000,
    ),
  ],
  byPurpose: <EnginePurposeUsage>[
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.chat,
      requests: 3,
      costMicros: 1100000,
      inputTokens: 1300,
      outputTokens: 450,
    ),
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.title,
      requests: 1,
      costMicros: 150000,
      inputTokens: 200,
      outputTokens: 50,
    ),
  ],
);

void _registerAsyncPanelTests() {
  test('AsyncPanelState exposes tri-state predicates and dataOrNull', () {
    const loading = AsyncPanelState<int>.loading();
    const refreshing = AsyncPanelState<int>.refreshing(7);
    const ready = AsyncPanelState<int>.ready(42);
    const empty = AsyncPanelState<int>.empty();
    final err = AsyncPanelState<int>.error(StateError('boom'));
    expect(
      (loading.isLoading, loading.isBusy, loading.dataOrNull),
      (true, true, null),
    );
    expect(
      (refreshing.isRefreshing, refreshing.isBusy, refreshing.dataOrNull),
      (true, true, 7),
    );
    expect(
      (ready.dataOrNull, ready.isBusy, empty.dataOrNull),
      (42, false, null),
    );
    expect((err.hasError, err.dataOrNull), (true, null));
  });

  testWidgets(
    'FolioAsyncPanel renders skeleton, refresh bar, error retry, and stops shimmer on reduce motion',
    (tester) async {
      var retried = 0;
      AsyncPanelState<String> state = const AsyncPanelState<String>.loading();
      late StateSetter rebuild;

      final l10n = await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return FolioAsyncPanel<String>(
              state: state,
              reduceMotionOverride: true,
              emptyAnnouncement: 'Nothing here',
              onRetry: () => retried++,
              emptyBuilder: (_) => const InkText('Nothing here'),
              builder: (_, data) => InkText(data),
            );
          },
        ),
        settle: true,
      );

      expect(find.byType(FolioSkeletonRows), findsOneWidget);
      expect(find.byType(BistreLiveStatus), findsOneWidget);
      expect(find.text('Nothing here'), findsNothing);

      rebuild(() => state = const AsyncPanelState<String>.refreshing('Prior'));
      await tester.pumpAndSettle();
      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.text('Prior'), findsOneWidget);

      rebuild(() => state = AsyncPanelState<String>.error(StateError('fail')));
      await tester.pumpAndSettle();
      expect(find.byType(BistreStatusMark), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.asyncPanelLoadFailed)), findsOneWidget);
      await tester.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await tester.pump();
      expect(retried, 1);

      rebuild(() => state = const AsyncPanelState<String>.empty());
      await tester.pumpAndSettle();
      expect(find.text('Nothing here'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SpendBreakdownSection shows neutral -- badge and skeletons during delayed load, refreshes on range switch, and ignores stale responses',
    (tester) async {
      final initial = Completer<EngineWalletSpendBreakdown>();
      final todayReq = Completer<EngineWalletSpendBreakdown>();
      final weekReq = Completer<EngineWalletSpendBreakdown>();
      var callCount = 0;

      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>('getWalletSpendBreakdown', (_) {
          callCount++;
          if (callCount == 1) return initial.future;
          if (callCount == 2) return todayReq.future;
          return weekReq.future;
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_spend_async');

      final l10n = await pumpFresh(
        tester,
        SpendBreakdownSection(controller: ctrl),
        size: const Size(820, 640),
      );
      await tester.pump();

      final badge = tester.widget<WaxSealBadge>(
        find.byKey(const ValueKey<String>('spend_breakdown_total_badge')),
      );
      expect((badge.label, badge.status), ('--', WaxSealStatus.neutral));
      expect(find.byType(FolioSkeletonRows), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsNothing,
      );

      initial.complete(_kSampleBreakdown);
      await tester.pumpAndSettle();
      expect(find.byType(FolioSkeletonRows), findsNothing);
      expect(find.text('test-reasoning-model'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('spend_range_today')));
      await tester.pump();
      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.text('test-reasoning-model'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('spend_range_7d')));
      await tester.pump();
      weekReq.complete(EngineWalletSpendBreakdown.empty);
      await tester.pumpAndSettle();
      todayReq.complete(_kSampleBreakdown);
      await tester.pumpAndSettle();

      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SpendBreakdownSection surfaces errors with inline Retry and recovers',
    (tester) async {
      var fail = true;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>('getWalletSpendBreakdown', (_) {
          if (fail) throw StateError('storage unavailable');
          return _kSampleBreakdown;
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_spend_retry');

      final l10n = await pumpFresh(
        tester,
        SpendBreakdownSection(controller: ctrl),
        size: const Size(820, 640),
        settle: true,
      );

      final badge = tester.widget<WaxSealBadge>(
        find.byKey(const ValueKey<String>('spend_breakdown_total_badge')),
      );
      expect((badge.label, badge.status), ('--', WaxSealStatus.neutral));
      expect(find.byType(BistreStatusMark), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.asyncPanelLoadFailed)), findsOneWidget);
      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsNothing,
      );

      fail = false;
      await tester.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await tester.pumpAndSettle();
      expect(find.text('test-reasoning-model'), findsOneWidget);
      expect(find.text(r'$1.25'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatFilesTab shows skeletons while pending, empty after both settle, and recovers on Retry',
    (t) async {
      var filesCompleter = Completer<List<EngineChatFile>>()
        ..complete(const []);
      var cpsCompleter = Completer<List<EngineCheckpoint>>()
        ..complete(const []);
      var failFiles = false;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineChatFile>>('listChatFiles', (_) {
          if (failFiles) return Future<List<EngineChatFile>>.error('io_err');
          return filesCompleter.future;
        })
        ..on<List<EngineCheckpoint>>(
          'listCheckpoints',
          (_) => cpsCompleter.future,
        );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_studio_files_async');

      filesCompleter = Completer<List<EngineChatFile>>();
      cpsCompleter = Completer<List<EngineCheckpoint>>();
      final l10n = await pumpFresh(
        t,
        SizedBox(
          width: 340,
          height: 520,
          child: ListenableBuilder(
            listenable: ctrl,
            builder: (_, _) => ChatFilesTab(controller: ctrl),
          ),
        ),
      );
      await t.pump();

      expect(find.byType(FolioSkeletonRows), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsNothing);

      cpsCompleter.complete(const <EngineCheckpoint>[]);
      await t.pump();
      expect(find.byType(FolioSkeletonRows), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsNothing);

      filesCompleter.complete(const <EngineChatFile>[]);
      await t.pumpAndSettle();
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsOneWidget);

      failFiles = true;
      cpsCompleter = Completer<List<EngineCheckpoint>>()..complete(const []);
      await ctrl.refreshChatFiles();
      await t.pumpAndSettle();
      expect(find.byType(BistreStatusMark), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.commonRetry)), findsOneWidget);

      failFiles = false;
      filesCompleter = Completer<List<EngineChatFile>>()..complete(const []);
      cpsCompleter = Completer<List<EngineCheckpoint>>()..complete(const []);
      await t.tap(find.text(l10n.t(L10nKey.commonRetry)));
      await t.pumpAndSettle();
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioMessageFeed search shows skeletons during debounce/FTS5, explicit no-matches, and inline Retry on error',
    (t) async {
      var searchCompleter = Completer<List<EngineSearchHit>>();
      var failSearch = false;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineSearchHit>>('searchNodes', (_) {
          if (failSearch) return Future<List<EngineSearchHit>>.error('fts_err');
          return searchCompleter.future;
        });

      await withShell(t, gw: gw, (h) async {
        final c = h.controller;
        final tid = c.activeThread!.id;
        final noMatches = h.l10n.t(
          L10nKey.shellSearchResults,
          const <String, Object?>{'count': 0},
        );

        unawaited(c.updateSearch('wal'));
        await t.pump();
        expect(find.byType(FeedSearchResultsList), findsOneWidget);
        expect(find.byType(FolioSkeletonRows), findsOneWidget);
        expect(find.text(noMatches), findsNothing);

        await t.pump(ThreadStore.searchDebounce);
        expect(find.byType(FolioSkeletonRows), findsOneWidget);

        searchCompleter.complete(const <EngineSearchHit>[]);
        await t.pumpAndSettle();
        expect(find.byType(FolioSkeletonRows), findsNothing);
        expect(find.text(noMatches), findsAtLeastNWidgets(1));

        failSearch = true;
        unawaited(c.updateSearch('wal-err'));
        await t.pump(ThreadStore.searchDebounce);
        await t.pumpAndSettle();
        expect(find.byType(BistreStatusMark), findsOneWidget);
        expect(find.text(h.t(L10nKey.commonRetry)), findsOneWidget);

        failSearch = false;
        searchCompleter = Completer<List<EngineSearchHit>>()
          ..complete(<EngineSearchHit>[
            EngineSearchHit(
              nodeId: 'n-1',
              threadId: tid,
              role: 'assistant',
              snippet: 'Matched WAL checkpoint note',
              createdAtMs: 1700000000000,
            ),
          ]);
        await t.tap(find.text(h.t(L10nKey.commonRetry)));
        await t.pump(ThreadStore.searchDebounce);
        await t.pumpAndSettle();
        expect(find.text('Matched WAL checkpoint note'), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'SpendBreakdownSection renders daily spend strip and exports CSV and JSON ledgers',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_ledger_export_');
      final sep = Platform.pathSeparator;
      final csvPath = '${dir.path}${sep}ledger.csv',
          jsonPath = '${dir.path}${sep}ledger.json';
      addTearDown(() => dir.deleteSync(recursive: true));
      final fmts = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method != 'saveLocalFile') return null;
        final name = '${(call.arguments as Map?)?['defaultName'] ?? ''}';
        return name.endsWith('.json') ? jsonPath : csvPath;
      });
      EngineDailySpendRow day(String d, int r, int c) => EngineDailySpendRow(
        dayUtc: d,
        requests: r,
        inputTokens: 160,
        outputTokens: 90,
        costMicros: c,
      );
      final breakdown = EngineWalletSpendBreakdown(
        totalRequests: 3,
        totalInputTokens: 460,
        totalOutputTokens: 290,
        totalCostMicros: 6500,
        byModel: _kSampleBreakdown.byModel,
        byDay: [day('2026-01-01', 2, 2000), day('2026-01-02', 1, 4500)],
      );
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>(
          'getWalletSpendBreakdown',
          (_) => breakdown,
        )
        ..on<String>('exportWalletLedger', (call) {
          final fmt = call.arg(1)! as String;
          fmts.add(fmt);
          return fmt == 'csv' ? 'id,cost_micros\n1,6500\n' : '[{"id":"1"}]';
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_ledger_export_test');
      await pumpFresh(
        tester,
        SpendBreakdownSection(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );
      expect(
        find.byKey(const ValueKey<String>('spend_daily_strip')),
        findsOneWidget,
      );
      expect(find.textContaining('2026-01-01'), findsOneWidget);
      for (final keyName in const ['spend_export_csv', 'spend_export_json']) {
        final prevId = ctrl.toast.value?.id;
        await tester.tap(find.byKey(ValueKey<String>(keyName)));
        for (var i = 0; i < 200; i++) {
          await tester.pump();
          final m = ctrl.toast.value;
          if (m != null && m.id != prevId && m.key == L10nKey.toastExported) {
            break;
          }
          await tester.runAsync(() => Future<void>(() {}));
        }
        await tester.pumpAndSettle();
      }
      expect(fmts, const ['csv', 'json']);
      expect(File(csvPath).readAsStringSync(), 'id,cost_micros\n1,6500\n');
      expect(File(jsonPath).readAsStringSync(), '[{"id":"1"}]');
      expect(tester.takeException(), isNull);
    },
  );
}
