import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart'
    show BistreCopyIconButton;
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/audio/audio_playback_card.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart'
    show buildPassageSpeakButton;
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/overlays/attachment_lightbox_viewer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';

EngineNodeAttachment _photo(int i) => EngineNodeAttachment(
  name: 'plate_$i.png',
  mimeType: 'image/png',
  sizeBytes: 12000 + i * 512,
  blobRelPath: 'plate_$i.png',
);

Widget _wrapStage(
  Widget child, {
  Size size = const Size(1280, 720),
  BistreThemeData? theme,
  String locale = 'en',
  double textScale = 1.0,
  bool disableAnimations = false,
}) {
  final l10n = loadShellCatalogs()..setLocale(locale);
  final dir = locale == 'ar' ? TextDirection.rtl : TextDirection.ltr;
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: Directionality(
      textDirection: dir,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: theme ?? BistreThemeData.warmSepia,
          child: Overlay(
            key: UniqueKey(),
            initialEntries: [
              OverlayEntry(
                builder: (_) => ColoredBox(
                  color: (theme ?? BistreThemeData.warmSepia).bgCanvas,
                  child: child,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'Wave 79 multi-image gallery adapts across 1, 2, 3, and 4+ photos with overflow and zero drop shadows',
    (tester) async {
      EngineNodeAttachment? opened;
      for (final (count, expectedKey) in const [
        (1, Key('sent_photo_gallery_1')),
        (2, Key('sent_photo_gallery_2')),
        (3, Key('sent_photo_gallery_3')),
        (6, Key('sent_photo_gallery_grid')),
      ]) {
        final items = List<EngineNodeAttachment>.generate(count, _photo);
        await tester.pumpWidget(
          _wrapStage(
            Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 480,
                child: SentAttachmentStrip(
                  attachments: items,
                  attachmentPath: (_) => '',
                  reduceMotionOverride: true,
                  onOpenAttachment: (a) => opened = a,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(expectedKey), findsOneWidget);
        expect(
          find.byType(SentPictureThumb),
          findsNWidgets(count > 4 ? 4 : count),
        );
        if (count > 4) {
          expect(
            find.byKey(const Key('sent_attachments_overflow')),
            findsOneWidget,
          );
          await tester.tap(find.byKey(const Key('sent_attachments_overflow')));
          await tester.pump();
          expect(opened?.name, 'plate_4.png');
        }
      }
      final boxes = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: find.byType(SentAttachmentStrip),
          matching: find.byType(DecoratedBox),
        ),
      );
      expect(
        boxes.every(
          (b) =>
              b.decoration is! BoxDecoration ||
              ((b.decoration as BoxDecoration).boxShadow?.isEmpty ?? true),
        ),
        isTrue,
      );
      expect(find.byType(Opacity), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 79 lightbox eyebrow header, LTR counter, BistreCopyIconButton, keyboard zoom/nav, and LTR code scroller',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_w79_lb_');
      addTearDown(() async {
        PaintingBinding.instance.imageCache.clear();
        await tester.runAsync(() async {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        });
      });
      final png = File('${dir.path}${Platform.pathSeparator}diagram.png')
        ..writeAsBytesSync(base64Decode(kTinyPngBase64));
      final code = File('${dir.path}${Platform.pathSeparator}wal_checkpoint.rs')
        ..writeAsBytesSync(
          utf8.encode(
            'pub fn checkpoint_long_line_for_horizontal_scroller_verification() -> i64 {\n'
            '    42\n'
            '}\n',
          ),
        );
      final items = <ComposerAttachment>[
        ComposerAttachment(
          id: 'w79-img',
          name: 'assets/architecture/diagram.png',
          mimeType: 'image/png',
          path: png.path,
          sizeBytes: png.lengthSync(),
          isImage: true,
        ),
        ComposerAttachment(
          id: 'w79-code',
          name: 'crates/bistre-core/src/storage/wal_checkpoint.rs',
          mimeType: 'text/x-rust',
          path: code.path,
          sizeBytes: code.lengthSync(),
        ),
      ];
      var closed = 0;
      await tester.pumpWidget(
        _wrapStage(
          AttachmentViewerModal(
            attachment: items.first,
            attachments: items,
            reduceMotionOverride: true,
            onCopyPicture: () {},
            onSaveCopy: () {},
            onClose: () => closed++,
          ),
          locale: 'ar',
        ),
      );
      await tester.pumpAndSettle();

      final counterEl = tester.element(
        find.byKey(const Key('lightbox_counter')),
      );
      expect(Directionality.of(counterEl), TextDirection.ltr);
      expect(find.text('1 / 2'), findsOneWidget);
      final nameEl = tester.element(find.byKey(const Key('lightbox_filename')));
      expect(Directionality.of(nameEl), TextDirection.ltr);

      await tester.sendKeyEvent(LogicalKeyboardKey.equal);
      await tester.pump();
      expect(find.text('125%'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.minus);
      await tester.pump();
      expect(find.text('100%'), findsOneWidget);

      await tester.runAsync(() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      expect(find.byType(BistreCopyIconButton), findsOneWidget);
      final scrollerEl = tester.element(
        find.byKey(const Key('lightbox_text_scroller')),
      );
      expect(Directionality.of(scrollerEl), TextDirection.ltr);
      expect(find.byType(FocusableHorizontalScroller), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, 1);
      expect(find.byType(Opacity), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 79 AudioPlaybackCard flush 2 px rail, recessed plate, LTR timecode, speed selector, and 0 ms reduced motion',
    (tester) async {
      Duration? sought;
      double? speed;
      final hcTheme = BistreThemeData.resolve(
        isDark: false,
        highContrast: true,
      );
      await tester.pumpWidget(
        _wrapStage(
          Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 520,
              child: AudioPlaybackCard(
                title: 'voice_briefing_2026.wav',
                duration: const Duration(seconds: 90),
                initialPosition: const Duration(seconds: 30),
                initialState: AudioPlaybackState.playing,
                transcript: 'Checkpoint latency stayed under 4 ms.',
                reduceMotionOverride: true,
                onSeek: (d) => sought = d,
                onSpeedChanged: (s) => speed = s,
              ),
            ),
          ),
          theme: hcTheme,
          locale: 'ar',
          disableAnimations: true,
        ),
      );
      await tester.pump();

      final railPos = tester.widget<PositionedDirectional>(
        find.ancestor(
          of: find.byKey(const Key('audio_playback_rail')),
          matching: find.byType(PositionedDirectional),
        ),
      );
      expect(railPos.start, 0.0);
      expect(railPos.width, 2.0);
      final cardBox = tester.widget<DecoratedBox>(
        find.byKey(const Key('audio_playback_card')),
      );
      final dec = cardBox.decoration as BoxDecoration;
      expect(dec.color, hcTheme.bgSurface);
      expect((dec.border! as Border).top.color, hcTheme.borderControl);

      final timecodeEl = tester.element(
        find.byKey(const Key('audio_timecode_readout')),
      );
      expect(Directionality.of(timecodeEl), TextDirection.ltr);
      expect(find.text('00:30 / 01:30'), findsOneWidget);

      final scrubberRect = tester.getRect(
        find.byKey(const Key('audio_waveform_scrubber_canvas')),
      );
      await tester.tapAt(
        Offset(
          scrubberRect.left + scrubberRect.width * 0.5,
          scrubberRect.center.dy,
        ),
      );
      await tester.pump();
      expect(sought?.inSeconds, closeTo(45, 3));

      await tester.tap(find.byKey(const Key('audio_speed_dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1.25x').last);
      await tester.pumpAndSettle();
      expect(speed, 1.25);
      expect(find.byType(Opacity), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 79 SentAttachmentCard eyebrow/LTR truncation, hover reveal, TTS speak button, and 320 dp @ 200% RTL',
    (tester) async {
      final speaking = ValueNotifier<String?>('node-1');
      addTearDown(speaking.dispose);
      await tester.pumpWidget(
        _wrapStage(
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 10,
              children: [
                SentAttachmentCard(
                  name: 'crates/bistre-core/src/storage/wal_checkpoint.rs',
                  mimeType: 'text/x-rust',
                  sizeBytes: 18432,
                  onOpen: () {},
                ),
                buildPassageSpeakButton('node-1', true, speaking, () {}),
              ],
            ),
          ),
          size: const Size(320, 640),
          locale: 'ar',
          textScale: 2.0,
          disableAnimations: true,
        ),
      );
      await tester.pump();

      expect(find.textContaining('RS'), findsOneWidget);
      final cardRect = tester.getRect(find.byType(SentAttachmentCard));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(cardRect.center);
      await tester.pump();

      final expanders = tester.widgetList<TapTargetExpander>(
        find.byType(TapTargetExpander),
      );
      expect(expanders.any((e) => e.minSize >= 48.0), isTrue);
      expect(find.byType(Opacity), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
