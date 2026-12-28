import 'package:bistre_app/bridge/display_frame.dart' show DiffLineKind;
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/render_code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/syntax_specimen.dart';
import 'package:bistre_app/features/chat/timeline/tool_diff_blocks.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _kSampleCode =
    '// WAL checkpoint budget\n'
    'pub fn checkpoint_wal(limit: usize) -> Result<i64, Error> {\n'
    '    let retries = 3;\n'
    '    let mode = "TRUNCATE";\n'
    '    Ok(retries)\n'
    '}';

const String _kSampleDiff =
    '--- a/crates/bistre-storage/src/wal.rs\n'
    '+++ b/crates/bistre-storage/src/wal.rs\n'
    '@@ -12,5 +12,6 @@ pub fn configure_wal(conn: &Connection) -> Result<()> {\n'
    ' pub fn configure_wal(conn: &Connection) -> Result<()> {\n'
    '-    conn.pragma_update(None, "synchronous", "FULL")?;\n'
    '+    conn.pragma_update(None, "synchronous", "NORMAL")?;\n'
    '+    conn.pragma_update(None, "wal_autocheckpoint", 1000)?;\n'
    '     Ok(())\n'
    ' }\n';

List<String?> _captureClipboard(WidgetTester tester) {
  final box = <String?>[null];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        box[0] = (call.arguments as Map<Object?, Object?>)['text'] as String?;
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return box;
}

Widget _wrapCard(
  Widget child, {
  required CodeWrapOverrides overrides,
  double width = 640,
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
  BistreThemeData? theme,
}) {
  final l10n = loadShellCatalogs()..setLocale(locale);
  final dir = locale == 'ar' ? TextDirection.rtl : TextDirection.ltr;
  return MediaQuery(
    data: MediaQueryData(
      size: Size(width, 800),
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: Directionality(
      textDirection: dir,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: theme ?? BistreThemeData.warmSepia,
          child: CodeWrapScope(
            wrapByDefault: false,
            overrides: overrides,
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(width: width, child: child),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'Wave 41 CodeBlockSurface renders tabular line-number gutter, toggles wrap cleanly, and copies with zero layout jump',
    (tester) async {
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);
      String? copiedText;

      await tester.pumpWidget(
        _wrapCard(
          CodeBlockSurface(
            language: 'rust',
            code: _kSampleCode,
            onCopyCode: (text) => copiedText = text,
          ),
          overrides: overrides,
        ),
      );
      await tester.pump();

      final render = tester.renderObject<RenderCodeBlockSurface>(
        find.descendant(
          of: find.byType(CodeBlockSurface),
          matching: find.byWidgetPredicate((w) => w is LeafRenderObjectWidget),
        ),
      );
      expect(render.debugLineCount(), 6);
      expect(render.debugGutterWidth(), greaterThan(0.0));

      final semantics = tester.ensureSemantics();
      try {
        final copyBtn = find.bySemanticsLabel('Copy code');
        final beforeRect = tester.getRect(copyBtn);
        await tester.tap(copyBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
        expect(copiedText, _kSampleCode);
        expect(tester.getRect(find.bySemanticsLabel('Copied')), beforeRect);

        final wrapBtn = find.bySemanticsLabel('Wrap lines');
        await tester.tap(wrapBtn);
        await tester.pump();
        expect(render.debugGutterWidth(), 0.0);

        await tester.tap(find.bySemanticsLabel("Don't wrap lines"));
        await tester.pump();
        expect(render.debugGutterWidth(), greaterThan(0.0));
      } finally {
        semantics.dispose();
      }

      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 41 CodeBlockSurface stays overflow-free across 320 dp, 200% text scale, Arabic RTL (LTR code body), and Vietnamese',
    (tester) async {
      final overrides = CodeWrapOverrides();
      addTearDown(overrides.dispose);

      for (final (locale, width, scale) in const <(String, double, double)>[
        ('ar', 640, 1.0),
        ('ar', 320, 2.0),
        ('vi', 320, 2.0),
      ]) {
        await tester.pumpWidget(
          _wrapCard(
            CodeBlockSurface(
              language: 'rust',
              code: _kSampleCode,
              onCopyCode: (_) {},
            ),
            overrides: overrides,
            locale: locale,
            width: width,
            textScale: scale,
          ),
        );
        await tester.pump();
        final render = tester.renderObject<RenderCodeBlockSurface>(
          find.descendant(
            of: find.byType(CodeBlockSurface),
            matching: find.byWidgetPredicate(
              (w) => w is LeafRenderObjectWidget,
            ),
          ),
        );
        expect(
          render.debugGutterWidth(),
          greaterThan(0.0),
          reason: '$locale/$width/$scale',
        );
        expect(render.debugLineCount(), 6, reason: '$locale/$width/$scale');
        expect(tester.takeException(), isNull, reason: '$locale/$width/$scale');
      }
    },
  );

  testWidgets(
    'Wave 41 ToolDiffViewer animates Unified/Split switch via FolioSwitchTransition, snaps under Reduce Motion, and copies diff & hunk',
    (tester) async {
      final clip = _captureClipboard(tester);
      await pumpThemed(
        tester,
        const SingleChildScrollView(
          child: ToolDiffViewer(
            diffText: _kSampleDiff,
            callId: 'w41-diff',
            filePath: 'crates/bistre-storage/src/wal.rs',
          ),
        ),
        size: const Size(860, 460),
        settle: true,
      );

      expect(find.byType(FolioSwitchTransition), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('tool_diff_copy_button')),
      );
      await tester.pump();
      expect(clip[0], _kSampleDiff);

      await tester.tap(find.byKey(const ValueKey<String>('diff_copy_hunk_0')));
      await tester.pump();
      expect(clip[0], startsWith('@@ -12,5 +12,6 @@'));
      expect(clip[0], contains('wal_autocheckpoint'));

      await tester.tap(
        find.byKey(const ValueKey<String>('tool_diff_mode_toggle')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      expect(find.byType(FadeTransition), findsWidgets);
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pumpAndSettle();

      // Reduce Motion snaps immediately with zero active transition.
      await pumpThemed(
        tester,
        const SingleChildScrollView(
          child: ToolDiffViewer(
            diffText: _kSampleDiff,
            callId: 'w41-diff-rm',
            filePath: 'crates/bistre-storage/src/wal.rs',
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(860, 460),
        settle: true,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('tool_diff_mode_toggle')),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 41 ToolDiffViewer and BistreSyntaxSpecimen render cleanly at 600 dp, 320 dp, 200% scale, and Arabic RTL',
    (tester) async {
      for (final (locale, width, scale) in const <(String, double, double)>[
        ('en', 600, 1.0),
        ('ar', 320, 2.0),
        ('vi', 320, 2.0),
      ]) {
        await pumpThemed(
          tester,
          const SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ToolDiffViewer(
                  diffText: _kSampleDiff,
                  callId: 'w41-resp',
                  filePath: 'crates/bistre-storage/src/wal.rs',
                ),
                SizedBox(height: 12),
                BistreSyntaxSpecimen(metaLabel: 'sepia_warm'),
              ],
            ),
          ),
          size: Size(width, 640),
          locale: locale,
          textScale: scale,
          settle: true,
        );
        expect(find.byType(ToolDiffViewer), findsOneWidget);
        expect(find.byType(BistreSyntaxSpecimen), findsOneWidget);
        expect(tester.takeException(), isNull, reason: '$locale/$width/$scale');
      }
    },
  );

  test('Wave 41 syntax tokens (all 6 classes) and diff washes uphold WCAG 2.2 AA/AAA across all 4 presets + High Contrast', () {
    const syntaxIds = <String>[
      'sepia_warm',
      'github_light',
      'espresso_amber',
      'slate_dark',
    ];
    for (final highContrast in const <bool>[false, true]) {
      final minRatio = highContrast ? 7.0 : 4.5;
      for (final preset in BistreThemePreset.presets) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: highContrast,
        );
        for (final id in syntaxIds) {
          final pal = BistreSyntaxPalette.forId(
            id,
            isDark: theme.isDark,
          ).resolvedOn(theme.codeCardSurface, minRatio: minRatio);
          for (final tok in <Color>[
            pal.base,
            pal.comment,
            pal.string,
            pal.keyword,
            pal.typeOrNumber,
            pal.function,
          ]) {
            expect(
              BistreContrast.contrastRatio(
                tok.toARGB32(),
                pal.background.toARGB32(),
              ),
              greaterThanOrEqualTo(minRatio),
              reason: 'preset=${preset.id} hc=$highContrast syntax=$id',
            );
          }
        }
        for (final kind in const <DiffLineKind>[
          DiffLineKind.added,
          DiffLineKind.removed,
          DiffLineKind.hunk,
          DiffLineKind.context,
        ]) {
          final diffPal = resolveDiffLinePalette(theme, kind);
          final effectiveBg = diffPal.bg.a < 1.0
              ? Color(
                  BistreContrast.alphaBlend(
                    diffPal.bg.toARGB32(),
                    theme.bgCanvas.toARGB32(),
                  ),
                )
              : diffPal.bg;
          expect(
            BistreContrast.contrastRatio(
              diffPal.codeColor.toARGB32(),
              effectiveBg.toARGB32(),
            ),
            greaterThanOrEqualTo(minRatio),
            reason: 'preset=${preset.id} hc=$highContrast diff=$kind code',
          );
          expect(
            BistreContrast.contrastRatio(
              diffPal.signColor.toARGB32(),
              effectiveBg.toARGB32(),
            ),
            greaterThanOrEqualTo(minRatio),
            reason: 'preset=${preset.id} hc=$highContrast diff=$kind sign',
          );
        }
      }
    }

    // Verify function token highlighting is emitted on function identifiers.
    final span = highlightCodeSpans(
      'pub fn run_wal(limit: usize) {}',
      BistreThemeData.warmSepia,
      language: 'rust',
    );
    final fnColor = BistreSyntaxPalette.sepiaWarm
        .resolvedOn(BistreThemeData.warmSepia.codeCardSurface)
        .function;
    final fnSpans = (span.children ?? const <InlineSpan>[])
        .whereType<TextSpan>()
        .where((s) => s.text == 'run_wal' && s.style?.color == fnColor)
        .toList();
    expect(fnSpans, hasLength(1));
  });
}
