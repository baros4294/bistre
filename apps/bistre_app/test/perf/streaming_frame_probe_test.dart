import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/features/chat/composer/prompt_template_variables.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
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

  test('extractPromptVariables and renderPromptTemplate handle defaults', () {
    const body =
        'Explain {{topic}} to {{audience|general readers}} about {{ topic }}.';
    final vars = extractPromptVariables(body);
    expect(vars.map((v) => v.name).toList(), <String>['topic', 'audience']);
    expect(vars[0].defaultValue, isEmpty);
    expect(vars[1].defaultValue, 'general readers');
    expect(
      renderPromptTemplate(body, const <String, String>{'topic': 'SQLite'}),
      'Explain SQLite to general readers about SQLite.',
    );
    expect(
      renderPromptTemplate(body, const <String, String>{
        'topic': 'WAL',
        'audience': 'engineers',
      }),
      'Explain WAL to engineers about WAL.',
    );
    expect(extractPromptVariables('Plain prompt without vars'), isEmpty);
    const sample = EnginePromptTemplate(
      id: 'p1',
      title: 'Architecture Review',
      body: 'Audit lock contention and tail latency',
      tags: <String>['rust', 'perf'],
    );
    expect(promptMatchesQuery(sample, ''), isTrue);
    expect(promptMatchesQuery(sample, 'arch'), isTrue);
    expect(promptMatchesQuery(sample, 'rust'), isTrue);
    expect(promptMatchesQuery(sample, 'latency'), isTrue);
    expect(promptMatchesQuery(sample, 'python'), isFalse);
  });

  testWidgets('variable fill dialog previews, substitutes, and honors IME', (
    t,
  ) async {
    final composerEd = find.descendant(
      of: find.byKey(const Key('composer_input')),
      matching: find.byType(EditableText),
    );
    await withShell(t, (s) async {
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Explain Topic',
          body: 'Explain {{topic}} for {{audience|beginners}} clearly.',
          tags: <String>['learn'],
        ),
        showSavedToast: false,
      );
      await t.tap(composerEd);
      await t.enterText(composerEd, '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();
      expect(
        find.byKey(const Key('prompt_variable_fill_dialog')),
        findsOneWidget,
      );
      expect(find.text('Explain  for beginners clearly.'), findsOneWidget);

      final topicField = find.descendant(
        of: find.byKey(const Key('prompt_var_input_topic')),
        matching: find.byType(EditableText),
      );
      await t.enterText(topicField, 'B-trees');
      await t.pump();
      expect(
        find.text('Explain B-trees for beginners clearly.'),
        findsOneWidget,
      );

      final composerCtrl = t.widget<EditableText>(composerEd).controller;
      composerCtrl.value = const TextEditingValue(
        text: '/explain',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 0, end: 8),
      );
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();
      expect(composerCtrl.text, '/explain');

      composerCtrl.value = const TextEditingValue(
        text: '/ex',
        selection: TextSelection.collapsed(offset: 3),
      );
      await t.enterText(composerEd, '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();
      await t.enterText(topicField, 'B-trees');
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();
      expect(
        t.widget<EditableText>(composerEd).controller.text,
        'Explain B-trees for beginners clearly.',
      );
    });
  });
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
