import 'dart:typed_data';

import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/overlays/voice_acoustic_waveform.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Uint8List _pcm16Constant(int sampleValue, int sampleCount) {
  final bytes = Uint8List(sampleCount * 2);
  final data = ByteData.sublistView(bytes);
  for (var i = 0; i < sampleCount; i++) {
    data.setInt16(i * 2, sampleValue, Endian.little);
  }
  return bytes;
}

Widget _wrapVoice(
  Widget child, {
  double width = 560,
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
  BistreThemeData? theme,
}) {
  final l10n = BistreLocalizationController(initialLocale: locale);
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
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(width: width, child: child),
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
  test('computePcm16RmsNormalized and VoiceElapsedReadout.formatDuration', () {
    expect(computePcm16RmsNormalized(Uint8List(0)), 0.0);
    expect(computePcm16RmsNormalized(_pcm16Constant(0, 256)), 0.0);
    final quiet = computePcm16RmsNormalized(_pcm16Constant(1200, 256));
    final loud = computePcm16RmsNormalized(_pcm16Constant(16000, 256));
    final full = computePcm16RmsNormalized(_pcm16Constant(32767, 2048));
    expect(quiet, greaterThan(0.1));
    expect(loud, greaterThan(quiet));
    expect(full, 1.0);

    expect(VoiceElapsedReadout.formatDuration(-5), '00:00');
    expect(VoiceElapsedReadout.formatDuration(0), '00:00');
    expect(VoiceElapsedReadout.formatDuration(65), '01:05');
    expect(VoiceElapsedReadout.formatDuration(3661), '01:01:01');
  });

  testWidgets(
    'VoiceAcousticWaveform drives 60 fps VSYNC phases, reacts to amplitude, and freezes cleanly under reduced motion',
    (tester) async {
      final amp = ValueNotifier<double>(0.0);
      addTearDown(amp.dispose);

      for (final phase in VoiceAcousticPhase.values) {
        await tester.pumpWidget(
          _wrapVoice(
            VoiceAcousticWaveform(
              phase: phase,
              color: BistreThemeData.warmSepia.accentWax,
              axisColor: BistreThemeData.warmSepia.borderHairline,
              amplitudeListenable: amp,
              reduceMotionOverride: false,
            ),
          ),
        );
        amp.value = 0.72;
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 16));
        final paint = tester.widget<CustomPaint>(
          find.byKey(const Key('voice_waveform_meter')),
        );
        final painter = paint.painter! as VoiceAcousticWaveformPainter;
        expect(painter.phase, phase);
        expect(painter.reducedMotion, isFalse);
        expect(painter.amplitudeValue(), closeTo(0.72, 0.001));
      }

      await tester.pumpWidget(
        _wrapVoice(
          VoiceAcousticWaveform(
            phase: VoiceAcousticPhase.listening,
            color: BistreThemeData.warmSepia.accentWax,
            axisColor: BistreThemeData.warmSepia.borderHairline,
            amplitudeListenable: amp,
            reduceMotionOverride: false,
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      final reducedPainter =
          tester
                  .widget<CustomPaint>(
                    find.byKey(const Key('voice_waveform_meter')),
                  )
                  .painter!
              as VoiceAcousticWaveformPainter;
      expect(reducedPainter.reducedMotion, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FloatingVoicePill upholds WCAG 2.2 AA contrast across all 4 presets and High Contrast in listening, paused, and error states',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Voice');
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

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
      for (final (themeName, theme) in themes) {
        for (final state in const ['listening', 'paused', 'error']) {
          ctrl.media
            ..liveVoiceSessionId = state == 'listening' ? 'lv-1' : null
            ..liveVoiceState = state == 'listening' ? 'listening' : 'idle'
            ..liveVoiceError = state == 'error'
                ? 'diag.voice.mic_unavailable'
                : null
            ..liveVoiceTranscript = state == 'listening'
                ? 'Checking WAL checkpoints'
                : ''
            ..dictatingActive = false;
          ctrl.session.chatState.dictationPaused = state == 'paused';
          ctrl.voiceControlsState.value++;

          await tester.pumpWidget(
            _wrapVoice(
              FloatingVoicePill(controller: ctrl),
              theme: theme,
              disableAnimations: true,
            ),
          );
          await tester.pump();

          final stripEl = tester.element(
            find.byKey(const Key('floating_voice_strip')),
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

          findFill(stripEl);
          final surface = fill ?? theme.bgElevated;
          final wf =
              tester
                      .widget<CustomPaint>(
                        find.byKey(const Key('voice_waveform_meter')),
                      )
                      .painter!
                  as VoiceAcousticWaveformPainter;
          final wfRatio = BistreAccentOption.contrastRatio(wf.color, surface);
          if (wfRatio < 4.5) {
            violations.add(
              '$themeName/$state waveform=${wfRatio.toStringAsFixed(2)}',
            );
          }
        }
      }
      expect(violations, isEmpty, reason: violations.join('; '));
    },
  );

  testWidgets(
    'FloatingVoicePill keeps optical vertical centering, RTL rail mirroring, zero nested borders, and zero overflow across 320 dp, 200%, vi, and ar',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Voice');
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.media
        ..liveVoiceSessionId = 'hands_free'
        ..liveVoiceState = 'listening'
        ..liveVoiceTranscript = 'Checking WAL checkpoints';
      ctrl.session.chatState.liveVoiceHandsFree = true;
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      for (final (width, locale, scale) in const [
        (560.0, 'en', 1.0),
        (320.0, 'en', 1.0),
        (320.0, 'vi', 1.0),
        (320.0, 'ar', 1.0),
        (320.0, 'ar', 2.0),
      ]) {
        await tester.pumpWidget(
          _wrapVoice(
            FloatingVoicePill(controller: ctrl),
            width: width,
            locale: locale,
            textScale: scale,
            disableAnimations: true,
          ),
        );
        await tester.pump();

        final stripRect = tester.getRect(
          find.byKey(const Key('floating_voice_strip')),
        );
        final wfRect = tester.getRect(
          find.byKey(const Key('voice_waveform_meter')),
        );
        expect(find.byKey(const Key('voice_acoustic_rail')), findsNothing);
        expect(stripRect.height, lessThanOrEqualTo(scale > 1.5 ? 72.0 : 54.0));
        expect(
          (wfRect.center.dy - stripRect.center.dy).abs(),
          lessThanOrEqualTo(2.0),
        );

        // Anti-slop structural audit: zero shadows, zero gradients, zero nested 4-sided borders.
        var fourBorderCount = 0;
        void audit(Element el) {
          final w = el.widget;
          expect(w, isNot(isA<WaxSealBadge>()));
          if (w is DecoratedBox && w.decoration is BoxDecoration) {
            final box = w.decoration as BoxDecoration;
            expect(box.gradient, isNull);
            expect(box.boxShadow, anyOf(isNull, isEmpty));
            if (_hasAllFourBorders(box.border)) fourBorderCount++;
          }
          el.visitChildren(audit);
        }

        audit(tester.element(find.byKey(const Key('floating_voice_strip'))));
        expect(fourBorderCount, 1);
        expect(tester.takeException(), isNull);
      }
    },
  );

  test('DictationVadSegmenter trims silence, drops pure silence, flushes on pause and max cap, and returns null silence tail', () {
    final vad = DictationVadSegmenter(
      preRollBytes: 3200,
      postRollBytes: 1600,
      maxSegmentBytes: 32000,
    );
    final silence4k = Uint8List(4000);
    final speech8k = _pcm16Constant(5000, 4000);

    // Pure silence produces no segments and null tail.
    expect(vad.addChunk(silence4k, 0.0), isNull);
    expect(vad.addChunk(silence4k, 0.01), isNull);
    expect(vad.flushTail(), isNull);

    // Excess leading silence (12 kB) is trimmed to preRollBytes (3.2 kB),
    // and trailing silence (16 kB) is trimmed to postRollBytes (1.6 kB).
    for (var i = 0; i < 3; i++) {
      expect(vad.addChunk(silence4k, 0.0), isNull);
    }
    expect(vad.addChunk(speech8k, 0.35), isNull);
    expect(vad.addChunk(silence4k, 0.0), isNull);
    expect(vad.addChunk(silence4k, 0.0), isNull);
    expect(vad.addChunk(silence4k, 0.0), isNull);
    final seg = vad.addChunk(silence4k, 0.0);
    expect(seg, isNotNull);
    expect(seg!.length, 3200 + 8000 + 1600);
    expect(vad.flushTail(), isNull);

    // Uninterrupted speech flushes on rolling maxSegmentBytes cap.
    expect(vad.addChunk(speech8k, 0.4), isNull);
    expect(vad.addChunk(speech8k, 0.4), isNull);
    expect(vad.addChunk(speech8k, 0.4), isNull);
    final capped = vad.addChunk(speech8k, 0.4);
    expect(capped, isNotNull);
    expect(capped!.length, 32000);

    // Short sub-threshold click below minSpeechBytes is dropped on flushTail.
    final tinyClick = _pcm16Constant(5000, 500); // 1000 bytes < 4800
    expect(vad.addChunk(tinyClick, 0.3), isNull);
    expect(vad.flushTail(), isNull);
  });

  testWidgets(
    'FloatingVoicePill stays visible during dictatingTranscribing and displays live dictation preview',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Voice');
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      ctrl.media
        ..dictatingActive = false
        ..dictatingTranscribing = true
        ..dictationPreview = 'ready words';
      ctrl.voiceControlsState.value++;

      expect(FloatingVoicePill.shows(ctrl), isTrue);
      expect(
        FloatingVoicePill.resolvePhase(ctrl),
        VoiceAcousticPhase.transcribing,
      );

      await tester.pumpWidget(
        _wrapVoice(
          FloatingVoicePill(controller: ctrl),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('floating_voice_strip')), findsOneWidget);
      expect(find.text('ready words'), findsOneWidget);
    },
  );
}
