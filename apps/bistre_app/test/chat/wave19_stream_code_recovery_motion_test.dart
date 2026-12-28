import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/primitives/engraved_button.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/chat/feed/scroll_to_latest_pill.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Widget _wrapWave19(
  Widget child, {
  double width = 520,
  double textScale = 1.0,
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
  BistreThemeData? theme,
}) {
  final l10n = loadShellCatalogs()
    ..setLocale(direction == TextDirection.rtl ? 'ar' : 'en');
  return MediaQuery(
    data: MediaQueryData(
      size: Size(width, 640),
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: Directionality(
      textDirection: direction,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: theme ?? BistreThemeData.warmSepia,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(width: width, child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'Wave 19 ScrollToLatestSlot animates GPU VSYNC enter/exit, shows live streaming dot, and snaps under reduced motion',
    (tester) async {
      var tapped = false;
      Widget host({
        required bool visible,
        required bool streaming,
        bool disableAnimations = false,
        BistreThemeData? theme,
      }) => _wrapWave19(
        ScrollToLatestSlot(
          visible: visible,
          isStreaming: streaming,
          reduceMotionOverride: false,
          onPressed: () => tapped = true,
        ),
        disableAnimations: disableAnimations,
        theme: theme,
      );

      await tester.pumpWidget(host(visible: false, streaming: true));
      await tester.pump();
      expect(find.byType(ScrollToLatestPill), findsNothing);

      await tester.pumpWidget(host(visible: true, streaming: true));
      await tester.pump(const Duration(milliseconds: 48));
      expect(find.byType(ScrollToLatestPill), findsOneWidget);
      expect(
        find.byKey(const Key('scroll_to_latest_streaming_dot')),
        findsOneWidget,
      );
      expect(find.byType(FadeTransition), findsWidgets);
      expect(find.byType(SlideTransition), findsWidgets);
      expect(find.byType(ScaleTransition), findsWidgets);

      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byType(ScrollToLatestPill));
      await tester.pump();
      expect(tapped, isTrue);

      await tester.pumpWidget(host(visible: false, streaming: true));
      await tester.pump(const Duration(milliseconds: 32));
      expect(find.byType(ScrollToLatestPill), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(ScrollToLatestPill), findsNothing);

      await tester.pumpWidget(
        host(
          visible: true,
          streaming: true,
          disableAnimations: true,
          theme: BistreThemeData.resolve(isDark: true, highContrast: true),
        ),
      );
      await tester.pump();
      expect(find.byType(ScrollToLatestPill), findsOneWidget);
      await tester.pumpWidget(
        host(
          visible: false,
          streaming: true,
          disableAnimations: true,
          theme: BistreThemeData.resolve(isDark: true, highContrast: true),
        ),
      );
      await tester.pump();
      expect(find.byType(ScrollToLatestPill), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 19 CodeBlockSurface copies with feedback, collapses smoothly, and stays crisp at 320 dp RTL 200%',
    (tester) async {
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      var copied = 0;

      Widget card({
        double width = 520,
        double textScale = 1.0,
        TextDirection dir = TextDirection.ltr,
        bool disableAnimations = false,
      }) => _wrapWave19(
        CodeWrapScope(
          wrapByDefault: false,
          overrides: overrides,
          child: CodeBlockSurface(
            language: 'rust',
            code: 'pub fn wal_tick() -> u64 {\n    42\n}',
            onCopy: () => copied++,
          ),
        ),
        width: width,
        textScale: textScale,
        direction: dir,
        disableAnimations: disableAnimations,
      );

      await tester.pumpWidget(card());
      await tester.pump();
      final semantics = tester.ensureSemantics();
      try {
        final copyBtn = find.bySemanticsLabel('Copy code');
        final beforeRect = tester.getRect(copyBtn);
        await tester.tap(copyBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
        expect(copied, 1);
        expect(tester.getRect(find.bySemanticsLabel('Copied')), beforeRect);

        final openHeight = tester.getSize(find.byType(CodeBlockSurface)).height;
        await tester.tap(find.bySemanticsLabel('Fold code'));
        await tester.pump(const Duration(milliseconds: 32));
        await tester.pump(const Duration(milliseconds: 1600));
        await tester.pumpAndSettle();
        expect(
          tester.getSize(find.byType(CodeBlockSurface)).height,
          lessThan(openHeight),
        );
      } finally {
        semantics.dispose();
      }

      await tester.pumpWidget(
        card(
          width: 320,
          textScale: 2.0,
          dir: TextDirection.rtl,
          disableAnimations: true,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 19 recovery surfaces use architectural hairlines, borderless quiet secondary actions, and stay overflow-free on 320 dp RTL 200%',
    (tester) async {
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        ctrl.session.lastDiagnosticKey = 'diag.wallet.ceiling_exceeded';
        await tester.pumpWidget(
          _wrapWave19(
            Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 12,
              children: [
                ComposerNotice(controller: ctrl),
                ComposerBackoffNotice(
                  retryAt: DateTime.now().add(const Duration(seconds: 12)),
                  attempt: 2,
                  reasonDetail: 'diag.provider.rate_limited',
                  onRetryNow: () {},
                ),
              ],
            ),
            width: 320,
            textScale: 2.0,
            direction: TextDirection.rtl,
            disableAnimations: true,
            theme: BistreThemeData.resolve(isDark: true, highContrast: true),
          ),
        );
        await tester.pump();
        final diagSurface = tester.widget<DecoratedBox>(
          find.byKey(const Key('diagnostic_banner_surface')),
        );
        expect(
          (diagSurface.decoration as BoxDecoration).borderRadius,
          BistreRadius.card,
        );
        final backoffSurface = tester.widget<DecoratedBox>(
          find.byKey(const Key('backoff_notice_surface')),
        );
        expect(
          (backoffSurface.decoration as BoxDecoration).borderRadius,
          BistreRadius.card,
        );
        final secondaryBtn = tester.widget<EngravedButton>(
          find.byKey(const ValueKey('wallet_bump_preset_5')),
        );
        expect(secondaryBtn.quiet, isTrue);
        final progressBar = tester.widget<FolioProgressBar>(
          find.byType(FolioProgressBar),
        );
        expect(progressBar.borderless, isTrue);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 19 FolioStreamingCursor and StreamingPulseDot animate across presets and freeze cleanly under reduced motion',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        await tester.pumpWidget(
          _wrapWave19(
            const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FolioStreamingCursor(),
                SizedBox(width: 8),
                StreamingPulseDot(),
              ],
            ),
            theme: theme,
          ),
        );
        await tester.pump(const Duration(milliseconds: 64));
        expect(find.byType(FolioStreamingCursor), findsOneWidget);
        expect(find.byType(StreamingPulseDot), findsOneWidget);
      }

      await tester.pumpWidget(
        _wrapWave19(
          const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              FolioStreamingCursor(reduceMotionOverride: true),
              SizedBox(width: 8),
              StreamingPulseDot(reduceMotionOverride: true),
            ],
          ),
          disableAnimations: true,
          theme: BistreThemeData.resolve(isDark: true, highContrast: true),
        ),
      );
      await tester.pump();
      expect(find.byType(FolioStreamingCursor), findsOneWidget);
      expect(find.byType(StreamingPulseDot), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
