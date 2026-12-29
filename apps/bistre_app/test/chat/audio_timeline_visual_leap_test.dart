import 'package:bistre_app/bridge/bistre_engine.dart'
    show EngineGroundingSource;
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/audio/audio_playback_card.dart';
import 'package:bistre_app/features/chat/audio/audio_playback_controls.dart'
    show AudioCopyTranscriptButton, readableAudioInk;
import 'package:bistre_app/features/chat/audio/audio_waveform_scrubber.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/disclosure_activity_rows.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/live_hairline_rule.dart';
import 'package:bistre_app/features/chat/timeline/live_run_status_bar.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart' show RecordingStubGateway;

const String _sampleDiff = '''
--- a/lib/features/chat/audio/audio_playback_card.dart
+++ b/lib/features/chat/audio/audio_playback_card.dart
@@ -1,14 +1,15 @@
 line 1
 line 2
 line 3
 line 4
 line 5
 line 6
 line 7
-old line 8
+new line 8
+added line 9
 line 10
 line 11
 line 12
 line 13
 line 14
 line 15
''';

const List<EngineGroundingSource> _sampleSources = [
  EngineGroundingSource(
    nodeId: 'n1',
    title: 'Perceptual Uniformity in OKLCH Color Spaces',
    url: 'https://bottosson.github.io/posts/oklab/',
    citedText: 'OKLCH preserves perceived lightness across hue rotations.',
  ),
  EngineGroundingSource(
    nodeId: 'n2',
    title: 'APCA Contrast Algorithm Reference',
    url: 'https://git.apcacontrast.com/documentation/APCA_in_a_Nutshell',
  ),
];

Widget _host(
  Widget child, {
  BistreThemeData? theme,
  String locale = 'en',
  double width = 560,
  double height = 820,
  double textScale = 1.0,
  bool disableAnimations = false,
}) {
  final resolved = theme ?? BistreThemeData.resolve(isDark: false);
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
        data: resolved,
        child: BistreLocalizations(
          controller: l10n,
          child: Overlay(
            key: UniqueKey(),
            initialEntries: [
              OverlayEntry(
                builder: (_) => ColoredBox(
                  color: resolved.bgCanvas,
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                      width: width,
                      child: SingleChildScrollView(child: child),
                    ),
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

void _expectCentersAligned(WidgetTester tester, List<Finder> finders) {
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
  testWidgets(
    'AudioPlaybackCard aligns transport and transcript header siblings within 1.5 dp',
    (tester) async {
      await tester.pumpWidget(
        _host(
          const AudioPlaybackCard(
            title: 'design_review_notes.wav',
            duration: Duration(seconds: 125),
            initialPosition: Duration(seconds: 34),
            transcript: 'Verified waveform scrubber and diff header alignment.',
            initiallyExpandedTranscript: true,
          ),
        ),
      );
      await tester.pump();

      _expectCentersAligned(tester, [
        find.byKey(const ValueKey('audio_play_pause_button')),
        find.byKey(const ValueKey('audio_waveform_scrubber')),
        find.byKey(const ValueKey('audio_timecode_readout')),
        find.byKey(const ValueKey('audio_speed_dropdown')),
      ]);

      _expectCentersAligned(tester, [
        find.byKey(const ValueKey('audio_transcript_toggle')),
        find.byType(AudioCopyTranscriptButton),
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Timeline status, sources, disclosure, plan, and diff header align within 1.5 dp',
    (tester) async {
      final ctrl = FolioController(
        gateway: RecordingStubGateway(),
        defaultThreadTitle: 'New chat',
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        _host(
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InlineLiveRunStatus(controller: ctrl),
              InlineSourcesDrawer(
                sources: _sampleSources,
                onOpenLink: (_) {},
                onCopyLink: (_) {},
              ),
              CollapsibleThoughtRow(
                text: 'Inspecting waveform geometry and diff gutters.',
                durationMs: 2400,
                renderMath: false,
                foldCodeBlocks: false,
                onCopyCode: (_) {},
              ),
              const GroupedActionRow(
                icon: BistreUiIcon.document,
                label: 'Read 2 files',
                entries: [
                  ToolActivityEntry(
                    id: 'r1',
                    toolName: 'read_file',
                    status: 'done',
                    summary: 'audio_playback_card.dart',
                  ),
                ],
              ),
              PlanApprovalCard(
                plan: (
                  title: 'Refine timeline chrome',
                  summary: 'Align controls and calibrate APCA contrast.',
                ),
                onApprove: () {},
                onRevise: () {},
              ),
              const ToolDiffViewer(
                callId: 'diff-align-1',
                diffText: _sampleDiff,
                filePath: 'lib/features/chat/audio/audio_playback_card.dart',
                splitMode: false,
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const Key('inline_sources_toggle')));
      await tester.pumpAndSettle();

      _expectCentersAligned(tester, [
        find.text('lib/features/chat/audio/audio_playback_card.dart'),
        find.text('+2'),
        find.text('-1'),
      ]);
      _expectCentersAligned(tester, [
        find.text('Refine timeline chrome'),
        find.text('Plan'),
      ]);
      expect(find.text('[1]'), findsOneWidget);
      expect(find.text('[2]'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test('APCA |Lc| >= 60 holds across day, sepia, and night for audio, status, sources, and diff badges', () {
    final themes = <String, BistreThemeData>{
      'day': BistreThemeData.resolve(isDark: false),
      'sepia': BistreThemeData.warmSepia,
      'night': BistreThemeData.resolve(isDark: true),
    };

    for (final entry in themes.entries) {
      final t = entry.value;
      final audioSurface = t.isDark ? t.bgCanvas : t.bgElevated;
      final audioAccent = readableAudioInk(t, t.accentBrass, audioSurface);
      expect(
        BistreContrast.apcaAbsLc(
          audioAccent.toARGB32(),
          audioSurface.toARGB32(),
        ),
        greaterThanOrEqualTo(60.0),
        reason: '${entry.key} audioAccent APCA',
      );

      for (final statusCandidate in [
        t.accentWax,
        t.accentBrass,
        t.inkSecondary,
      ]) {
        final solved = BistreContrast.ensureContrast(
          statusCandidate.toARGB32(),
          <int>[t.bgCanvas.toARGB32()],
          towardArgb: t.inkPrimary.toARGB32(),
          minApcaLc: 60.0,
        );
        expect(
          BistreContrast.apcaAbsLc(solved, t.bgCanvas.toARGB32()),
          greaterThanOrEqualTo(60.0),
          reason: '${entry.key} live run status ink APCA',
        );
      }

      final citationInk = BistreContrast.ensureContrast(
        t.accentBrass.toARGB32(),
        <int>[t.bgCanvas.toARGB32(), t.bgSurface.toARGB32()],
        towardArgb: t.inkPrimary.toARGB32(),
        minApcaLc: 60.0,
      );
      expect(
        BistreContrast.minApcaAcross(citationInk, <int>[
          t.bgCanvas.toARGB32(),
          t.bgSurface.toARGB32(),
        ]),
        greaterThanOrEqualTo(60.0),
        reason: '${entry.key} grounding citation index APCA',
      );

      final addInk = BistreContrast.ensureContrast(
        t.statusOk.toARGB32(),
        <int>[t.bgSurface.toARGB32()],
        towardArgb: t.inkPrimary.toARGB32(),
        minApcaLc: 60.0,
      );
      final remInk = BistreContrast.ensureContrast(
        t.accentWax.toARGB32(),
        <int>[t.bgSurface.toARGB32()],
        towardArgb: t.inkPrimary.toARGB32(),
        minApcaLc: 60.0,
      );
      expect(
        BistreContrast.apcaAbsLc(addInk, t.bgSurface.toARGB32()),
        greaterThanOrEqualTo(60.0),
        reason: '${entry.key} diff +N ink APCA',
      );
      expect(
        BistreContrast.apcaAbsLc(remInk, t.bgSurface.toARGB32()),
        greaterThanOrEqualTo(60.0),
        reason: '${entry.key} diff -M ink APCA',
      );
    }
  });

  testWidgets(
    '320 dp phone width at 200% text scale in Arabic RTL renders without overflow',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _host(
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const AudioPlaybackCard(
                title: 'long_recording_architecture_walkthrough_final.wav',
                duration: Duration(seconds: 245),
                initialPosition: Duration(seconds: 90),
                transcript: 'Arabic RTL overflow stress check transcript.',
                initiallyExpandedTranscript: true,
              ),
              const SizedBox(height: 8),
              const LiveHairlineActivityRule(
                active: true,
                reduceMotionOverride: true,
              ),
              const SizedBox(height: 8),
              InlineSourcesDrawer(
                sources: _sampleSources,
                onOpenLink: (_) {},
                onCopyLink: (_) {},
                reduceMotionOverride: true,
              ),
              const SizedBox(height: 8),
              PlanApprovalCard(
                plan: (
                  title: 'Audio and timeline layout check',
                  summary: 'Confirm zero overflow at 320 dp and 200% scale.',
                ),
                onApprove: () {},
                onRevise: () {},
              ),
              const SizedBox(height: 8),
              const ToolDiffViewer(
                callId: 'rtl-diff-1',
                diffText: _sampleDiff,
                filePath: 'lib/features/chat/audio/audio_playback_card.dart',
                splitMode: false,
                enableContextFolds: true,
                reduceMotionOverride: true,
              ),
            ],
          ),
          locale: 'ar',
          width: 320,
          height: 900,
          textScale: 2.0,
          disableAnimations: true,
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('inline_sources_toggle')));
      await tester.pump();

      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Reduced motion snaps scrubber, hairline rule, sources drawer, and diff fold in 0 ms',
    (tester) async {
      final pos = ValueNotifier<Duration>(const Duration(seconds: 10));
      addTearDown(pos.dispose);

      await tester.pumpWidget(
        _host(
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AudioWaveformScrubber(
                position: pos.value,
                bars: deriveAudioWaveformBars('reduced_motion.wav'),
                duration: const Duration(seconds: 100),
                positionListenable: pos,
                playedColor: const Color(0xFF8B5E3C),
                unplayedColor: const Color(0xFFCCCCCC),
                axisColor: const Color(0xFFCCCCCC),
                playheadColor: const Color(0xFF8B5E3C),
                semanticsLabel: 'Seek audio',
                onSeek: (d) => pos.value = d,
              ),
              const LiveHairlineActivityRule(active: true),
              InlineSourcesDrawer(
                sources: _sampleSources,
                onOpenLink: (_) {},
                onCopyLink: (_) {},
              ),
              const ToolDiffViewer(
                callId: 'rm-diff-1',
                diffText: _sampleDiff,
                filePath: 'lib/features/chat/audio/audio_playback_card.dart',
                enableContextFolds: true,
              ),
            ],
          ),
          disableAnimations: true,
        ),
      );
      await tester.pump();

      pos.value = const Duration(seconds: 65);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);

      await tester.tap(find.byKey(const Key('inline_sources_toggle')));
      await tester.pump();
      expect(find.text('[1]'), findsOneWidget);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);

      final foldFinder = find.textContaining('unchanged');
      if (foldFinder.evaluate().isNotEmpty) {
        await tester.tap(foldFinder.first);
        await tester.pump();
        await tester.pump();
        expect(tester.binding.hasScheduledFrame, isFalse);
      }
      expect(tester.takeException(), isNull);
    },
  );
}
