import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart'
    show LiveTextRope;
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/streaming_markdown_tracker.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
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
        expect(result.flattensDuringStream, 0);
        expect(result.fullSlicesDuringStream, 0);
        expect(result.maxTailSlice, lessThan(2048));
        expect(result.cacheAfterStream, result.cacheBefore);
        expect(
          result.lateP50Ms,
          lessThanOrEqualTo(result.earlyP50Ms * 2.5 + 4.0),
        );
      },
      semanticsEnabled: screenReader,
    );
  }

  _registerAsyncPanelTests();
}

Future<
  ({
    int frames,
    int streamedLen,
    int expectedLen,
    int flattensDuringStream,
    int fullSlicesDuringStream,
    int maxTailSlice,
    int cacheBefore,
    int cacheAfterStream,
    double earlyP50Ms,
    double lateP50Ms,
  })
>
_probe(WidgetTester tester, {required bool screenReader}) async {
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
  LiveTextRope.debugTotalFlattenCount = 0;
  StreamingMarkdownTracker.debugResetCounters();
  final cacheBefore = MarkdownFolioView.debugParseCacheEntries;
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
  final flattensDuringStream = LiveTextRope.debugTotalFlattenCount;
  final fullSlicesDuringStream =
      StreamingMarkdownTracker.debugFullRopeSliceCount;
  final maxTailSlice = StreamingMarkdownTracker.debugMaxTailSliceLength;
  final cacheAfterStream = MarkdownFolioView.debugParseCacheEntries;
  final half = frameMicros.length ~/ 2;
  final earlySorted = frameMicros.sublist(0, half)..sort();
  final lateSorted = frameMicros.sublist(half)..sort();
  final earlyP50Ms = earlySorted[earlySorted.length ~/ 2] / 1000;
  final lateP50Ms = lateSorted[lateSorted.length ~/ 2] / 1000;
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
    flattensDuringStream: flattensDuringStream,
    fullSlicesDuringStream: fullSlicesDuringStream,
    maxTailSlice: maxTailSlice,
    cacheBefore: cacheBefore,
    cacheAfterStream: cacheAfterStream,
    earlyP50Ms: earlyP50Ms,
    lateP50Ms: lateP50Ms,
  );
}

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
      expect(find.text(l10n.t(L10nKey.studioFilesEmpty)), findsNothing);

      cpsCompleter.complete(const <EngineCheckpoint>[]);
      await t.pump();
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
}
