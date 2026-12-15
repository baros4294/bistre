import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

class _PausableOtaGateway extends FakeEngineGateway {
  _PausableOtaGateway() : super(seedConnectedOpenAi: true);

  Completer<String>? stageCompleter;

  @override
  Future<String> stageUpdate(String expectedVersion) async {
    final c = stageCompleter;
    if (c != null) return c.future;
    return super.stageUpdate(expectedVersion);
  }
}

Widget _wrapUnit(Widget child, {String locale = 'en'}) {
  final l10n = loadShellCatalogs()..setLocale(locale);
  return Directionality(
    textDirection: locale == 'ar' ? TextDirection.rtl : TextDirection.ltr,
    child: BistreLocalizations(
      controller: l10n,
      child: BistreTheme(
        data: BistreThemeData.resolve(isDark: false),
        child: ColoredBox(
          color: BistreThemeData.resolve(isDark: false).bgCanvas,
          child: child,
        ),
      ),
    ),
  );
}

void main() {
  group('NodeUsageMeta.tokensPerSecond', () {
    test(
      'uses decode window 1/TPOT for multi-chunk streams with slow TTFT',
      () {
        final meta = NodeUsageMeta.tryParse(
          jsonEncode(<String, Object?>{
            'input_tokens': 200,
            'output_tokens': 45,
            'first_token_ms': 30000,
            'elapsed_ms': 31500,
            'decode_ms': 1500,
            'decode_tokens': 45,
            'generated_output_tokens': 45,
            'output_chunks': 20,
          }),
        );
        expect(meta, isNotNull);
        // (45 - 1) / 1.5s = 29.333... tok/s, never inflated to 300 tok/s.
        expect(meta!.tokensPerSecond, closeTo(44 / 1.5, 0.01));
      },
    );

    test('falls back to honest end-to-end throughput on single-chunk JSON', () {
      final meta = NodeUsageMeta.tryParse(
        jsonEncode(<String, Object?>{
          'output_tokens': 450,
          'first_token_ms': 30000,
          'elapsed_ms': 31500,
          'decode_ms': 0,
          'decode_tokens': 450,
          'generated_output_tokens': 450,
          'output_chunks': 1,
        }),
      );
      expect(meta, isNotNull);
      expect(meta!.tokensPerSecond, closeTo(450 / 31.5, 0.01));
    });

    test('preserves backward compatibility for legacy persisted nodes', () {
      final meta = NodeUsageMeta.tryParse(
        jsonEncode(<String, Object?>{'output_tokens': 100, 'elapsed_ms': 2000}),
      );
      expect(meta, isNotNull);
      expect(meta!.tokensPerSecond, closeTo(50.0, 0.01));
    });
  });

  testWidgets(
    'OTA top banner shows live download progress bar and one-click Install button',
    (tester) async {
      final gw = _PausableOtaGateway();
      gw.updateCheckOverride = const EngineUpdateCheck(
        currentVersion: '1.2.0',
        latestVersion: '1.3.0',
        updateAvailable: true,
        track: 'track_b',
        ownershipMode: 'self_managed',
        signatureVerified: true,
        activeRunsBlocking: false,
        releaseNotes: 'Fixes and QoL improvements.',
        downloadUrl: 'https://example.invalid/bistre-1.3.0-setup.exe',
        sha256Hex: 'a',
        downloadSizeBytes: 10 * 1024 * 1024,
        checkedAtMs: 1700000000000,
      );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      await shell.controller.checkForUpdates();
      await tester.pumpAndSettle();

      // Step 1: Available state shows top banner Update button.
      final updateBtn = find.text(shell.t(L10nKey.settingsUpdatesStage));
      expect(updateBtn, findsOneWidget);

      // Step 2: Start download paused mid-flight and emit live progress events.
      gw.stageCompleter = Completer<String>();
      await tester.tap(updateBtn);
      await tester.pump();

      gw.emit(
        const UpdateDownloadProgressEvent(
          UpdateDownloadProgress(
            version: '1.3.0',
            downloadedBytes: 5 * 1024 * 1024,
            totalBytes: 10 * 1024 * 1024,
            phase: 'downloading',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(find.textContaining('50%'), findsOneWidget);
      expect(find.textContaining('5.0 MB'), findsOneWidget);

      // Step 3: Verifying switches to indeterminate progress label.
      gw.emit(
        const UpdateDownloadProgressEvent(
          UpdateDownloadProgress(
            version: '1.3.0',
            downloadedBytes: 10 * 1024 * 1024,
            totalBytes: 10 * 1024 * 1024,
            phase: 'verifying',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        find.text(
          shell.t(L10nKey.settingsOtaVerifying, <String, Object?>{
            'version': '1.3.0',
          }),
        ),
        findsOneWidget,
      );

      // Step 4: Staging completes -> top banner offers one Install update CTA (no duplicate toast).
      gw.stageCompleter!.complete('.bistre-dev/ota_staging/1.3.0/payload.bin');
      await tester.pumpAndSettle();

      expect(find.text(shell.t(L10nKey.settingsOtaInstall)), findsOneWidget);
      expect(shell.controller.toastKey, isNull);
      expect(
        find.text(
          shell.t(L10nKey.settingsOtaStagedReady, <String, Object?>{
            'version': '1.3.0',
          }),
        ),
        findsOneWidget,
      );

      await tester.pump(const Duration(seconds: 9));
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer renders Markdown, backslash LaTeX, links, and quote callback',
    (tester) async {
      await tester.runAsync(MathFontGate.ensureLoaded);
      String? quotedThinking;
      String? openedLink;

      const sampleThinking = '''
### Plan
- Check ~~old formula~~ and use \\(\\alpha + \\beta\\)
- Read [Bistre docs](https://example.com/docs) and ignore [bad](javascript:alert(1))

---

\\[
E = mc^2
\\]
''';

      await tester.pumpWidget(
        _wrapUnit(
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                UnifiedThinkingToolDrawer(
                  steps: const <TurnTimelineStep>[
                    ThoughtTimelineStep(
                      id: 'th-1',
                      index: 1,
                      text: sampleThinking,
                      durationMs: 2400,
                    ),
                  ],
                  totalDurationMs: 2400,
                  autoCollapse: false,
                  onCopyCode: (_) {},
                  onQuoteThinking: (t) => quotedThinking = t,
                ),
                MarkdownFolioView(
                  markdown: 'Open [Site](https://example.org/guide) and [No](javascript:void(0)).',
                  onCopyCode: (_) {},
                  onOpenLink: (url) => openedLink = url,
                ),
                UnifiedThinkingToolDrawer(
                  steps: const <TurnTimelineStep>[
                    ThoughtTimelineStep(
                      id: 'think-1',
                      index: 1,
                      text: r'Using \(\gamma + \delta\)',
                      durationMs: 1200,
                    ),
                    ToolTimelineStep(
                      entry: ToolActivityEntry(
                        id: 'tool-1',
                        toolName: 'read',
                        summary: 'read Cargo.toml',
                        status: 'completed',
                      ),
                    ),
                  ],
                  autoCollapse: false,
                  onCopyCode: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // UnifiedThinkingToolDrawer uses MarkdownFolioView(compact: true) and renders math + divider.
      expect(
        find.byWidgetPredicate((w) => w is MarkdownFolioView && w.compact),
        findsAtLeastNWidgets(1),
      );
      expect(find.byType(MathFolioView), findsOneWidget);
      expect(find.byType(FolioDivider), findsAtLeastNWidgets(1));

      final plainTexts = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.textSpan?.toPlainText() ?? t.data ?? '')
          .join('\n');
      expect(plainTexts, contains('α + β'));
      expect(plainTexts, contains('[bad](javascript:alert(1))'));
      expect(plainTexts, contains('γ + δ'));

      // Quote thinking button invokes callback.
      final quoteBtn = find.byWidgetPredicate(
        (w) => w is BistreIconButton && w.icon == BistreUiIcon.reply,
      );
      expect(quoteBtn, findsAtLeastNWidgets(1));
      await tester.tap(quoteBtn.first);
      await tester.pump();
      expect(quotedThinking, isNotNull);

      // Safe https link recognizer triggers onOpenLink; javascript: link stays inert.
      final linkRichText = tester
          .widgetList<Text>(find.byType(Text))
          .firstWhere(
            (t) => (t.textSpan?.toPlainText() ?? '').contains('Open Site and'),
          );
      final rootSpan = linkRichText.textSpan! as TextSpan;
      final children = rootSpan.children ?? const <InlineSpan>[];
      final safeSpan = children.whereType<TextSpan>().firstWhere(
        (s) => s.text == 'Site',
      );
      expect(safeSpan.recognizer, isA<TapGestureRecognizer>());
      (safeSpan.recognizer! as TapGestureRecognizer).onTap?.call();
      expect(openedLink, 'https://example.org/guide');
    },
  );

  testWidgets('message Copy button shows inline check confirmation on tap', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    await shell.controller.submitPassage('Hello world');
    await tester.pumpAndSettle();

    final copyBtn = find.byWidgetPredicate(
      (w) =>
          w is BistreIconButton &&
          w.icon == BistreUiIcon.copy &&
          w.semanticsLabel == shell.t(L10nKey.chatActionCopy),
    );
    expect(copyBtn, findsAtLeastNWidgets(1));
    await tester.tap(copyBtn.first);
    await tester.pump();

    expect(
      find.byWidgetPredicate(
        (w) =>
            w is BistreIconButton &&
            w.icon == BistreUiIcon.check &&
            w.semanticsLabel == shell.t(L10nKey.chatActionCopied),
      ),
      findsOneWidget,
    );

    await tester.pump(const Duration(milliseconds: 1500));
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is BistreIconButton &&
            w.icon == BistreUiIcon.check &&
            w.semanticsLabel == shell.t(L10nKey.chatActionCopied),
      ),
      findsNothing,
    );

    await tester.pump(const Duration(seconds: 9));
  });
}
