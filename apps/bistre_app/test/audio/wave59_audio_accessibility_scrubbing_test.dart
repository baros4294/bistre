import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/audio/audio_playback_card.dart';
import 'package:bistre_app/features/chat/audio/audio_waveform_scrubber.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/overlays/voice_acoustic_waveform.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Widget _wrapAudio(
  Widget child, {
  double width = 560,
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
  BistreThemeData? theme,
}) {
  final l10n = loadShellCatalogs()..setLocale(locale);
  final dir = locale == 'ar' ? TextDirection.rtl : TextDirection.ltr;
  return MediaQuery(
    data: MediaQueryData(
      size: Size(width, 640),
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
                builder: (_) => Align(
                  alignment: Alignment.topCenter,
                  child: SizedBox(width: width, child: child),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

bool _hasAllFourBorders(BoxBorder? border) {
  bool visible(BorderSide s) =>
      s.style != BorderStyle.none && s.width > 0 && s.color.a > 0;
  if (border is Border) {
    return visible(border.top) &&
        visible(border.bottom) &&
        visible(border.left) &&
        visible(border.right);
  }
  if (border is BorderDirectional) {
    return visible(border.top) &&
        visible(border.bottom) &&
        visible(border.start) &&
        visible(border.end);
  }
  return false;
}

void main() {
  test('formatAudioTimecode, formatPlaybackSpeed, and deriveAudioWaveformBars contracts', () {
    expect(formatAudioTimecode(const Duration(seconds: -5)), '00:00');
    expect(formatAudioTimecode(Duration.zero), '00:00');
    expect(formatAudioTimecode(const Duration(seconds: 65)), '01:05');
    expect(formatAudioTimecode(const Duration(seconds: 3661)), '1:01:01');
    expect(formatPlaybackSpeed(0.75), '0.75x');
    expect(formatPlaybackSpeed(1.0), '1.0x');
    expect(formatPlaybackSpeed(1.25), '1.25x');
    expect(formatPlaybackSpeed(1.5), '1.5x');
    expect(formatPlaybackSpeed(2.0), '2.0x');

    final barsA = deriveAudioWaveformBars('standup.wav', count: 36);
    final barsB = deriveAudioWaveformBars('standup.wav', count: 36);
    expect(barsA, equals(barsB));
    expect(barsA.every((v) => v >= 0.18 && v <= 1.0), isTrue);
  });

  testWidgets(
    'AudioWaveformScrubber VSYNC interpolation, hover preview, drag scrub, and reduced-motion snap',
    (tester) async {
      Duration? sought;
      Duration? hovered;
      await tester.pumpWidget(
        _wrapAudio(
          AudioPlaybackCard(
            title: 'wal_checkpoint_notes.wav',
            duration: const Duration(seconds: 100),
            onSeek: (d) => sought = d,
          ),
        ),
      );
      await tester.pump();

      final scrubber = find.byKey(const Key('audio_waveform_scrubber_canvas'));
      final rect = tester.getRect(scrubber);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: rect.centerLeft);
      await mouse.moveTo(Offset(rect.left + rect.width * 0.5, rect.center.dy));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 64));

      final painter =
          tester.widget<CustomPaint>(scrubber).painter!
              as AudioWaveformScrubberPainter;
      expect(painter.hoverFraction, closeTo(0.5, 0.05));
      expect(find.text('00:50 / 01:40'), findsOneWidget);

      await tester.tapAt(Offset(rect.left + rect.width * 0.4, rect.center.dy));
      await tester.pump(const Duration(milliseconds: 16));
      expect(sought?.inSeconds, closeTo(40, 3));

      await tester.pumpWidget(
        _wrapAudio(
          AudioWaveformScrubber(
            position: const Duration(seconds: 60),
            duration: const Duration(seconds: 100),
            bars: deriveAudioWaveformBars('snap.wav'),
            playedColor: BistreThemeData.warmSepia.accentWax,
            unplayedColor: BistreThemeData.warmSepia.borderHairline,
            axisColor: BistreThemeData.warmSepia.borderHairline,
            playheadColor: BistreThemeData.warmSepia.inkPrimary,
            semanticsLabel: 'Audio timeline',
            onSeek: (d) => hovered = d,
            reduceMotionOverride: true,
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      final snapPainter =
          tester
                  .widget<CustomPaint>(
                    find.byKey(const Key('audio_waveform_scrubber_canvas')),
                  )
                  .painter!
              as AudioWaveformScrubberPainter;
      expect(snapPainter.progressValue(), closeTo(0.6, 0.001));
      expect(hovered, isNull);
    },
  );

  testWidgets(
    'AudioPlaybackCard keyboard Left/Right seek (5s / 1s Shift), Space toggle, and vertical speed selector',
    (tester) async {
      final seeks = <Duration>[];
      double selectedSpeed = 1.0;
      await tester.pumpWidget(
        _wrapAudio(
          AudioPlaybackCard(
            title: 'checkpoint_brief.wav',
            duration: const Duration(seconds: 100),
            initialPosition: const Duration(seconds: 20),
            onSeek: seeks.add,
            onSpeedChanged: (s) => selectedSpeed = s,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('audio_waveform_scrubber_canvas')));
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(seeks.last, const Duration(seconds: 55));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(seeks.last, const Duration(seconds: 54));

      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pump();
      expect(seeks.last, Duration.zero);

      expect(find.byType(BistreDropdown<double>), findsOneWidget);
      await tester.tap(find.byKey(const Key('audio_speed_dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1.5x').last);
      await tester.pumpAndSettle();
      expect(selectedSpeed, 1.5);
    },
  );

  testWidgets(
    'AudioPlaybackCard and FloatingVoicePill transcript copy kinetics and Semantics liveRegion',
    (tester) async {
      String? copiedClipboard;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copiedClipboard = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      const sampleTranscript = 'WAL checkpoint latency dropped below 4 ms.';
      await tester.pumpWidget(
        _wrapAudio(
          const AudioPlaybackCard(
            title: 'voice_memo.wav',
            transcript: sampleTranscript,
            reduceMotionOverride: true,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('audio_transcript_toggle')));
      await tester.pump();
      expect(find.byKey(const Key('audio_transcript_body')), findsOneWidget);

      await tester.tap(find.byKey(const Key('audio_transcript_copy_button')));
      await tester.pump();
      expect(copiedClipboard, sampleTranscript);
      expect(
        find.byKey(const Key('audio_transcript_copied_badge')),
        findsOneWidget,
      );
      expect(find.byType(BistreLiveStatus), findsWidgets);

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Voice');
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.media
        ..liveVoiceSessionId = 'lv-copy'
        ..liveVoiceState = 'listening'
        ..liveVoiceTranscript = 'Live caption copy check';
      ctrl.voiceControlsState.value++;
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await tester.pumpWidget(
        _wrapAudio(
          FloatingVoicePill(controller: ctrl),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('voice_pill_copy_transcript')));
      await tester.pump();
      expect(copiedClipboard, 'Live caption copy check');
      final btn = tester.widget<BistreIconButton>(
        find.byKey(const Key('voice_pill_copy_transcript')),
      );
      expect(btn.icon, BistreUiIcon.check);
    },
  );

  testWidgets(
    'AudioPlaybackCard upholds WCAG 2.2 AA contrast across all 4 presets and High Contrast',
    (tester) async {
      final themes = <(String, BistreThemeData)>[
        for (final preset in BistreThemePreset.presets)
          (preset.id, preset.theme),
        (
          'hc_light',
          BistreThemeData.resolve(isDark: false, highContrast: true),
        ),
        ('hc_dark', BistreThemeData.resolve(isDark: true, highContrast: true)),
      ];

      final violations = <String>[];
      for (final (name, theme) in themes) {
        for (final st in const [
          AudioPlaybackState.playing,
          AudioPlaybackState.paused,
          AudioPlaybackState.transcribing,
          AudioPlaybackState.error,
        ]) {
          await tester.pumpWidget(
            _wrapAudio(
              AudioPlaybackCard(
                title: 'briefing.wav',
                initialState: st,
                transcript: 'Summary ready.',
                reduceMotionOverride: true,
              ),
              theme: theme,
              disableAnimations: true,
            ),
          );
          await tester.pump();
          final cardEl = tester.element(
            find.byKey(const Key('audio_playback_card')),
          );
          Color? fill;
          void findFill(Element el) {
            if (fill != null) return;
            final w = el.widget;
            if (w is DecoratedBox && w.decoration is BoxDecoration) {
              fill = (w.decoration as BoxDecoration).color;
              return;
            }
            el.visitChildren(findFill);
          }

          findFill(cardEl);
          final surface = fill ?? theme.bgElevated;
          final scrubber =
              tester
                      .widget<CustomPaint>(
                        find.byKey(const Key('audio_waveform_scrubber_canvas')),
                      )
                      .painter!
                  as AudioWaveformScrubberPainter;
          final ratio = BistreAccentOption.contrastRatio(
            scrubber.playedColor,
            surface,
          );
          if (ratio < 4.5) {
            violations.add('$name/$st played=${ratio.toStringAsFixed(2)}');
          }
        }
      }
      expect(violations, isEmpty, reason: violations.join('; '));
    },
  );

  testWidgets(
    'AudioPlaybackCard and VoiceElapsedReadout enforce LTR timecodes in Arabic RTL, Vietnamese 200%, 320 dp, and zero nested borders',
    (tester) async {
      for (final (width, locale, scale) in const [
        (560.0, 'en', 1.0),
        (320.0, 'en', 1.0),
        (320.0, 'vi', 2.0),
        (320.0, 'ar', 1.0),
        (320.0, 'ar', 2.0),
      ]) {
        await tester.pumpWidget(
          _wrapAudio(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AudioPlaybackCard(
                  title: 'ghi_am_cuoc_hop_thang_muoi.wav',
                  initialPosition: Duration(seconds: 42),
                  duration: Duration(seconds: 95),
                  transcript: 'Kiểm tra hiệu năng đồng bộ âm thanh và độ trễ hiển thị chữ.',
                  initiallyExpandedTranscript: true,
                  reduceMotionOverride: true,
                ),
                const SizedBox(height: 8),
                VoiceElapsedReadout(
                  running: false,
                  color: BistreThemeData.warmSepia.inkMuted,
                  debugElapsedSeconds: 75,
                ),
              ],
            ),
            width: width,
            locale: locale,
            textScale: scale,
            disableAnimations: true,
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final timecodeEl = tester.element(
          find.byKey(const Key('audio_timecode_readout')),
        );
        expect(Directionality.of(timecodeEl), TextDirection.ltr);
        final elapsedEl = tester.element(
          find.byKey(const Key('voice_elapsed_timer')),
        );
        expect(Directionality.of(elapsedEl), TextDirection.ltr);

        var borderedBoxes = 0;
        for (final w in tester.widgetList<DecoratedBox>(
          find.descendant(
            of: find.byKey(const Key('audio_playback_card')),
            matching: find.byType(DecoratedBox),
          ),
        )) {
          if (w.decoration is BoxDecoration &&
              _hasAllFourBorders((w.decoration as BoxDecoration).border)) {
            borderedBoxes++;
          }
        }
        expect(borderedBoxes, lessThanOrEqualTo(1));
      }
    },
  );
}
