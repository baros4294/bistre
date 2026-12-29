import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/audio/audio_playback_card.dart';
import 'package:bistre_app/features/chat/audio/audio_waveform_scrubber.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/overlays/voice_acoustic_waveform.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart' show loadBundledFonts;
import 'support/shell_harness.dart' show RecordingStubGateway;

Widget _wrapHost(
  Widget child, {
  BistreThemeData theme = BistreThemeData.warmSepia,
  String locale = 'en',
  double width = 560,
  double height = 780,
  double textScale = 1.0,
  bool disableAnimations = false,
}) {
  final l10n = BistreLocalizationController(initialLocale: locale);
  final dir = locale == 'ar' ? TextDirection.rtl : TextDirection.ltr;
  return MediaQuery(
    data: MediaQueryData(
      size: Size(width, height),
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
    ),
    child: Directionality(
      textDirection: dir,
      child: BistreTheme(
        data: theme,
        child: BistreLocalizations(
          controller: l10n,
          child: Overlay(
            key: UniqueKey(),
            initialEntries: [
              OverlayEntry(
                builder: (_) => ColoredBox(
                  color: theme.bgCanvas,
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: SizedBox(width: width, child: child),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

FolioController _makeController() => FolioController(
  gateway: RecordingStubGateway(),
  defaultThreadTitle: 'New chat',
);

void _expectAlignedCenters(WidgetTester tester, List<Finder> finders) {
  final rects = [for (final f in finders) tester.getRect(f)];
  final baseY = rects.first.center.dy;
  for (var i = 1; i < rects.length; i++) {
    expect(
      (rects[i].center.dy - baseY).abs(),
      lessThanOrEqualTo(1.5),
      reason: 'Sibling #$i centerY=${rects[i].center.dy} vs baseY=$baseY',
    );
  }
}

void main() {
  setUpAll(loadBundledFonts);

  test(
    'audio_waveform_geometry pure-core metrics, formatting, and seek stepping',
    () {
      expect(formatAudioTimecode(Duration.zero), '00:00');
      expect(formatAudioTimecode(const Duration(seconds: 92)), '01:32');
      expect(formatAudioTimecode(const Duration(seconds: 3661)), '1:01:01');
      expect(formatPlaybackSpeed(0.75), '0.75x');
      expect(formatPlaybackSpeed(1.0), '1.0x');
      expect(formatPlaybackSpeed(1.5), '1.5x');

      final bars = deriveAudioWaveformBars('sprint_notes.wav', count: 36);
      expect(bars.length, 36);
      expect(bars.every((v) => v >= 0.18 && v <= 1.0), isTrue);
      expect(
        audioProgressFraction(
          const Duration(seconds: 25),
          const Duration(seconds: 100),
        ),
        closeTo(0.25, 0.0001),
      );
      expect(
        audioDurationForFraction(0.5, const Duration(seconds: 80)),
        const Duration(seconds: 40),
      );
      expect(
        stepAudioPosition(
          const Duration(seconds: 10),
          const Duration(seconds: 60),
          1,
        ),
        const Duration(seconds: 15),
      );
      expect(
        stepAudioPosition(
          const Duration(seconds: 10),
          const Duration(seconds: 60),
          -1,
          fine: true,
        ),
        const Duration(seconds: 9),
      );

      final m = computeAudioWaveformMetrics(
        width: 240,
        height: 32,
        sourceBarCount: 44,
        progress: 0.5,
        emphasis: 1.0,
        hoverFraction: 0.75,
      );
      expect(m.midY, 16.0);
      expect(m.barCount, inInclusiveRange(16, 44));
      expect(m.playheadX, closeTo(120.0, 0.5));
      expect(m.hoverX, closeTo(180.0, 0.5));
      expect(m.needleWidth, closeTo(2.0, 0.01));
    },
  );

  testWidgets(
    'AudioPlaybackCard maintains <= 1.5 dp vertical center alignment and zero trailing gap',
    (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          AudioPlaybackCard(
            title: 'architecture_briefing.wav',
            duration: const Duration(seconds: 120),
            initialPosition: const Duration(seconds: 30),
            initialState: AudioPlaybackState.paused,
            sizeBytes: 184320,
            transcript: 'Verified waveform alignment across rows.',
            onOpenViewer: () {},
          ),
        ),
      );
      await tester.pump();

      _expectAlignedCenters(tester, [
        find.text('architecture_briefing.wav'),
        find.byKey(const Key('audio_playback_state_label')),
        find.byKey(const Key('audio_open_viewer_button')),
      ]);
      _expectAlignedCenters(tester, [
        find.byKey(const Key('audio_play_pause_button')),
        find.byKey(const Key('audio_waveform_scrubber_canvas')),
        find.byKey(const Key('audio_timecode_readout')),
        find.byKey(const Key('audio_speed_dropdown')),
      ]);
      _expectAlignedCenters(tester, [
        find.byKey(const Key('audio_transcript_toggle')),
        find.byKey(const Key('audio_transcript_copy_button')),
      ]);

      final cardRect = tester.getRect(
        find.byKey(const Key('audio_playback_card')),
      );
      final speedRect = tester.getRect(
        find.byKey(const Key('audio_speed_dropdown')),
      );
      final copyRect = tester.getRect(
        find.byKey(const Key('audio_transcript_copy_button')),
      );
      expect(cardRect.right - speedRect.right, lessThanOrEqualTo(16.0));
      expect(cardRect.right - copyRect.right, lessThanOrEqualTo(16.0));
    },
  );

  testWidgets(
    'AudioPlaybackCard covers interactive, buffering, and error states with critical-only red and WCAG contrast',
    (tester) async {
      var plays = 0;
      var retries = 0;
      const errMsg =
          'Audio playback failed: Codec unavailable. Re-encode as WAV.';
      final themes = [
        BistreThemeData.warmSepia,
        BistreThemeData.resolve(isDark: true),
      ];

      for (final theme in themes) {
        for (final st in AudioPlaybackState.values) {
          await tester.pumpWidget(
            _wrapHost(
              AudioPlaybackCard(
                title: 'voice_memo.wav',
                initialState: st,
                errorDetail: st == AudioPlaybackState.error ? errMsg : null,
                onPlay: () => plays++,
                onRetry: st == AudioPlaybackState.error
                    ? () => retries++
                    : null,
              ),
              theme: theme,
            ),
          );
          await tester.pump();

          final painter =
              tester
                      .widget<CustomPaint>(
                        find.byKey(const Key('audio_waveform_scrubber_canvas')),
                      )
                      .painter!
                  as AudioWaveformScrubberPainter;
          final surface = theme.recessedSurfaceOn(
            theme.bgCanvas,
            lightDepth: 0.04,
          );
          expect(
            BistreAccentOption.contrastRatio(painter.playedColor, surface),
            greaterThanOrEqualTo(4.5),
          );
          if (st != AudioPlaybackState.error) {
            expect(painter.playedColor, isNot(equals(theme.statusErr)));
          }
        }
      }

      await tester.pumpWidget(
        _wrapHost(
          AudioPlaybackCard(
            title: 'stream_buffer.wav',
            initialState: AudioPlaybackState.buffering,
            onPlay: () => plays++,
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('audio_play_pause_button')));
      await tester.pump();
      expect(plays, 0);

      await tester.pumpWidget(
        _wrapHost(
          AudioPlaybackCard(
            title: 'broken_clip.wav',
            initialState: AudioPlaybackState.error,
            errorDetail: errMsg,
            onRetry: () => retries++,
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const Key('audio_playback_error_detail')),
        findsOneWidget,
      );
      expect(find.text(errMsg), findsOneWidget);
      await tester.tap(find.byKey(const Key('audio_playback_retry_button')));
      await tester.pump();
      expect(retries, 1);
    },
  );

  testWidgets(
    'AudioPlaybackCard live ticks update timecode via narrow listenable without rebuilding parent',
    (tester) async {
      var parentBuilds = 0;
      await tester.pumpWidget(
        _wrapHost(
          Builder(
            builder: (_) {
              parentBuilds++;
              return const AudioPlaybackCard(
                title: 'tick_isolation.wav',
                duration: Duration(seconds: 60),
                initialState: AudioPlaybackState.playing,
              );
            },
          ),
        ),
      );
      await tester.pump();
      expect(parentBuilds, 1);
      expect(find.text('00:00 / 01:00'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 600));
      expect(parentBuilds, 1);
      expect(find.text('00:01 / 01:00'), findsOneWidget);
    },
  );

  testWidgets(
    'FloatingVoicePill aligns sibling controls (<= 1.5 dp) across dictation, live voice, and error states',
    (tester) async {
      final ctrl = _makeController();
      addTearDown(ctrl.dispose);

      ctrl.media.dictatingActive = true;
      ctrl.voiceControlsState.value++;
      await tester.pumpWidget(_wrapHost(FloatingVoicePill(controller: ctrl)));
      await tester.pump();

      final stripRect = tester.getRect(
        find.byKey(const Key('floating_voice_strip')),
      );
      final commitRect = tester.getRect(
        find.byKey(const Key('voice_pill_commit_dictation')),
      );
      expect(stripRect.right - commitRect.right, lessThanOrEqualTo(16.0));
      _expectAlignedCenters(tester, [
        find.byType(VoiceAcousticWaveform),
        find.byKey(const Key('voice_elapsed_timer')),
        find.byKey(const Key('voice_pill_cancel_dictation')),
        find.byKey(const Key('voice_pill_commit_dictation')),
      ]);
      final wf = tester.widget<VoiceAcousticWaveform>(
        find.byType(VoiceAcousticWaveform),
      );
      expect(wf.color, isNot(equals(BistreThemeData.warmSepia.statusErr)));

      ctrl.media
        ..dictatingActive = false
        ..liveVoiceSessionId = 'lv-align'
        ..liveVoiceState = 'listening'
        ..liveVoiceTranscript = 'Testing live voice bar'
        ..liveVoiceTranscriptIsUser = true;
      ctrl.voiceControlsState.value++;
      await tester.pump();
      _expectAlignedCenters(tester, [
        find.byType(VoiceAcousticWaveform),
        find.byKey(const Key('voice_elapsed_timer')),
        find.byKey(const Key('voice_pill_copy_transcript')),
        find.byKey(const Key('voice_pill_end_live')),
      ]);

      for (final err in const [
        'Microphone access denied: OS permission blocked. Enable mic in System Settings.',
        'Audio input lost: USB microphone unplugged. Reconnect device and retry.',
      ]) {
        ctrl.media
          ..liveVoiceSessionId = null
          ..liveVoiceState = 'error'
          ..liveVoiceError = err;
        ctrl.voiceControlsState.value++;
        await tester.pump();
        expect(find.text(err), findsOneWidget);
        _expectAlignedCenters(tester, [
          find.byType(VoiceAcousticWaveform),
          find.byKey(const Key('voice_pill_end_live')),
        ]);
      }
    },
  );

  testWidgets(
    'AudioPlaybackCard and FloatingVoicePill hold zero overflow across desktop, mobile, 200% text scale, and Arabic RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final ctrl = _makeController();
      addTearDown(ctrl.dispose);
      ctrl.media
        ..liveVoiceSessionId = 'lv-rtl'
        ..liveVoiceState = 'listening'
        ..liveVoiceTranscript = 'Live audio test';
      ctrl.voiceControlsState.value++;

      addTearDown(tester.view.reset);
      for (final (width, height, locale, scale) in const [
        (1280.0, 800.0, 'en', 1.0),
        (360.0, 780.0, 'en', 1.0),
        (320.0, 640.0, 'en', 2.0),
        (420.0, 780.0, 'ar', 1.0),
        (360.0, 780.0, 'ar', 2.0),
      ]) {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = Size(width, height);
        await tester.pumpWidget(
          _wrapHost(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AudioPlaybackCard(
                  title: 'rtl_check_01.wav',
                  duration: Duration(seconds: 75),
                  initialPosition: Duration(seconds: 15),
                  transcript: 'Transcript preview line.',
                  initiallyExpandedTranscript: true,
                ),
                const SizedBox(height: 8),
                FloatingVoicePill(controller: ctrl),
              ],
            ),
            width: width,
            height: height,
            locale: locale,
            textScale: scale,
          ),
        );
        await tester.pump();
        expect(
          tester.takeException(),
          isNull,
          reason: 'Overflow at width=$width locale=$locale scale=$scale',
        );

        final timeDir = tester.widget<Directionality>(
          find
              .ancestor(
                of: find.byKey(const Key('audio_timecode_readout')),
                matching: find.byType(Directionality),
              )
              .first,
        );
        expect(timeDir.textDirection, TextDirection.ltr);

        if (locale == 'ar' && scale == 1.0) {
          final playRect = tester.getRect(
            find.byKey(const Key('audio_play_pause_button')),
          );
          final scrubRect = tester.getRect(
            find.byKey(const Key('audio_waveform_scrubber_canvas')),
          );
          expect(playRect.left, greaterThan(scrubRect.right - 1.0));
        }
      }
    },
  );

  testWidgets(
    'AudioPlaybackCard and FloatingVoicePill snap in 0 ms under disableAnimations',
    (tester) async {
      final ctrl = _makeController();
      addTearDown(ctrl.dispose);
      ctrl.media.dictatingActive = true;
      ctrl.voiceControlsState.value++;

      await tester.pumpWidget(
        _wrapHost(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const AudioPlaybackCard(
                title: 'reduced_motion.wav',
                duration: Duration(seconds: 100),
                initialPosition: Duration(seconds: 40),
                reduceMotionOverride: true,
              ),
              const SizedBox(height: 8),
              FloatingVoicePill(controller: ctrl),
            ],
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump();

      expect(
        tester.widget(find.byKey(const Key('audio_playback_card'))),
        isA<DecoratedBox>(),
      );
      expect(
        tester.widget(find.byKey(const Key('floating_voice_strip'))),
        isA<DecoratedBox>(),
      );
      final painter =
          tester
                  .widget<CustomPaint>(
                    find.byKey(const Key('audio_waveform_scrubber_canvas')),
                  )
                  .painter!
              as AudioWaveformScrubberPainter;
      expect(painter.progressValue(), closeTo(0.4, 0.001));
      expect(tester.takeException(), isNull);
    },
  );
}
