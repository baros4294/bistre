import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/markdown/markdown_cards.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart' show bidiIsolateLtr;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void registerReadingPrimitivesTests() {
  const dayTheme = BistreThemeData.warmSepia;

  test('FolioController.codeWrapFor scales auto threshold by textScale and honors overrides', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.bootstrap('memory');

    expect(ctrl.codeWrapFor(1024, textScale: 2.0), isTrue);
    expect(ctrl.codeWrapFor(1024), isFalse);
    await ctrl.setCodeWrapMode('off');
    expect(ctrl.codeWrapFor(1024, textScale: 2.0), isFalse);
    await ctrl.setCodeWrapMode('on');
    expect(ctrl.codeWrapFor(1024), isTrue);
  });

  testWidgets(
    'ScrollEdgeFade scales fade width with textScale and FocusableHorizontalScroller shows resting thumb',
    (tester) async {
      Widget buildScene({
        required double contentWidth,
        required double scale,
      }) => MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: SizedBox(
          width: 240,
          height: 80,
          child: FocusableHorizontalScroller(
            fadeColor: dayTheme.bgSurface,
            child: SizedBox(width: contentWidth, height: 40),
          ),
        ),
      );

      await pumpThemed(
        tester,
        buildScene(contentWidth: 600, scale: 2.0),
        size: const Size(320, 120),
        withOverlay: false,
        settle: true,
      );
      final overflowBar = tester.widget<RawScrollbar>(
        find.byType(RawScrollbar),
      );
      expect(overflowBar.thumbVisibility, isTrue);
      final fade2x = tester.widget<PositionedDirectional>(
        find.descendant(
          of: find.byType(ScrollEdgeFade),
          matching: find.byType(PositionedDirectional),
        ),
      );
      expect(fade2x.width, closeTo(44.0, 0.01));

      await pumpThemed(
        tester,
        buildScene(contentWidth: 600, scale: 3.0),
        size: const Size(320, 120),
        withOverlay: false,
        settle: true,
      );
      final fade3x = tester.widget<PositionedDirectional>(
        find.descendant(
          of: find.byType(ScrollEdgeFade),
          matching: find.byType(PositionedDirectional),
        ),
      );
      expect(fade3x.width, closeTo(48.0, 0.01));

      await pumpThemed(
        tester,
        buildScene(contentWidth: 120, scale: 1.0),
        size: const Size(320, 120),
        withOverlay: false,
        settle: true,
      );
      final fitBar = tester.widget<RawScrollbar>(find.byType(RawScrollbar));
      expect(fitBar.thumbVisibility, isFalse);
    },
  );

  testWidgets(
    'MdCodeSpan renders short tokens as baseline RTL-isolated pills with highlights and wraps long code',
    (tester) async {
      const longToken =
          'instruct-long-context-preview-experimental-build-7f3a9c';
      await pumpThemed(
        tester,
        Directionality(
          textDirection: TextDirection.rtl,
          child: SearchHighlightScope(
            cursor: SearchHighlightCursor(
              const SearchHighlightSpec(query: '2', focusedOccurrenceIndex: 0),
            ),
            child: InlineRichText(
              text: 'Use `< 2 / 2 >` and `$longToken` now.',
              baseStyle: BistreTypography.bodyProse(dayTheme.inkPrimary),
            ),
          ),
        ),
        size: const Size(400, 200),
        withOverlay: false,
        settle: true,
      );

      final outer = tester.widget<Text>(
        find
            .descendant(
              of: find.byType(InlineRichText),
              matching: find.byWidgetPredicate(
                (w) => w is Text && w.textSpan != null,
              ),
            )
            .first,
      );
      final root = outer.textSpan! as TextSpan;
      final pill = root.children!.whereType<WidgetSpan>().single;
      expect(pill.alignment, PlaceholderAlignment.baseline);
      expect(pill.baseline, TextBaseline.alphabetic);

      final pillBox = tester.widget<DecoratedBox>(
        find.descendant(
          of: find.byType(InlineRichText),
          matching: find.byType(DecoratedBox),
        ),
      );
      expect(
        (pillBox.decoration as BoxDecoration).borderRadius,
        BistreRadius.tiny,
      );

      final pillText = tester.widget<Text>(
        find.descendant(
          of: find.byType(DecoratedBox),
          matching: find.byType(Text),
        ),
      );
      expect(pillText.textDirection, TextDirection.ltr);
      expect(pillText.textScaler, TextScaler.noScaling);
      final pillChildren = (pillText.textSpan! as TextSpan).children!;
      expect(
        pillChildren.map((s) => (s as TextSpan).text).join(),
        bidiIsolateLtr('< 2 / 2 >'),
      );
      expect(
        pillChildren.any(
          (s) =>
              s is TextSpan &&
              s.text == '2' &&
              s.style?.backgroundColor == dayTheme.accentWax,
        ),
        isTrue,
      );

      final longSpan = root.children!.whereType<TextSpan>().firstWhere(
        (s) => (s.text ?? '').contains(longToken),
      );
      expect(longSpan.style?.height, closeTo(1.18, 0.01));
      expect(longSpan.style?.backgroundColor?.a, closeTo(0.65, 0.02));
    },
  );

  testWidgets(
    'SentPictureThumb shows fallback when missing, placeholder while loading, and image when decoded',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('bistre_thumb_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final missingPath = '${tmp.path}/absent.png';

      await pumpThemed(
        tester,
        SentPictureThumb(path: '', name: 'empty.png', onOpen: () {}),
        withOverlay: false,
      );
      expect(find.byType(Image), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w is BistreIcon && w.icon == BistreUiIcon.eyeOff,
        ),
        findsOneWidget,
      );

      await pumpThemed(
        tester,
        SentPictureThumb(path: missingPath, name: 'absent.png', onOpen: () {}),
        withOverlay: false,
      );
      await tester.runAsync(() => FileStat.stat(missingPath));
      await tester.pump();
      await tester.pump();
      expect(find.byType(Image), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w is BistreIcon && w.icon == BistreUiIcon.eyeOff,
        ),
        findsOneWidget,
      );

      final validFile = File('${tmp.path}/ok.png')
        ..writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
          ),
        );

      await pumpThemed(
        tester,
        SentPictureThumb(path: validFile.path, name: 'ok.png', onOpen: () {}),
        withOverlay: false,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is BistreIcon && w.icon == BistreUiIcon.eye,
        ),
        findsOneWidget,
      );
      final thumbCtx = tester.element(find.byType(SentPictureThumb));
      await tester.runAsync(() async {
        await FileStat.stat(validFile.path);
        await precacheImage(
          ResizeImage(
            FileImage(validFile),
            width: kSentThumbDecodePx,
            height: kSentThumbDecodePx,
            policy: ResizeImagePolicy.fit,
          ),
          thumbCtx,
        );
      });
      await tester.pump();
      await tester.pump();
      expect(find.byType(RawImage), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is BistreIcon && w.icon == BistreUiIcon.eyeOff,
        ),
        findsNothing,
      );
    },
  );
}
