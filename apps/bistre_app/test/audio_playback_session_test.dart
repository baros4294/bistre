import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart' show EngineNodeAttachment;
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/audio/audio_playback_card.dart';
import 'package:bistre_app/features/chat/audio/audio_playback_session.dart';
import 'package:bistre_app/features/chat/audio/audio_waveform_decoder.dart';
import 'package:bistre_app/features/chat/feed/sent_attachment_strip.dart';
import 'package:bistre_app/features/chat/overlays/attachment_lightbox_viewer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/platform/host_bridge.dart' show HostAudioProbeResult;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a valid 16-bit mono PCM RIFF/WAV byte buffer where the first half is
/// quiet (amplitude ~0.1) and the second half is full-scale (amplitude ~0.95).
Uint8List _buildTwoStageWavBytes({
  int sampleRate = 8000,
  int durationSeconds = 2,
}) {
  final totalSamples = sampleRate * durationSeconds;
  final dataBytes = totalSamples * 2;
  final bytes = Uint8List(44 + dataBytes);
  final view = ByteData.sublistView(bytes);

  // RIFF header
  bytes.setRange(0, 4, 'RIFF'.codeUnits);
  view.setUint32(4, 36 + dataBytes, Endian.little);
  bytes.setRange(8, 12, 'WAVE'.codeUnits);

  // fmt chunk
  bytes.setRange(12, 16, 'fmt '.codeUnits);
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little); // PCM
  view.setUint16(22, 1, Endian.little); // mono
  view.setUint32(24, sampleRate, Endian.little);
  view.setUint32(28, sampleRate * 2, Endian.little);
  view.setUint16(32, 2, Endian.little);
  view.setUint16(34, 16, Endian.little);

  // data chunk
  bytes.setRange(36, 40, 'data'.codeUnits);
  view.setUint32(40, dataBytes, Endian.little);

  final half = totalSamples ~/ 2;
  for (var i = 0; i < totalSamples; i++) {
    final amp = i < half ? 0.1 : 0.95;
    final sample = (math.sin(2 * math.pi * 440 * i / sampleRate) * amp * 32767)
        .round()
        .clamp(-32768, 32767);
    view.setInt16(44 + i * 2, sample, Endian.little);
  }
  return bytes;
}

class _FakeAudioHostAdapter implements AudioHostAdapter {
  bool playShouldSucceed = true;
  bool pauseShouldSucceed = true;
  bool resumeShouldSucceed = true;
  bool seekShouldSucceed = true;
  bool setRateShouldSucceed = true;

  final List<String> calls = <String>[];
  String? lastPlayedPath;
  Duration? lastStartPosition;
  double? lastPlaybackRate;
  Duration? lastSeekPosition;
  double? lastSetRate;
  int stopCount = 0;

  @override
  Future<bool> play({
    required String path,
    required String title,
    Duration startPosition = Duration.zero,
    double playbackRate = 1.0,
  }) async {
    calls.add('play:$path@${startPosition.inMilliseconds}:${playbackRate}x');
    lastPlayedPath = path;
    lastStartPosition = startPosition;
    lastPlaybackRate = playbackRate;
    return playShouldSucceed;
  }

  @override
  Future<bool> pause() async {
    calls.add('pause');
    return pauseShouldSucceed;
  }

  @override
  Future<bool> resume() async {
    calls.add('resume');
    return resumeShouldSucceed;
  }

  @override
  Future<bool> seek(Duration position) async {
    calls.add('seek:${position.inMilliseconds}');
    lastSeekPosition = position;
    return seekShouldSucceed;
  }

  @override
  Future<bool> setRate(double rate) async {
    calls.add('rate:$rate');
    lastSetRate = rate;
    return setRateShouldSucceed;
  }

  @override
  Future<void> stop() async {
    stopCount++;
    calls.add('stop');
  }

  @override
  Future<HostAudioProbeResult?> probe({
    required String path,
    int barCount = 44,
  }) async => null;
}

Widget _wrapTestApp(Widget child) {
  final l10n = BistreLocalizationController();
  return Directionality(
    textDirection: TextDirection.ltr,
    child: BistreLocalizations(
      controller: l10n,
      child: BistreTheme(data: BistreThemeData.warmDark, child: child),
    ),
  );
}

void main() {
  test(
    'decodeWavBytes extracts real duration and amplitude peaks from PCM WAV',
    () {
      final wav = _buildTwoStageWavBytes(durationSeconds: 4);
      final decoded = decodeWavBytes(wav, barCount: 20);
      expect(decoded, isNotNull);
      expect(decoded!.duration, const Duration(seconds: 4));
      expect(decoded.bars.length, 20);

      // First half is quiet (~0.1 / 0.95 ≈ 0.105), second half is full scale (~1.0).
      final firstHalfMax = decoded.bars
          .take(10)
          .reduce((a, b) => a > b ? a : b);
      final secondHalfMax = decoded.bars
          .skip(10)
          .reduce((a, b) => a > b ? a : b);
      expect(firstHalfMax, lessThan(0.2));
      expect(secondHalfMax, greaterThan(0.9));
    },
  );

  test('AudioPlaybackSession enforces single-track exclusivity, real pause/resume, seek, and honest error/retry', () async {
    final tempDir = Directory.systemTemp.createTempSync('bistre_audio_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final wavA = File('${tempDir.path}/clip_a.wav')
      ..writeAsBytesSync(_buildTwoStageWavBytes(durationSeconds: 3));
    final wavB = File('${tempDir.path}/clip_b.wav')
      ..writeAsBytesSync(_buildTwoStageWavBytes(durationSeconds: 5));

    final host = _FakeAudioHostAdapter();
    final session = AudioPlaybackSession(host: host);
    addTearDown(session.dispose);
    addTearDown(session.settleProbes);

    final trackA = AudioTrackDescriptor(
      id: 'blobs/clip_a.wav',
      path: wavA.path,
      title: 'clip_a.wav',
    );
    final trackB = AudioTrackDescriptor(
      id: 'blobs/clip_b.wav',
      path: wavB.path,
      title: 'clip_b.wav',
    );

    // Play track A and verify real host progress drives playhead.
    await session.play(trackA);
    expect(session.activeTrackId, trackA.id);
    expect(session.snapshotFor(trackA.id).state, AudioPlaybackState.playing);

    session.handleHostProgress((
      positionMs: 1200,
      durationMs: 3000,
      isPlaying: true,
    ));
    expect(
      session.positionListenableFor(trackA.id).value,
      const Duration(milliseconds: 1200),
    );
    expect(session.snapshotFor(trackA.id).duration, const Duration(seconds: 3));

    // Pause preserves exact playhead offset and invokes native pause.
    await session.pause(trackA.id);
    expect(session.snapshotFor(trackA.id).state, AudioPlaybackState.paused);
    expect(
      session.positionListenableFor(trackA.id).value,
      const Duration(milliseconds: 1200),
    );
    expect(host.calls, contains('pause'));

    // Resume continues from preserved offset without resetting to zero.
    await session.resume(trackA.id);
    expect(session.snapshotFor(trackA.id).state, AudioPlaybackState.playing);
    expect(host.calls, contains('resume'));

    // Seek and speed changes propagate to host.
    await session.seek(trackA.id, const Duration(milliseconds: 2100));
    expect(host.lastSeekPosition, const Duration(milliseconds: 2100));
    await session.setSpeed(trackA.id, 1.5);
    expect(host.lastSetRate, 1.5);
    expect(session.snapshotFor(trackA.id).speed, 1.5);

    // Single-track exclusivity: starting track B stops/pauses track A.
    await session.play(trackB);
    expect(session.activeTrackId, trackB.id);
    expect(session.snapshotFor(trackA.id).state, AudioPlaybackState.paused);
    expect(session.snapshotFor(trackB.id).state, AudioPlaybackState.playing);
    expect(host.stopCount, 1);

    // Runtime host failure transitions to error state with detail; retry recovers.
    session.handleHostFailed('GStreamer pipeline failed to decode.');
    expect(session.snapshotFor(trackB.id).state, AudioPlaybackState.error);
    expect(
      session.snapshotFor(trackB.id).errorDetail,
      'GStreamer pipeline failed to decode.',
    );

    await session.retry(trackB);
    expect(session.snapshotFor(trackB.id).state, AudioPlaybackState.playing);
    expect(session.snapshotFor(trackB.id).errorDetail, isNull);
  });

  testWidgets(
    'SentAttachmentStrip and AttachmentViewerModal share live playback and closing lightbox preserves audio',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('bistre_ui_audio_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final wavFile = File('${tempDir.path}/voice_note.wav')
        ..writeAsBytesSync(_buildTwoStageWavBytes(durationSeconds: 4));

      final host = _FakeAudioHostAdapter();
      final session = AudioPlaybackSession(host: host);
      addTearDown(session.dispose);

      final sentAtt = EngineNodeAttachment(
        name: 'voice_note.wav',
        mimeType: 'audio/wav',
        sizeBytes: wavFile.lengthSync(),
        blobRelPath: 'blobs/voice_note.wav',
      );
      final previewAtt = ComposerAttachment(
        id: 'blobs/voice_note.wav',
        name: 'voice_note.wav',
        mimeType: 'audio/wav',
        sizeBytes: wavFile.lengthSync(),
        path: wavFile.path,
      );

      var lightboxOpen = false;
      late StateSetter setHostState;

      await tester.pumpWidget(
        _wrapTestApp(
          StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return Stack(
                children: [
                  SentAttachmentStrip(
                    attachments: <EngineNodeAttachment>[sentAtt],
                    attachmentPath: (_) => wavFile.path,
                    audioSession: session,
                    onOpenAttachment: (_) =>
                        setState(() => lightboxOpen = true),
                  ),
                  if (lightboxOpen)
                    AttachmentViewerModal(
                      attachment: previewAtt,
                      reduceMotionOverride: true,
                      audioSession: session,
                      onClose: () => setState(() => lightboxOpen = false),
                    ),
                ],
              );
            },
          ),
        ),
      );

      // Start playback from the feed card.
      await tester.tap(find.byKey(const Key('audio_play_pause_button')));
      await tester.pump();
      expect(
        session.snapshotFor(sentAtt.blobRelPath).state,
        AudioPlaybackState.playing,
      );

      // Advance host progress to 2.0 s and open the lightbox.
      session.handleHostProgress((
        positionMs: 2000,
        durationMs: 4000,
        isPlaying: true,
      ));
      await tester.pump();

      setHostState(() => lightboxOpen = true);
      await tester.pump();

      // Both feed card and lightbox card reflect the same playing state and 00:02 timecode.
      expect(
        find.byKey(
          const ValueKey<String>('lightbox_audio_blobs/voice_note.wav'),
        ),
        findsOneWidget,
      );
      expect(find.text('00:02 / 00:04'), findsNWidgets(2));

      // Closing the lightbox must NOT stop shared audio playback.
      final stopsBeforeClose = host.stopCount;
      setHostState(() => lightboxOpen = false);
      await tester.pump();
      expect(host.stopCount, stopsBeforeClose);
      expect(
        session.snapshotFor(sentAtt.blobRelPath).state,
        AudioPlaybackState.playing,
      );
      expect(
        session.positionListenableFor(sentAtt.blobRelPath).value,
        const Duration(seconds: 2),
      );
    },
  );

  testWidgets(
    'Unavailable host audio enters error state with retry and never runs a simulated playhead timer',
    (tester) async {
      final host = _FakeAudioHostAdapter()..playShouldSucceed = false;
      final session = AudioPlaybackSession(host: host);
      addTearDown(session.dispose);

      const track = AudioTrackDescriptor(
        id: 'blobs/broken.wav',
        path: '/tmp/nonexistent_bistre_clip.wav',
        title: 'broken.wav',
      );

      await tester.pumpWidget(
        _wrapTestApp(
          SessionAudioPlaybackCard(
            session: session,
            track: track,
            reduceMotionOverride: true,
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('audio_play_pause_button')));
      await tester.pump();

      expect(session.snapshotFor(track.id).state, AudioPlaybackState.error);
      expect(
        find.byKey(const Key('audio_playback_error_detail')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('audio_playback_retry_button')),
        findsOneWidget,
      );

      // Advance fake clock by 2 seconds: playhead must stay at 00:00 (no fake Ticker).
      await tester.pump(const Duration(seconds: 2));
      expect(session.positionListenableFor(track.id).value, Duration.zero);

      // Retry succeeds once host recovers.
      host.playShouldSucceed = true;
      await tester.tap(find.byKey(const Key('audio_playback_retry_button')));
      await tester.pump();
      expect(session.snapshotFor(track.id).state, AudioPlaybackState.playing);
    },
  );
}
