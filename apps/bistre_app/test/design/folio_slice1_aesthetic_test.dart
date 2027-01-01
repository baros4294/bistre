import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/feed_welcome_desk.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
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

PassageItem _buildPassage(EngineNode node) => PassageItem(
  node: node,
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

      // Top 3 most recently updated threads are shown; 4th is omitted.
      expect(find.text('Archival Type Specimen'), findsOneWidget);
      expect(find.text('Rust Engine Streaming Audit'), findsOneWidget);
      expect(find.text('Vietnamese Diacritic Proof'), findsOneWidget);
      expect(find.text('Older Archived Folio'), findsNothing);

      await _maybeCapture(tester, dayKey, 'welcome-desktop-day.png');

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
      await _maybeCapture(tester, nightKey, 'welcome-desktop-night.png');

      // Tapping a recent folio resumes it via controller.selectThread.
      await tester.tap(find.text('Archival Type Specimen'));
      await tester.pumpAndSettle();
      expect(ctrl.activeThread?.id, 't-recent-1');
    },
  );
}
