import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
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

  testWidgets(
    'FolioComposer debounces draft breakdown updates and ignores out-of-order responses',
    (tester) async {
      final first = Completer<EngineContextBreakdown>();
      final second = Completer<EngineContextBreakdown>();
      final seen = <String>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineContextBreakdown>('contextBreakdown', (call) {
          final draft = (call.named['draft'] as String?) ?? '';
          if (draft.isEmpty) {
            return const EngineContextBreakdown(
              totalSent: 500,
              limitTokens: 100000,
            );
          }
          seen.add(draft);
          if (draft == 'first') return first.future;
          if (draft == 'second') return second.future;
          return const EngineContextBreakdown(
            totalSent: 700,
            limitTokens: 100000,
          );
        });
      await seedConversation(gw, title: 'Draft Cost', messages: 1);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final focus = FocusNode();
      addTearDown(() async {
        focus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_composer_debounce');
      await pumpFresh(
        tester,
        FolioComposer(controller: ctrl, focusNode: focus),
        size: const Size(1280, 800),
        settle: true,
      );
      final input = find.byType(EditableText);
      await tester.enterText(input, 'ignored');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(input, 'first');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seen, const <String>['first']);
      await tester.enterText(input, 'second');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seen, const <String>['first', 'second']);
      second.complete(
        const EngineContextBreakdown(
          totalSent: 900,
          limitTokens: 100000,
          estimatedRequestCostMicros: 9000,
        ),
      );
      await pumpFrames(tester);
      first.complete(
        const EngineContextBreakdown(
          totalSent: 600,
          limitTokens: 100000,
          estimatedRequestCostMicros: 1000,
        ),
      );
      await pumpFrames(tester);
      expect(ctrl.contextBreakdown.value.totalSent, 900);
      expect(ctrl.contextBreakdown.value.estimatedRequestCostMicros, 9000);
    },
  );

  testWidgets(
    'SpendBreakdownSection renders daily spend strip and exports CSV and JSON ledgers',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_ledger_export_');
      final csvPath = '${dir.path}${Platform.pathSeparator}ledger.csv';
      final jsonPath = '${dir.path}${Platform.pathSeparator}ledger.json';
      addTearDown(() => dir.deleteSync(recursive: true));
      final fmts = <String>[];
      mockHostChannel(tester, (call) {
        if (call.method != 'saveLocalFile') return null;
        final name =
            ((call.arguments as Map?)?['defaultName'] as String?) ?? '';
        return name.endsWith('.json') ? jsonPath : csvPath;
      });
      const breakdown = EngineWalletSpendBreakdown(
        totalRequests: 3,
        totalInputTokens: 460,
        totalOutputTokens: 290,
        totalCostMicros: 6500,
        byModel: [
          EngineSpendBreakdownRow(
            key: 'test-chat-model',
            requests: 3,
            inputTokens: 460,
            outputTokens: 290,
            costMicros: 6500,
          ),
        ],
        byDay: [
          EngineDailySpendRow(
            dayUtc: '2026-01-01',
            requests: 2,
            inputTokens: 160,
            outputTokens: 90,
            costMicros: 2000,
          ),
          EngineDailySpendRow(
            dayUtc: '2026-01-02',
            requests: 1,
            inputTokens: 300,
            outputTokens: 200,
            costMicros: 4500,
          ),
        ],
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
        BudgetSafetySettingsView(controller: ctrl),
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
          final msg = ctrl.toast.value;
          if (msg != null &&
              msg.id != prevId &&
              msg.key == L10nKey.toastExported)
            break;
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
