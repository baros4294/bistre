import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/feed/feed_welcome_desk.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer_body.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import '../support/shell_harness.dart' show configureTestView;

Widget _wrap({
  required BistreLocalizationController l10n,
  required BistreThemeData theme,
  required Widget child,
  TextDirection direction = TextDirection.ltr,
}) => BistreLocalizations(
  controller: l10n,
  child: Directionality(
    textDirection: direction,
    child: BistreTheme(
      data: theme,
      child: ColoredBox(color: theme.bgCanvas, child: child),
    ),
  ),
);

PassageItem _buildPassage(EngineNode node, {EngineRenderTurn? renderTurn}) =>
    PassageItem(
      node: node,
      renderTurn: renderTurn,
      onOpenAttachment: (_) {},
      assistantName: 'Bistre',
      activeProvider: null,
      showTokenMetrics: false,
      showBottomDivider: true,
      reduceMotionOverride: true,
      onCopy: () {},
      onCopyCode: (_) {},
      onSaveCode: (_, _) async {},
      onReply: () {},
      onQuoteThinking: (_) {},
      onToggleContextPin: () {},
      onEditResend: (_) async => true,
      onRegenerate: () {},
      onDelete: () {},
    );

Future<void> _maybeCapture(
  WidgetTester tester,
  GlobalKey key,
  String fileName,
) async {
  final outPath = Platform.environment['BISTRE_CAPTURE_SLICE1_DIR'];
  if (outPath == null || outPath.isEmpty) return;
  final dir = Directory(outPath)..createSync(recursive: true);
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    final ro = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await ro.toImage(pixelRatio: 1.5);
    final bd = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (bd != null) {
      File('${dir.path}/$fileName').writeAsBytesSync(bd.buffer.asUint8List());
    }
  });
}

void main() {
  setUpAll(loadBundledFonts);

  test('editorial typography uses Newsreader with opsz and RTL safety', () {
    const day = BistreThemeData.warmSepia;
    final display = BistreTypography.editorialDisplay(day.inkPrimary);
    final title = BistreTypography.editorialTitle(
      day.inkPrimary,
      sizeOverride: 22,
    );
    expect(display.fontFamily, BistreTypography.fontEditorial);
    expect(title.fontFamily, BistreTypography.fontEditorial);
    expect(
      display.fontVariations?.any((v) => v.axis == 'opsz'),
      isTrue,
      reason: 'Newsreader display must bind optical size axis',
    );
    expect(
      title.fontFamilyFallback,
      contains('Inter'),
      reason: 'Editorial fallback must preserve Inter before Arabic/Math',
    );

    final arabicDisplay = BistreTypography.editorialDisplay(
      day.inkPrimary,
      isRtl: true,
    );
    expect(arabicDisplay.letterSpacing, 0.0);
    expect(arabicDisplay.fontFamilyFallback, contains('BistreArabicFallback'));
  });

  testWidgets(
    'user note is borderless at rest and bordered in High Contrast; assistant turn has no bottom divider',
    (tester) async {
      final l10n = loadDiskCatalogs();
      const userNode = EngineNode(
        id: 'u1',
        threadId: 't1',
        role: 'user',
        content: 'Summarize the archival design tokens for Slice 1.',
        createdAtMs: 1735700000000,
      );
      const assistantNode = EngineNode(
        id: 'a1',
        threadId: 't1',
        parentId: 'u1',
        role: 'assistant',
        content: '## Tonal Paper\n\nCotton paper rests beneath warm ink.',
        createdAtMs: 1735700005000,
      );

      await tester.pumpWidget(
        _wrap(
          l10n: l10n,
          theme: BistreThemeData.warmSepia,
          child: SingleChildScrollView(
            child: Column(
              children: [_buildPassage(userNode), _buildPassage(assistantNode)],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Assistant turn must not render a full-width FolioDivider even when showBottomDivider is true.
      expect(find.byType(FolioDivider), findsNothing);

      // Standard user note uses tonal fill with no outer border.
      final standardDecorations = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((w) => w.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.borderRadius == BistreRadius.surface)
          .toList();
      expect(standardDecorations, isNotEmpty);
      expect(
        standardDecorations.every((d) => d.border == null),
        isTrue,
        reason: 'Standard user notes must remain borderless',
      );

      // High Contrast (reducedEffects) restores explicit borderControl framing.
      final hcTheme = BistreThemeData.warmSepia.copyWith(reducedEffects: true);
      await tester.pumpWidget(
        _wrap(
          l10n: l10n,
          theme: hcTheme,
          child: SingleChildScrollView(child: _buildPassage(userNode)),
        ),
      );
      await tester.pumpAndSettle();

      final hcDecorations = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((w) => w.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.borderRadius == BistreRadius.surface)
          .toList();
      expect(hcDecorations, isNotEmpty);
      expect(
        hcDecorations.any((d) => d.border != null),
        isTrue,
        reason: 'High Contrast must retain explicit border framing',
      );
    },
  );

  testWidgets(
    'editorial FeedWelcomeDesk exposes assistant, voice, and up to 3 recent folios',
    (tester) async {
      configureTestView(tester, const Size(1100, 760));
      final (ctrl, gw, l10n) = await bootGalleryController(
        seed: false,
        fixtures: (gw) {
          gw.threads.addAll(const <EngineThread>[
            EngineThread(
              id: 't-current',
              workspaceId: 'ws-1',
              mode: 'chat',
              title: '',
              createdAtMs: 1735700009000,
              updatedAtMs: 1735700009000,
            ),
            EngineThread(
              id: 't-recent-1',
              workspaceId: 'ws-1',
              mode: 'chat',
              title: 'Archival Type Specimen',
              createdAtMs: 1735700001000,
              updatedAtMs: 1735700005000,
            ),
            EngineThread(
              id: 't-recent-2',
              workspaceId: 'ws-1',
              mode: 'chat',
              title: 'Rust Engine Streaming Audit',
              createdAtMs: 1735700002000,
              updatedAtMs: 1735700004000,
            ),
            EngineThread(
              id: 't-recent-3',
              workspaceId: 'ws-1',
              mode: 'chat',
              title: 'Vietnamese Diacritic Proof',
              createdAtMs: 1735700003000,
              updatedAtMs: 1735700003000,
            ),
            EngineThread(
              id: 't-recent-4',
              workspaceId: 'ws-1',
              mode: 'chat',
              title: 'Older Archived Folio',
              createdAtMs: 1735700000500,
              updatedAtMs: 1735700001000,
            ),
          ]);
        },
      );
      addTearDown(ctrl.dispose);

      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      final dayKey = GlobalKey();

      await tester.pumpWidget(
        RepaintBoundary(
          key: dayKey,
          child: _wrap(
            l10n: l10n,
            theme: BistreThemeData.warmSepia,
            child: Builder(
              builder: (context) => buildFolioWelcomeDesk(
                context,
                scrollController: scroll,
                controller: ctrl,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('folio_welcome_canvas')), findsOneWidget);
      expect(find.byKey(const Key('welcome_entry_assistant')), findsOneWidget);
      expect(find.byKey(const Key('welcome_entry_voice')), findsOneWidget);
      expect(find.byKey(const Key('welcome_recent_folios')), findsOneWidget);

      // Zero rounded pills on the editorial masthead cover.
      final welcomePills = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byKey(const Key('folio_welcome_canvas')),
              matching: find.byType(DecoratedBox),
            ),
          )
          .map((w) => w.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.borderRadius != null)
          .toList();
      expect(
        welcomePills,
        isEmpty,
        reason: 'Masthead cover must contain zero rounded pills',
      );

      // Top 3 most recently updated threads are shown; 4th is omitted.
      expect(find.text('Archival Type Specimen'), findsOneWidget);
      expect(find.text('Rust Engine Streaming Audit'), findsOneWidget);
      expect(find.text('Vietnamese Diacritic Proof'), findsOneWidget);
      expect(find.text('Older Archived Folio'), findsNothing);

      await _maybeCapture(tester, dayKey, 'after-welcome-desktop-day.png');

      // Also capture Night edition welcome cover when requested.
      final nightKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: nightKey,
          child: _wrap(
            l10n: l10n,
            theme: BistreThemeData.warmDark,
            child: Builder(
              builder: (context) => buildFolioWelcomeDesk(
                context,
                scrollController: scroll,
                controller: ctrl,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeCapture(tester, nightKey, 'after-welcome-desktop-night.png');

      // Capture phone welcome cover in Day edition when requested.
      configureTestView(tester, const Size(390, 844));
      final phoneKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: phoneKey,
          child: _wrap(
            l10n: l10n,
            theme: BistreThemeData.warmSepia,
            child: Builder(
              builder: (context) => buildFolioWelcomeDesk(
                context,
                scrollController: scroll,
                controller: ctrl,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('01'), findsOneWidget);
      expect(find.text('02'), findsOneWidget);
      expect(find.text('03'), findsNWidgets(2));
      await _maybeCapture(tester, phoneKey, 'after-welcome-phone-day.png');

      // Tapping a recent folio resumes it via controller.selectThread.
      await tester.tap(find.text('Archival Type Specimen'));
      await tester.pumpAndSettle();
      expect(ctrl.activeThread?.id, 't-recent-1');
    },
  );

  testWidgets(
    'composer writing ledge, thinking margin rule, and code margin rule are unboxed in standard mode and bordered in High Contrast',
    (tester) async {
      const day = BistreThemeData.warmSepia;
      final hc = day.copyWith(reducedEffects: true);
      final l10n = loadDiskCatalogs();

      await tester.pumpWidget(
        _wrap(
          l10n: l10n,
          theme: day,
          child: Column(
            children: [
              bistreComposerSheet(
                day,
                focused: false,
                reduceMotionOverride: true,
                child: const SizedBox(height: 40, width: 200),
              ),
              buildMarkdownCardFrame(
                day,
                surfaceColor: day.codeBg,
                children: const [SizedBox(height: 40, width: 200)],
              ),
              frameDrawerSurface(
                day,
                const SizedBox(height: 40, width: 200),
                hasTools: false,
                isLiveToolCard: false,
                reduceMotionOverride: true,
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Reasoning drawer uses a thin RTL-aware directional gilt margin rule with no rounded box.
      final thinkingRule = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey<String>('thinking_margin_rule')),
      );
      final thinkingDec = thinkingRule.decoration as BoxDecoration;
      expect(thinkingDec.borderRadius, isNull);
      expect(thinkingDec.border, isA<BorderDirectional>());
      final startSide = (thinkingDec.border! as BorderDirectional).start;
      expect(startSide.color, day.accentBrass);
      expect(startSide.width, lessThanOrEqualTo(2.0));

      // Standard composer uses a top hairline with zero rounded-box border.
      final composerBoxes = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((w) => w.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.color == day.bgCanvas && d.border is Border)
          .toList();
      expect(composerBoxes, isNotEmpty);
      expect(composerBoxes.every((d) => d.borderRadius == null), isTrue);

      await tester.pumpWidget(
        _wrap(
          l10n: l10n,
          theme: hc,
          child: Column(
            children: [
              bistreComposerSheet(
                hc,
                focused: false,
                reduceMotionOverride: true,
                child: const SizedBox(height: 40, width: 200),
              ),
              buildMarkdownCardFrame(
                hc,
                surfaceColor: hc.codeBg,
                children: const [SizedBox(height: 40, width: 200)],
              ),
              frameDrawerSurface(
                hc,
                const SizedBox(height: 40, width: 200),
                hasTools: false,
                isLiveToolCard: false,
                reduceMotionOverride: true,
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final hcBoxes = tester
          .widgetList<DecoratedBox>(find.byType(DecoratedBox))
          .map((w) => w.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.border != null)
          .toList();
      expect(hcBoxes.length, greaterThanOrEqualTo(3));
    },
  );

  testWidgets(
    'full-frame chat shows user note and assistant reply with heading, thought, prose, and code block',
    (tester) async {
      final l10n = loadDiskCatalogs();
      const userNode = EngineNode(
        id: 'u-full-1',
        threadId: 't-full',
        role: 'user',
        content: 'Show the single-writer SQLite WAL actor pattern with a Rust checkpoint snippet.',
        createdAtMs: 1735700000000,
      );
      const assistantNode = EngineNode(
        id: 'a-full-1',
        threadId: 't-full',
        parentId: 'u-full-1',
        role: 'assistant',
        providerMetaJson: '{"reasoning_text":"Keep write serialization on one actor thread while letting readers open short-lived handles.","thinking_duration_ms":2000,"model":"test-pro-model","provider":"Google Gemini"}',
        content:
            '## Clean Single-Writer WAL Pattern\n\n'
            'Isolating writes on one actor thread eliminates write-write `SQLITE_BUSY` while readers run concurrently:\n\n'
            '- **Writer**: One thread owning the `READ_WRITE` handle with `PRAGMA synchronous = NORMAL`.\n'
            '- **Readers**: Short-lived read-only connections dropped immediately so `wal_checkpoint(TRUNCATE)` never stalls.\n\n'
            '```rust\n'
            'pub fn checkpoint_truncate(conn: &Connection) -> Result<i64> {\n'
            '    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))\n'
            '}\n'
            '```',
        createdAtMs: 1735700005000,
      );

      const assistantTurn = EngineRenderTurn(
        steps: [
          EngineRenderStep(
            id: 'think:a-full-1',
            kind: 'thought',
            index: 0,
            text: 'Keep write serialization on one actor thread while letting readers open short-lived handles.',
            durationMs: 2000,
          ),
        ],
        totalDurationMs: 2000,
      );

      Widget buildFullChat(BistreThemeData theme, {required bool compact}) {
        final pad = compact ? 16.0 : 40.0;
        return _wrap(
          l10n: l10n,
          theme: theme,
          child: SingleChildScrollView(
            padding: EdgeInsets.symmetric(horizontal: pad, vertical: 24),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildPassage(userNode),
                    _buildPassage(assistantNode, renderTurn: assistantTurn),
                  ],
                ),
              ),
            ),
          ),
        );
      }

      configureTestView(tester, const Size(1100, 780));
      final dayKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: dayKey,
          child: buildFullChat(BistreThemeData.warmSepia, compact: false),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('single-writer SQLite WAL actor'),
        findsOneWidget,
      );
      expect(find.textContaining('Clean Single-Writer WAL'), findsOneWidget);
      await _maybeCapture(tester, dayKey, 'after-chat-full-desktop-day.png');

      final nightKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: nightKey,
          child: buildFullChat(BistreThemeData.warmDark, compact: false),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeCapture(
        tester,
        nightKey,
        'after-chat-full-desktop-night.png',
      );

      configureTestView(tester, const Size(390, 844));
      final phoneKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: phoneKey,
          child: buildFullChat(BistreThemeData.warmSepia, compact: true),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeCapture(tester, phoneKey, 'after-chat-full-phone-day.png');
    },
  );

  testWidgets(
    'ReadingColumn uses asymmetric editorial margins on desktop and mirrors in RTL',
    (tester) async {
      final l10n = loadDiskCatalogs();
      configureTestView(tester, const Size(1440, 900));
      const marker = ValueKey<String>('asymmetric_reading_probe');

      await tester.pumpWidget(
        _wrap(
          l10n: l10n,
          theme: BistreThemeData.warmSepia,
          child: const ReadingColumn(child: SizedBox(key: marker, height: 40)),
        ),
      );
      await tester.pumpAndSettle();
      final ltrRect = tester.getRect(find.byKey(marker));
      final ltrStartMargin = ltrRect.left;
      final ltrEndMargin = 1440.0 - ltrRect.right;
      expect(ltrRect.width, lessThanOrEqualTo(720.0));
      expect(
        ltrEndMargin,
        greaterThan(ltrStartMargin + 40.0),
        reason: 'Desktop LTR reading column must bias toward start margin',
      );

      await tester.pumpWidget(
        _wrap(
          l10n: l10n,
          theme: BistreThemeData.warmSepia,
          direction: TextDirection.rtl,
          child: const ReadingColumn(child: SizedBox(key: marker, height: 40)),
        ),
      );
      await tester.pumpAndSettle();
      final rtlRect = tester.getRect(find.byKey(marker));
      final rtlStartMargin = 1440.0 - rtlRect.right;
      final rtlEndMargin = rtlRect.left;
      expect(
        rtlEndMargin,
        greaterThan(rtlStartMargin + 40.0),
        reason: 'Desktop RTL reading column must mirror asymmetric bias',
      );
    },
  );

  testWidgets(
    'CodeBlockSurface uses thin directional vermilion margin rule in standard mode',
    (tester) async {
      final l10n = loadDiskCatalogs();
      const day = BistreThemeData.warmSepia;

      await tester.pumpWidget(
        _wrap(
          l10n: l10n,
          theme: day,
          child: CodeBlockSurface(
            code: 'fn main() {}',
            language: 'rust',
            onCopy: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final ruleBox = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey<String>('code_block_margin_rule')),
      );
      final dec = ruleBox.decoration as BoxDecoration;
      expect(dec.borderRadius, isNull);
      expect(dec.border, isA<BorderDirectional>());
      final side = (dec.border! as BorderDirectional).start;
      expect(side.color, day.accentWax);
      expect(side.width, lessThanOrEqualTo(2.5));
    },
  );

  testWidgets(
    'phone shell anchors navigation in bottom thumb bar with no top titlebar band',
    (tester) async {
      configureTestView(tester, const Size(390, 844));
      final (ctrl, _, l10n) = await bootGalleryController();
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('shell.titlebar_band')),
        findsNothing,
      );
      final thumbBarFinder = find.byKey(
        const ValueKey<String>('shell.mobile_thumb_bar'),
      );
      expect(thumbBarFinder, findsOneWidget);
      final barRect = tester.getRect(thumbBarFinder);
      expect(
        barRect.bottom,
        greaterThanOrEqualTo(800.0),
        reason: 'Mobile thumb bar must anchor at the bottom of the phone frame',
      );
      expect(
        barRect.height,
        greaterThanOrEqualTo(44.0),
        reason: 'Mobile thumb bar must maintain >= 44 dp tap targets',
      );
    },
  );
}
