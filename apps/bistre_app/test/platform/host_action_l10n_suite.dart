import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/android_host_contract.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:bistre_app/platform/power_guard_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

File _resolveRepoFile(String relativeFromApp) {
  final direct = File(relativeFromApp);
  if (direct.existsSync()) return direct;
  return File('apps/bistre_app/$relativeFromApp');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('runComputerUseActionImpl returns localized fallbacks and preserves native PlatformException.message', () async {
    final vi = loadShellCatalogs()..setLocale('vi');
    final ar = loadShellCatalogs()..setLocale('ar');
    const desktop = MethodChannel('bistre/test_desktop_host');
    const phone = MethodChannel('bistre/test_phone_use');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    addTearDown(() {
      messenger.setMockMethodCallHandler(desktop, null);
    });

    messenger.setMockMethodCallHandler(desktop, (_) async => null);
    final nullRes = await runComputerUseActionImpl(
      desktop,
      const <String, Object?>{'action': 'screenshot'},
      phoneUseChannel: phone,
      translateKey: vi.t,
    );
    expect(nullRes['ok'], isFalse);
    expect(nullRes['outputText'], vi.t(L10nKey.hostActionNoResult));

    messenger.setMockMethodCallHandler(
      desktop,
      (_) async => throw PlatformException(code: 'ERR'),
    );
    final noMsgErr = await runComputerUseActionImpl(
      desktop,
      const <String, Object?>{'action': 'screenshot'},
      phoneUseChannel: phone,
      translateKey: ar.t,
    );
    expect(noMsgErr['ok'], isFalse);
    expect(noMsgErr['outputText'], ar.t(L10nKey.hostActionFailed));

    messenger.setMockMethodCallHandler(
      desktop,
      (_) async =>
          throw PlatformException(code: 'ERR', message: 'Native OS denied'),
    );
    final nativeMsgErr = await runComputerUseActionImpl(
      desktop,
      const <String, Object?>{'action': 'screenshot'},
      phoneUseChannel: phone,
      translateKey: ar.t,
    );
    expect(nativeMsgErr['ok'], isFalse);
    expect(nativeMsgErr['outputText'], 'Native OS denied');

    messenger.setMockMethodCallHandler(desktop, null);
    final missingRes = await runComputerUseActionImpl(
      desktop,
      const <String, Object?>{'action': 'screenshot'},
      phoneUseChannel: phone,
      translateKey: vi.t,
    );
    expect(missingRes['ok'], isFalse);
    expect(
      missingRes['outputText'],
      vi.t(L10nKey.hostActionScreenBridgeUnavailable),
    );
  });

  test('BistrePowerGuardHost.runTermuxShell returns localized errors and preserves native PlatformException.message', () async {
    final ar = loadShellCatalogs()..setLocale('ar');
    final vi = loadShellCatalogs()..setLocale('vi');
    const termuxChannel = MethodChannel('dev.bistre.app/termux');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    addTearDown(() {
      messenger.setMockMethodCallHandler(termuxChannel, null);
    });

    final nonAndroid = await BistrePowerGuardHost.runTermuxShell(
      command: 'echo hi',
      translateKey: ar.t,
      isAndroidOverride: false,
    );
    expect(nonAndroid.ok, isFalse);
    expect(nonAndroid.outputText, ar.t(L10nKey.hostTermuxAndroidOnly));

    messenger.setMockMethodCallHandler(termuxChannel, (_) async => null);
    final nullRes = await BistrePowerGuardHost.runTermuxShell(
      command: 'echo hi',
      translateKey: vi.t,
      isAndroidOverride: true,
    );
    expect(nullRes.ok, isFalse);
    expect(nullRes.outputText, vi.t(L10nKey.hostTermuxNoResponse));

    messenger.setMockMethodCallHandler(
      termuxChannel,
      (_) async => throw PlatformException(code: 'TERMUX'),
    );
    final noMsgErr = await BistrePowerGuardHost.runTermuxShell(
      command: 'echo hi',
      translateKey: ar.t,
      isAndroidOverride: true,
    );
    expect(noMsgErr.ok, isFalse);
    expect(noMsgErr.outputText, ar.t(L10nKey.hostTermuxInvocationFailed));

    messenger.setMockMethodCallHandler(
      termuxChannel,
      (_) async =>
          throw PlatformException(code: 'TERMUX', message: 'Termux denied'),
    );
    final nativeMsgErr = await BistrePowerGuardHost.runTermuxShell(
      command: 'echo hi',
      translateKey: ar.t,
      isAndroidOverride: true,
    );
    expect(nativeMsgErr.ok, isFalse);
    expect(nativeMsgErr.outputText, 'Termux denied');

    messenger.setMockMethodCallHandler(termuxChannel, null);
    final missingRes = await BistrePowerGuardHost.runTermuxShell(
      command: 'echo hi',
      translateKey: vi.t,
      isAndroidOverride: true,
    );
    expect(missingRes.ok, isFalse);
    expect(missingRes.outputText, vi.t(L10nKey.hostTermuxChannelUnavailable));
  });

  test(
    'FolioController.handleHostActionRequested returns localized errors',
    () async {
      final vi = loadShellCatalogs()..setLocale('vi');
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'Untitled',
        translateKey: vi.t,
      );
      await ctrl.bootstrap('memory');
      addTearDown(ctrl.dispose);

      await ctrl.handleHostActionRequested(
        const HostActionRequestedEvent(
          threadId: 'thread-1',
          runId: 'run-1',
          requestId: 'req-bad-json',
          actionJson: '{not json',
        ),
      );
      await ctrl.handleHostActionRequested(
        const HostActionRequestedEvent(
          threadId: 'thread-1',
          runId: 'run-1',
          requestId: 'req-termux',
          actionJson: '{"action":"termux_shell","command":"ls"}',
        ),
      );

      final replies = gw.callsTo('respondHostAction').toList();
      expect(replies.length, 2);
      expect(replies[0].named['ok'], isFalse);
      expect(
        replies[0].named['outputText'],
        vi.t(L10nKey.hostActionMalformedPayload),
      );
      expect(replies[1].named['ok'], isFalse);
      expect(
        replies[1].named['outputText'],
        vi.t(L10nKey.hostTermuxAndroidOnly),
      );
    },
  );

  test('Android host channel contract matches Kotlin MainActivity and AndroidHostContract', () {
    final contractSrc = _resolveRepoFile(
      'android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidHostContract.kt',
    ).readAsStringSync();
    final mainActivitySrc = _resolveRepoFile(
      'android/app/src/main/kotlin/dev/bistre/bistre_app/MainActivity.kt',
    ).readAsStringSync();

    final requiredLiterals = <String>[
      AndroidHostContract.desktopHostChannel,
      AndroidHostContract.powerGuardChannel,
      AndroidHostContract.methodConsumePendingSharedText,
      AndroidHostContract.methodStartAgentService,
      AndroidHostContract.callbackPowerEvent,
      ...AndroidHostContract.androidDesktopHostCallbacks,
      ...AndroidHostContract.startAgentServiceArgs,
    ];
    for (final literal in requiredLiterals) {
      expect(
        contractSrc.contains('"$literal"'),
        isTrue,
        reason: 'AndroidHostContract.kt missing "$literal"',
      );
    }

    // Every hostChannel/ch.invokeMethod on bistre/desktop_host must use a
    // contract constant and never emit raw uncontracted callback strings.
    final invokeMatches = RegExp(
      r'\b(?:hostChannel\??|ch)\.invokeMethod\(\s*([^,\)]+)',
    ).allMatches(mainActivitySrc);
    expect(invokeMatches, isNotEmpty);
    for (final m in invokeMatches) {
      final target = m.group(1)!.trim();
      expect(
        target.startsWith('AndroidHostContract.CALLBACK_'),
        isTrue,
        reason: 'Uncontracted desktop_host invokeMethod target: $target',
      );
    }
    expect(
      mainActivitySrc.contains(
        'AndroidHostContract.METHOD_CONSUME_PENDING_SHARED_TEXT',
      ),
      isTrue,
    );
    expect(
      BistreAndroidHostCallbacks.handleHostCall(
        const MethodCall(AndroidHostContract.callbackSharedText, 'ping'),
      ),
      isTrue,
    );
    expect(
      BistreAndroidHostCallbacks.handleHostCall(
        const MethodCall(
          AndroidHostContract.callbackWorkspaceSyncResult,
          <Object?>[],
        ),
      ),
      isTrue,
    );
    expect(
      BistreAndroidHostCallbacks.handleHostCall(
        const MethodCall(
          AndroidHostContract.callbackPendingPickerResult,
          <String, Object?>{
            AndroidHostContract.pickerKeyKind:
                AndroidHostContract.pickerKindFile,
            AndroidHostContract.pickerKeyPath: '/tmp/a.txt',
          },
        ),
      ),
      isTrue,
    );
  });

  test('BistreAndroidHostCallbacks and FolioController handle cold-start share, warm share, sync issues, and picker recovery', () async {
    const hostChannel = MethodChannel(AndroidHostContract.desktopHostChannel);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var pending = 'Shared before boot';
    messenger.setMockMethodCallHandler(hostChannel, (call) async {
      if (call.method == AndroidHostContract.methodConsumePendingSharedText) {
        final out = pending;
        pending = '';
        return out;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(hostChannel, null));

    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
    addTearDown(ctrl.dispose);

    // Cold-start share arrives before BootState.ready -> buffered, then flushed on boot.
    final replayed = await BistreAndroidHostCallbacks.consumePendingSharedText(
      isAndroidOverride: true,
    );
    expect(replayed, 'Shared before boot');
    ctrl.handleSharedText(replayed!);
    expect(ctrl.draftInsert, isNull);

    await ctrl.bootstrap('memory');
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.draftInsert?.text, 'Shared before boot');

    // Warm-start share, workspace sync conflict/error, and picker recovery callbacks.
    final detachShare = BistreAndroidHostCallbacks.attachSharedTextListener(
      ctrl.handleSharedText,
    );
    final detachSync =
        BistreAndroidHostCallbacks.attachWorkspaceSyncResultListener(
          ctrl.handleWorkspaceSyncResult,
        );
    final detachPicker =
        BistreAndroidHostCallbacks.attachPendingPickerResultListener(
          ctrl.handlePendingPickerResult,
        );
    addTearDown(() {
      detachShare();
      detachSync();
      detachPicker();
    });

    BistreAndroidHostCallbacks.handleHostCall(
      const MethodCall(
        AndroidHostContract.callbackSharedText,
        'Warm share text',
      ),
    );
    expect(ctrl.draftInsert?.text, 'Warm share text');

    BistreAndroidHostCallbacks.handleHostCall(
      const MethodCall(
        AndroidHostContract.callbackWorkspaceSyncResult,
        <Object?>[
          <String, Object?>{
            AndroidHostContract.syncKeyOk: false,
            AndroidHostContract.syncKeyMirrorPath: '/mirror/proj',
            AndroidHostContract.syncKeyConflicts: <Object?>[
              <String, Object?>{
                AndroidHostContract.syncConflictKeyPath: 'notes.md',
                AndroidHostContract.syncConflictKeyReason: 'remote_modified',
              },
            ],
          },
        ],
      ),
    );
    expect(ctrl.lastDiagnosticKey, 'diag.sync.conflict');
    expect(ctrl.lastDiagnosticDetail, contains('notes.md'));

    final tmpDir = Directory.systemTemp.createTempSync('bistre_picker_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));
    final picked = File('${tmpDir.path}${Platform.pathSeparator}hello.txt')
      ..writeAsStringSync('hi');
    BistreAndroidHostCallbacks.handleHostCall(
      MethodCall(
        AndroidHostContract.callbackPendingPickerResult,
        <String, Object?>{
          AndroidHostContract.pickerKeyKind: AndroidHostContract.pickerKindFile,
          AndroidHostContract.pickerKeyPath: picked.path,
        },
      ),
    );
    expect(ctrl.attachments.any((a) => a.path == picked.path), isTrue);

    BistreAndroidHostCallbacks.handleHostCall(
      MethodCall(
        AndroidHostContract.callbackPendingPickerResult,
        <String, Object?>{
          AndroidHostContract.pickerKeyKind:
              AndroidHostContract.pickerKindFolder,
          AndroidHostContract.pickerKeyPath: tmpDir.path,
        },
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.workspaceRootPath, tmpDir.path);
  });

  test('androidServicePlan and startAndroidAgentService propagate needsMic and needsMediaPlayback', () async {
    final textOnly = androidServicePlan(
      liveRuns: 1,
      waitingForApproval: 0,
      keepAwake: true,
    );
    expect(
      (textOnly.run, textOnly.needsMic, textOnly.needsMediaPlayback),
      (true, false, false),
    );

    final dictating = androidServicePlan(
      liveRuns: 0,
      waitingForApproval: 0,
      keepAwake: false,
      dictatingActive: true,
    );
    expect(
      (dictating.run, dictating.needsMic, dictating.needsMediaPlayback),
      (true, true, false),
    );

    final liveVoice = androidServicePlan(
      liveRuns: 0,
      waitingForApproval: 0,
      keepAwake: false,
      liveVoiceActive: true,
    );
    expect(
      (liveVoice.run, liveVoice.needsMic, liveVoice.needsMediaPlayback),
      (true, true, true),
    );

    final tts = androidServicePlan(
      liveRuns: 0,
      waitingForApproval: 0,
      keepAwake: false,
      speakingActive: true,
    );
    expect(
      (tts.run, tts.needsMic, tts.needsMediaPlayback),
      (true, false, true),
    );

    const powerChannel = MethodChannel(AndroidHostContract.powerGuardChannel);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(powerChannel, (call) async {
      calls.add(call);
      return const <String, Object?>{
        'fgsActive': true,
        'batteryUnrestricted': true,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(powerChannel, null));

    await BistrePowerGuardHost.startAndroidAgentService(
      activeCount: 1,
      summary: 'Voice session',
      needsMic: true,
      needsMediaPlayback: true,
      isAndroidOverride: true,
    );
    expect(calls.length, 1);
    expect(calls.single.method, AndroidHostContract.methodStartAgentService);
    final args = Map<String, Object?>.from(
      calls.single.arguments as Map<Object?, Object?>,
    );
    expect(args.keys.toSet(), AndroidHostContract.startAgentServiceArgs);
    expect(args[AndroidHostContract.argNeedsMic], isTrue);
    expect(args[AndroidHostContract.argNeedsMediaPlayback], isTrue);
  });

  test('wrapCancelableEventStream notifies unsubscribe only when cancelling the latest stream', () async {
    var unsubCalls = 0;
    final firstCtrl = StreamController<BistreEvent>.broadcast();
    final secondCtrl = StreamController<BistreEvent>.broadcast();
    addTearDown(() async {
      await firstCtrl.close();
      await secondCtrl.close();
    });

    final seen = <BistreEvent>[];
    final s1 = wrapCancelableEventStream(
      () => firstCtrl.stream,
      () async => unsubCalls++,
    );
    final sub1 = s1.listen(seen.add);
    await Future<void>.delayed(Duration.zero);
    firstCtrl.add(const EventsLaggedEvent());
    await Future<void>.delayed(Duration.zero);
    expect(seen.length, 1);

    final s2 = wrapCancelableEventStream(
      () => secondCtrl.stream,
      () async => unsubCalls++,
    );
    final sub2 = s2.listen(seen.add);
    await Future<void>.delayed(Duration.zero);

    // Cancelling the superseded stream must NOT cancel the newer Rust subscriber.
    await sub1.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(unsubCalls, 0);

    // Cancelling the latest active stream notifies Rust once.
    await sub2.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(unsubCalls, 1);
  });
}
