import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:bistre_app/platform/host_channel.dart';
import 'package:bistre_app/platform/power_guard_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

Future<FolioController> _bootController(RecordingStubGateway gw) async {
  final l10n = loadShellCatalogs();
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    onClockFormatSynced: l10n.setClockFormat,
    isDevEnvironment: true,
  );
  await ctrl.lifecycleController.bootstrap('memory');
  return ctrl;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDesktopStartMicCaptureOverride = null;
    debugDesktopStopMicCaptureOverride = null;
    debugDesktopPlayWavOverride = null;
    debugDesktopStopPlaybackOverride = null;
    BistrePowerGuardHost.isAndroidOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(kBistrePowerGuardChannelName),
          null,
        );
  });

  test('cancel while connecting tears down late session without mic', () async {
    final startCompleter = Completer<String>();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<String>('startLiveVoiceSession', (_) => startCompleter.future);
    final ctrl = await _bootController(gw);
    addTearDown(ctrl.dispose);

    var micStarts = 0;
    debugDesktopStartMicCaptureOverride =
        ({required onFrame, required onError}) async {
          micStarts++;
          return true;
        };
    debugDesktopStopMicCaptureOverride = () async {};
    debugDesktopStopPlaybackOverride = () async {};

    final androidCalls = <MethodCall>[];
    BistrePowerGuardHost.isAndroidOverride = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(kBistrePowerGuardChannelName),
          (call) async {
            androidCalls.add(call);
            return <String, Object?>{'fgsActive': true};
          },
        );

    final startFuture = ctrl.voiceController.toggleLiveVoiceSession();
    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceConnecting>());
    expect(ctrl.voiceController.liveVoiceConnecting, isTrue);
    expect(ctrl.voiceController.liveVoiceActive, isFalse);
    expect(
      androidCalls.any(
        (c) =>
            c.method == 'startAgentService' &&
            (c.arguments as Map<Object?, Object?>)['needsMic'] == true,
      ),
      isTrue,
    );

    await ctrl.voiceController.stopLiveVoice();
    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());
    expect(ctrl.voiceController.liveVoiceConnecting, isFalse);
    expect(ctrl.voiceController.liveVoiceActive, isFalse);
    expect(ctrl.session.lastAndroidVoiceFlags, 0);
    expect(androidCalls.any((c) => c.method == 'stopAgentService'), isTrue);

    startCompleter.complete('late-sid-1');
    await startFuture;

    expect(micStarts, 0);
    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());
    expect(
      gw.callsTo('stopLiveVoiceSession').map((c) => c.arg(0)),
      contains('late-sid-1'),
    );
    expect(gw.callsTo('sendLiveVoicePcmChunk'), isEmpty);
  });

  test('late RPC error after cancel keeps idle state', () async {
    final startCompleter = Completer<String>();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<String>('startLiveVoiceSession', (_) => startCompleter.future);
    final ctrl = await _bootController(gw);
    addTearDown(ctrl.dispose);

    debugDesktopStopMicCaptureOverride = () async {};
    debugDesktopStopPlaybackOverride = () async {};

    final startFuture = ctrl.voiceController.toggleLiveVoiceSession();
    expect(ctrl.voiceController.liveVoiceConnecting, isTrue);

    await ctrl.voiceController.stopLiveVoice();
    startCompleter.completeError(Exception('diag.network.timeout'));
    await startFuture;

    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());
    expect(ctrl.voiceController.liveVoiceError, isNull);
    expect(ctrl.voiceController.liveVoiceState, 'idle');
  });

  test('rapid cancel then restart isolates attempts by generation', () async {
    final c1 = Completer<String>();
    final c2 = Completer<String>();
    var calls = 0;
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<String>('startLiveVoiceSession', (_) {
        calls++;
        return calls == 1 ? c1.future : c2.future;
      });
    final ctrl = await _bootController(gw);
    addTearDown(ctrl.dispose);

    var micStarts = 0;
    debugDesktopStartMicCaptureOverride =
        ({required onFrame, required onError}) async {
          micStarts++;
          return true;
        };
    debugDesktopStopMicCaptureOverride = () async {};
    debugDesktopStopPlaybackOverride = () async {};

    final first = ctrl.voiceController.toggleLiveVoiceSession();
    await ctrl.voiceController.stopLiveVoice();
    final second = ctrl.voiceController.toggleLiveVoiceSession();

    c2.complete('sid-2');
    await second;
    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceActive>());
    expect(ctrl.voiceController.liveVoiceSessionId, 'sid-2');
    expect(micStarts, 1);

    c1.complete('sid-1');
    await first;

    expect(ctrl.voiceController.liveVoiceSessionId, 'sid-2');
    expect(ctrl.voiceController.liveVoiceActive, isTrue);
    expect(micStarts, 1);
    expect(
      gw.callsTo('stopLiveVoiceSession').map((c) => c.arg(0)),
      equals(<Object?>['sid-1']),
    );
  });

  test('dictation preempts connecting live voice', () async {
    final startCompleter = Completer<String>();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<String>('startLiveVoiceSession', (_) => startCompleter.future);
    final ctrl = await _bootController(gw);
    addTearDown(ctrl.dispose);

    var micStarts = 0;
    debugDesktopStartMicCaptureOverride =
        ({required onFrame, required onError}) async {
          micStarts++;
          return true;
        };
    debugDesktopStopMicCaptureOverride = () async {};
    debugDesktopStopPlaybackOverride = () async {};
    ctrl.media.debugDictateHostOverride = () async => 'hello world';

    final liveFuture = ctrl.voiceController.toggleLiveVoiceSession();
    expect(ctrl.voiceController.liveVoiceConnecting, isTrue);

    final dictated = await ctrl.voiceController.dictateVoiceOnce();
    expect(dictated, 'hello world');
    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());

    startCompleter.complete('late-dict-sid');
    await liveFuture;

    expect(micStarts, 0);
    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());
    expect(
      gw.callsTo('stopLiveVoiceSession').map((c) => c.arg(0)),
      contains('late-dict-sid'),
    );
  });

  test('stale gateway events stay ignored after cancel', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = await _bootController(gw);
    addTearDown(ctrl.dispose);

    ctrl.media.liveVoiceLifecycle = const LiveVoiceActive(1, 'sid-live');
    await ctrl.voiceController.stopLiveVoice();

    ctrl.voiceController.handleLiveVoiceStateEvent(
      const LiveVoiceStateEvent(sessionId: 'sid-live', state: 'speaking'),
    );
    ctrl.voiceController.handleLiveVoiceTranscriptEvent(
      const LiveVoiceTranscriptEvent(
        sessionId: 'sid-live',
        role: 'assistant',
        text: 'stale text',
        isFinal: true,
      ),
    );
    ctrl.voiceController.handleLiveVoiceAudioEvent(
      const LiveVoiceAudioEvent(sessionId: 'sid-live', wavBase64: 'AAAA'),
    );

    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());
    expect(ctrl.voiceController.liveVoiceTranscript, isEmpty);
  });

  test('dispose skips gateway stop for hands-free lifecycle', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = await _bootController(gw);

    ctrl.media.beginLiveVoiceHandsFree();
    expect(ctrl.voiceController.liveVoiceHandsFree, isTrue);
    expect(ctrl.voiceController.liveVoiceSessionId, isNull);

    ctrl.dispose();
    expect(gw.callsTo('stopLiveVoiceSession'), isEmpty);
    expect(ctrl.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());
  });

  test(
    'active live voice streams raw Uint8List PCM chunks without base64',
    () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<String>(
          'startLiveVoiceSession',
          (_) => Future<String>.value('sid-raw-pcm'),
        );
      final ctrl = await _bootController(gw);
      addTearDown(ctrl.dispose);

      void Function(Uint8List pcm16, double rmsLevel)? emitFrame;
      debugDesktopStartMicCaptureOverride =
          ({required onFrame, required onError}) async {
            emitFrame = onFrame;
            return true;
          };
      debugDesktopStopMicCaptureOverride = () async {};
      debugDesktopStopPlaybackOverride = () async {};

      await ctrl.voiceController.toggleLiveVoiceSession();
      expect(ctrl.voiceController.liveVoiceSessionId, 'sid-raw-pcm');
      expect(emitFrame, isNotNull);

      final samplePcm = Uint8List.fromList(<int>[0x00, 0x40, 0xFF, 0x3F]);
      emitFrame!(samplePcm, 0.42);

      final pcmCalls = gw.callsTo('sendLiveVoicePcmChunk');
      expect(pcmCalls, hasLength(1));
      expect(pcmCalls.single.named['sessionId'], 'sid-raw-pcm');
      expect(pcmCalls.single.named['pcmBytes'], samplePcm);

      await ctrl.voiceController.stopLiveVoice();
    },
  );

  testWidgets('FloatingVoicePill hides on first frame after cancel', (
    tester,
  ) async {
    final startCompleter = Completer<String>();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<String>('startLiveVoiceSession', (_) => startCompleter.future);
    final h = await ShellHarness.pump(tester, gateway: gw);
    addTearDown(h.dispose);

    var micStarts = 0;
    debugDesktopStartMicCaptureOverride =
        ({required onFrame, required onError}) async {
          micStarts++;
          return true;
        };
    debugDesktopStopMicCaptureOverride = () async {};
    debugDesktopStopPlaybackOverride = () async {};

    final startFuture = h.controller.voiceController.toggleLiveVoiceSession();
    await tester.pump();

    expect(find.byKey(const Key('floating_voice_strip')), findsOneWidget);
    final endLive = find.byKey(const Key('voice_pill_end_live'));
    expect(endLive, findsOneWidget);

    await tester.tap(endLive);
    await tester.pump();

    expect(find.byKey(const Key('floating_voice_strip')), findsNothing);
    expect(h.controller.media.liveVoiceLifecycle, isA<LiveVoiceIdle>());

    startCompleter.complete('widget-late-sid');
    await startFuture;
    await tester.pump();

    expect(micStarts, 0);
    expect(find.byKey(const Key('floating_voice_strip')), findsNothing);
    expect(
      gw.callsTo('stopLiveVoiceSession').map((c) => c.arg(0)),
      contains('widget-late-sid'),
    );
  });
}
