import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:bistre_app/platform/desktop_window_bounds.dart';
import 'package:bistre_app/platform/quick_ask_host.dart';
import 'package:flutter/services.dart';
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
    'QuickAskScreen never auto-reads clipboard, attaches on click, pins, escapes, and hands off',
    (tester) async {
      tester.view.physicalSize = const Size(480, 440);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final hostCalls = <(String, Map<String, Object?>?)>[];
      BistreQuickAskHost.debugInvokeOverride = (method, args) async {
        hostCalls.add((method, args));
        return true;
      };
      addTearDown(() => BistreQuickAskHost.debugInvokeOverride = null);
      var clipboardReads = 0;
      String? clipText = 'Snippet from clipboard';
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final l10n = loadShellCatalogs();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
        translateKey: l10n.t,
      );
      addTearDown(ctrl.dispose);
      await ctrl.bootstrap('memory');
      final theme = BistreThemeData.resolve(isDark: false, themeId: 'atelier');
      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: BistreTheme(
            data: theme,
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: WidgetsApp(
                color: theme.accentWax,
                debugShowCheckedModeBanner: false,
                pageRouteBuilder: <T>(RouteSettings s, WidgetBuilder b) =>
                    PageRouteBuilder<T>(
                      settings: s,
                      pageBuilder: (ctx, _, _) => b(ctx),
                    ),
                home: QuickAskScreen(
                  controller: ctrl,
                  onReadClipboardAttachments: () async {
                    clipboardReads++;
                    return (files: const <String>[], png: null);
                  },
                  onReadClipboardText: () async => clipText,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Finder iconBtn(BistreUiIcon icon) => find.byWidgetPredicate(
        (w) => w is BistreIconButton && w.icon == icon,
      );

      expect(clipboardReads, 0);
      await tester.tap(iconBtn(BistreUiIcon.paperclip));
      await tester.pumpAndSettle();
      expect(clipboardReads, 1);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'Snippet from clipboard',
      );
      clipText = '';
      await tester.tap(iconBtn(BistreUiIcon.paperclip));
      await tester.pumpAndSettle();
      expect(clipboardReads, 2);
      expect(find.text(l10n.t(L10nKey.quickAskClipboardEmpty)), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isTrue);
      hostCalls.clear();

      await tester.tap(iconBtn(BistreUiIcon.pin));
      await tester.pump();
      expect(
        hostCalls.any(
          (c) => c.$1 == 'setQuickAskPinned' && c.$2?['pinned'] == true,
        ),
        isTrue,
      );
      hostCalls.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isFalse);

      await tester.tap(iconBtn(BistreUiIcon.exportIcon));
      await tester.pump();
      expect(
        hostCalls.any(
          (c) =>
              c.$1 == 'openInMainWindow' &&
              c.$2?['threadId'] == ctrl.activeThread?.id,
        ),
        isTrue,
      );
    },
  );

  test('QuickAskWindowBounds supports X11/Windows, omits x/y on Wayland, and parses Linux hotkey status', () {
    const winBounds = QuickAskWindowBounds(
      x: 180,
      y: 90,
      width: 520,
      height: 460,
    );
    expect((winBounds.x, winBounds.y), (180, 90));
    final parsedWin = QuickAskWindowBounds.tryParseJson(
      winBounds.toJsonString(),
    );
    expect(parsedWin, winBounds);
    expect(parsedWin!.toHostMap(), <String, Object>{
      'width': 520,
      'height': 460,
      'x': 180,
      'y': 90,
    });

    const waylandBounds = QuickAskWindowBounds(width: 480, height: 420);
    final parsedWayland = QuickAskWindowBounds.tryParseJson(
      waylandBounds.toJsonString(),
    );
    expect(parsedWayland, waylandBounds);
    expect(parsedWayland!.toHostMap().containsKey('x'), isFalse);
    expect(parsedWayland.toHostMap().containsKey('y'), isFalse);
    expect(
      QuickAskWindowBounds.tryParseMap(<String, Object?>{
        'width': 200,
        'height': 200,
      }),
      isNull,
    );

    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"active"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: false, unsupported: false),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"refused"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: true, unsupported: false),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"unsupported"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: false, unsupported: true),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+K","status":"refused"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      isNull,
    );
  });

  testWidgets(
    'main window handoff selects exact thread and Linux settings shows unsupported notice',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final mainChat = gw.seedThread(title: 'Main Chat', updatedAtMs: 1000);
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        ctrl.openSettingsAt(SettingsTab.appearance, sectionKey: 'shortcuts');
        await tester.pumpAndSettle();
        BistreQuickAskHost.quickEntryUnsupported.value = true;
        await tester.pumpAndSettle();
        final unsupported = find.text(
          s.t(L10nKey.shortcutsQuickEntryUnsupported),
        );
        await tester.scrollUntilVisible(
          unsupported,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
        expect(unsupported, findsOneWidget);

        final quickThread = gw.seedThread(
          title: 'Quick Question',
          updatedAtMs: 2000,
        );
        gw.seedNode(
          threadId: quickThread.id,
          role: 'user',
          content: 'Explain Rust Pin',
        );
        expect(ctrl.activeThread?.id, mainChat.id);

        BistreQuickAskHost.handleHostCall(
          MethodCall('onOpenThreadFromQuickAsk', <String, Object?>{
            'threadId': quickThread.id,
          }),
        );
        await tester.pumpAndSettle();
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.activeThread?.id, quickThread.id);
      });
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
