import 'dart:typed_data';

import 'package:bistre_app/platform/calm_chime.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

({
  int count,
  int first,
  int last,
  double peak,
  double mean,
  double maxDelta,
  double zcrHz,
})
_analyzePcm16(Uint8List wav) {
  final pcm = ByteData.sublistView(wav, 44);
  final count = (wav.length - 44) ~/ 2;
  var peak = 0.0, sum = 0.0, maxDelta = 0.0;
  var prev = 0.0, crossings = 0;
  for (var i = 0; i < count; i++) {
    final s = pcm.getInt16(i * 2, Endian.little) / 32767.0;
    final a = s.abs();
    if (a > peak) peak = a;
    sum += s;
    if (i > 0) {
      final d = (s - prev).abs();
      if (d > maxDelta) maxDelta = d;
      if ((prev <= 0 && s > 0) || (prev >= 0 && s < 0)) crossings++;
    }
    prev = s;
  }
  final durationSec = count / CalmChime.sampleRateHz;
  return (
    count: count,
    first: pcm.getInt16(0, Endian.little),
    last: pcm.getInt16((count - 1) * 2, Endian.little),
    peak: peak,
    mean: sum / count,
    maxDelta: maxDelta,
    zcrHz: crossings / (2.0 * durationSec),
  );
}

void main() {
  test('all NotificationCue WAV clips have valid headers, bounded duration, and zero clipping', () {
    for (final cue in NotificationCue.values) {
      final wav = CalmChime.wavBytes(cue);
      final durMs = CalmChime.durationMsFor(cue);
      final expectedSamples = (CalmChime.sampleRateHz * durMs) ~/ 1000;
      final hdr = ByteData.sublistView(wav, 0, 44);
      final tags = [
        0,
        8,
        12,
        36,
      ].map((o) => String.fromCharCodes(wav.sublist(o, o + 4))).toList();
      final stats = _analyzePcm16(wav);
      expect(
        (
          identical(wav, CalmChime.wavBytes(cue)),
          tags.join(','),
          wav.length,
          hdr.getUint16(20, Endian.little),
          hdr.getUint16(22, Endian.little),
          hdr.getUint32(24, Endian.little),
          hdr.getUint16(34, Endian.little),
        ),
        (
          true,
          'RIFF,WAVE,fmt ,data',
          44 + expectedSamples * 2,
          1,
          1,
          CalmChime.sampleRateHz,
          16,
        ),
        reason: 'header mismatch for $cue',
      );
      expect(durMs, inInclusiveRange(150, 650), reason: 'duration for $cue');
      expect(
        stats.peak,
        inInclusiveRange(0.08, 0.35),
        reason: 'peak amplitude for $cue must stay well below 0.85',
      );
    }
  });

  test('all NotificationCue clips have smooth zero-click envelopes and near-zero DC offset', () {
    for (final cue in NotificationCue.values) {
      final wav = CalmChime.wavBytes(cue);
      final stats = _analyzePcm16(wav);
      expect(
        (stats.first, stats.last),
        (0, 0),
        reason: '$cue must start and end at exact zero',
      );
      expect(
        stats.maxDelta,
        lessThanOrEqualTo(0.06),
        reason: '$cue has click/pop discontinuity (${stats.maxDelta})',
      );
      expect(
        stats.mean.abs(),
        lessThan(0.001),
        reason: '$cue has non-zero DC offset (${stats.mean})',
      );
    }
  });

  test('semantic cues have distinct durations, spectral profiles, and alert-kind mapping', () {
    final complete = _analyzePcm16(CalmChime.wavBytes());
    final approval = _analyzePcm16(
      CalmChime.wavBytes(NotificationCue.approval),
    );
    final failure = _analyzePcm16(CalmChime.wavBytes(NotificationCue.failure));
    final confirm = _analyzePcm16(CalmChime.wavBytes(NotificationCue.confirm));
    expect(
      [
        CalmChime.durationMsFor(NotificationCue.confirm),
        CalmChime.durationMsFor(NotificationCue.failure),
        CalmChime.durationMsFor(NotificationCue.approval),
        CalmChime.durationMsFor(NotificationCue.complete),
      ],
      [190, 380, 420, 520],
    );
    expect(failure.zcrHz, lessThan(approval.zcrHz));
    expect(approval.zcrHz, lessThan(complete.zcrHz));
    expect(confirm.zcrHz, greaterThan(failure.zcrHz));
    expect(
      (
        CalmChime.cueForAlertKind('complete'),
        CalmChime.cueForAlertKind('approval'),
        CalmChime.cueForAlertKind('failure'),
        CalmChime.cueForAlertKind('confirm'),
        CalmChime.cueForAlertKind('unknown'),
      ),
      (
        NotificationCue.complete,
        NotificationCue.approval,
        NotificationCue.failure,
        NotificationCue.confirm,
        NotificationCue.complete,
      ),
    );
  });

  testWidgets(
    'playNotificationSound and notifyIfUnfocused respect mute and OS quiet gating',
    (tester) async {
      final played = <Uint8List>[];
      var systemQuiet = true;
      BistreDesktopHost.debugIsSystemQuietOverride = () async => systemQuiet;
      debugDesktopPlayWavOverride =
          (bytes, {required bool waitForCompletion}) async {
            played.add(bytes);
            return true;
          };
      addTearDown(() {
        BistreDesktopHost.debugIsSystemQuietOverride = null;
        debugDesktopPlayWavOverride = null;
      });
      mockHostChannel(tester, (call) {
        if (call.method == 'isWindowFocused') return false;
        if (call.method == 'showNotification') return true;
        if (call.method == 'playWavBytes') {
          final args = call.arguments as Map<Object?, Object?>;
          played.add(args['bytes']! as Uint8List);
          return true;
        }
        return null;
      });

      expect(
        await tester.runAsync(
          () => BistreDesktopHost.playNotificationSound(
            cue: NotificationCue.approval,
            respectSystemQuiet: true,
          ),
        ),
        isFalse,
      );
      expect(played, isEmpty);

      // Explicit Settings Preview plays even if OS quiet mode is active.
      expect(
        await tester.runAsync(BistreDesktopHost.playNotificationSound),
        isTrue,
      );
      expect(played.single, equals(CalmChime.wavBytes()));

      played.clear();
      systemQuiet = false;
      await tester.runAsync(
        () => BistreDesktopHost.notifyIfUnfocused(
          body: 'Muted check',
          cue: NotificationCue.failure,
        ),
      );
      expect(played, isEmpty);

      await tester.runAsync(
        () => BistreDesktopHost.notifyIfUnfocused(
          body: 'Approval check',
          playSound: true,
          cue: NotificationCue.approval,
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(played, hasLength(1));
      expect(
        played.single,
        equals(CalmChime.wavBytes(NotificationCue.approval)),
      );
    },
  );
}
