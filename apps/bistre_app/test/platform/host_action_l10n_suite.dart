import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:bistre_app/bridge/api.dart' show BistreNativeBridge;
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart'
    show resolveBistreDataDir, scheduleBootstrapAfterFirstFrame;
import 'package:bistre_app/platform/android_host_contract.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:bistre_app/platform/power_guard_host.dart';
import 'package:bistre_app/platform/vault_key_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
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
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(ctrl.dispose);

      await ctrl.hostHandoffController.handleHostActionRequested(
        const HostActionRequestedEvent(
          threadId: 'thread-1',
          runId: 'run-1',
          requestId: 'req-bad-json',
          actionJson: '{not json',
        ),
      );
      await ctrl.hostHandoffController.handleHostActionRequested(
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

  test('BistrePowerGuardHost power_guard channel dispatches methods, decodes state, handles events and fallbacks', () async {
    const powerChannel = MethodChannel('dev.bistre.app/power_guard');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];

    BistrePowerGuardHost.isAndroidOverride = true;
    addTearDown(() {
      BistrePowerGuardHost.detachPowerEventListener();
      BistrePowerGuardHost.isAndroidOverride = null;
      messenger.setMockMethodCallHandler(powerChannel, null);
    });

    messenger.setMockMethodCallHandler(powerChannel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'startAgentService' => <String, Object?>{
          'fgsActive': true,
          'batteryUnrestricted': true,
          'backgroundRestricted': false,
          'notificationsEnabled': true,
          'standbyBucket': 10,
        },
        'stopAgentService' => <String, Object?>{
          'fgsActive': false,
          'batteryUnrestricted': true,
          'backgroundRestricted': false,
          'notificationsEnabled': true,
          'standbyBucket': 40,
        },
        'getPowerState' ||
        'requestIgnoreBatteryOptimizations' ||
        'requestNotificationPermission' => <String, Object?>{
          'fgsActive': false,
          'batteryUnrestricted': false,
          'backgroundRestricted': true,
          'notificationsEnabled': false,
          'standbyBucket': 45,
        },
        'openAppSettings' => true,
        _ => null,
      };
    });

    final started = await BistrePowerGuardHost.startAndroidAgentService(
      activeCount: 2,
      summary: 'Running 2 tools',
      holdLocks: false,
      keepReady: true,
    );
    expect(started.fgsActive, isTrue);
    expect(started.batteryUnrestricted, isTrue);
    expect(started.isStandbyRestricted, isFalse);
    expect(calls.last.method, 'startAgentService');
    expect(calls.last.arguments, <String, Object?>{
      'activeCount': 2,
      'summary': 'Running 2 tools',
      'holdLocks': false,
      'keepReady': true,
      'needsMic': false,
      'needsMediaPlayback': false,
    });

    final stopped = await BistrePowerGuardHost.stopAndroidAgentService();
    expect(stopped.fgsActive, isFalse);
    expect(stopped.standbyBucket, 40);
    expect(stopped.isStandbyRestricted, isTrue);

    final state = await BistrePowerGuardHost.getAndroidPowerState();
    expect(state.backgroundRestricted, isTrue);
    expect(state.notificationsEnabled, isFalse);
    expect(state.standbyBucket, 45);
    expect(state.isStandbyRestricted, isTrue);

    final battery =
        await BistrePowerGuardHost.requestIgnoreBatteryOptimizations();
    expect(battery.standbyBucket, 45);
    final notif = await BistrePowerGuardHost.requestNotificationPermission();
    expect(notif.notificationsEnabled, isFalse);
    expect(await BistrePowerGuardHost.openAndroidAppSettings(), isTrue);

    // Incoming native -> Dart power events.
    final events = <String>[];
    BistrePowerGuardHost.attachPowerEventListener(events.add);
    const codec = StandardMethodCodec();
    await messenger.handlePlatformMessage(
      powerChannel.name,
      codec.encodeMethodCall(
        const MethodCall('onPowerEvent', <String, Object?>{'event': 'resume'}),
      ),
      (_) {},
    );
    await messenger.handlePlatformMessage(
      powerChannel.name,
      codec.encodeMethodCall(
        const MethodCall('onPowerEvent', <String, Object?>{'event': ''}),
      ),
      (_) {},
    );
    expect(events, <String>['resume']);

    BistrePowerGuardHost.detachPowerEventListener();
    await messenger.handlePlatformMessage(
      powerChannel.name,
      codec.encodeMethodCall(
        const MethodCall('onPowerEvent', <String, Object?>{'event': 'after'}),
      ),
      (_) {},
    );
    expect(events, <String>['resume']);

    // PlatformException and MissingPluginException fall back safely.
    messenger.setMockMethodCallHandler(
      powerChannel,
      (_) async => throw PlatformException(code: 'ERR'),
    );
    final errState = await BistrePowerGuardHost.getAndroidPowerState();
    expect(errState.fgsActive, isFalse);
    expect(errState.notificationsEnabled, isTrue);
    expect(await BistrePowerGuardHost.openAndroidAppSettings(), isFalse);

    messenger.setMockMethodCallHandler(powerChannel, null);
    final missingState = await BistrePowerGuardHost.getAndroidPowerState();
    expect(missingState.fgsActive, isFalse);
    expect(await BistrePowerGuardHost.openAndroidAppSettings(), isFalse);

    // Non-Android returns defaults without hitting channel.
    final callCountBefore = calls.length;
    BistrePowerGuardHost.isAndroidOverride = false;
    expect(
      (await BistrePowerGuardHost.getAndroidPowerState()).fgsActive,
      isFalse,
    );
    expect(await BistrePowerGuardHost.openAndroidAppSettings(), isFalse);
    expect(calls.length, callCountBefore);
  });

  test('BistrePowerGuardHost termux and phone_use channels decode statuses and runShell', () async {
    const termuxChannel = MethodChannel('dev.bistre.app/termux');
    const phoneUseChannel = MethodChannel('bistre/phone_use');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    MethodCall? lastRunShell;

    BistrePowerGuardHost.isAndroidOverride = true;
    addTearDown(() {
      BistrePowerGuardHost.isAndroidOverride = null;
      messenger.setMockMethodCallHandler(termuxChannel, null);
      messenger.setMockMethodCallHandler(phoneUseChannel, null);
    });

    messenger.setMockMethodCallHandler(termuxChannel, (call) async {
      return switch (call.method) {
        'getStatus' => <String, Object?>{
          'installed': true,
          'permissionDeclared': true,
          'permissionGranted': false,
          'setupCommand': 'custom-setup',
        },
        'requestPermission' => <String, Object?>{
          'granted': true,
          'status': 'granted',
          'installed': true,
          'permissionDeclared': true,
          'permissionGranted': true,
          'setupCommand': 'custom-setup',
        },
        'openTermuxApp' => true,
        'runShell' => () {
          lastRunShell = call;
          return <String, Object?>{'ok': true, 'outputText': 'hello\n'};
        }(),
        _ => null,
      };
    });
    messenger.setMockMethodCallHandler(phoneUseChannel, (call) async {
      return switch (call.method) {
        'getAccessibilityStatus' => <String, Object?>{
          'enabled': true,
          'connected': false,
          'sdkInt': 34,
        },
        'openAccessibilitySettings' => true,
        _ => null,
      };
    });

    final status = await BistrePowerGuardHost.getTermuxStatus();
    expect(status.installed, isTrue);
    expect(status.permissionDeclared, isTrue);
    expect(status.permissionGranted, isFalse);
    expect(status.setupCommand, 'custom-setup');

    final perm = await BistrePowerGuardHost.requestTermuxPermission();
    expect(perm.granted, isTrue);
    expect(perm.status, 'granted');
    expect(perm.termuxStatus.permissionGranted, isTrue);

    expect(await BistrePowerGuardHost.openTermuxApp(), isTrue);

    final shellRes = await BistrePowerGuardHost.runTermuxShell(
      command: 'echo hello',
      workDir: '/tmp',
      timeoutMs: 1234,
    );
    expect(shellRes.ok, isTrue);
    expect(shellRes.outputText, 'hello\n');
    expect(lastRunShell?.arguments, <String, Object?>{
      'command': 'echo hello',
      'workDir': '/tmp',
      'timeoutMs': 1234,
    });

    final a11y = await BistrePowerGuardHost.getAccessibilityStatus();
    expect(a11y.enabled, isTrue);
    expect(a11y.connected, isFalse);
    expect(a11y.sdkInt, 34);
    expect(a11y.hasRestrictedSettingsGate, isTrue);
    expect(await BistrePowerGuardHost.openAccessibilitySettings(), isTrue);
  });

  test('obtainAndroidVaultKey and wipeVaultKeyBytes handle Android channel, errors, and read-only views', () async {
    const vaultChannel = MethodChannel('dev.bistre.app/vault_key');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var invoked = 0;

    addTearDown(() {
      messenger.setMockMethodCallHandler(vaultChannel, null);
    });

    // Non-Android never invokes the channel.
    expect(
      await obtainAndroidVaultKey(isAndroidOverride: false),
      isA<AndroidVaultKeyNotApplicable>(),
    );

    // Success returns key bytes from obtainDataKey.
    messenger.setMockMethodCallHandler(vaultChannel, (call) async {
      invoked++;
      expect(call.method, 'obtainDataKey');
      return Uint8List.fromList(<int>[1, 2, 3, 4]);
    });
    final key = await obtainAndroidVaultKey(isAndroidOverride: true);
    expect(invoked, 1);
    expect(
      (key as AndroidVaultKeyReady).bytes,
      Uint8List.fromList(<int>[1, 2, 3, 4]),
    );

    // PlatformException and MissingPluginException return typed failures.
    messenger.setMockMethodCallHandler(
      vaultChannel,
      (_) async => throw PlatformException(code: 'vault_key', message: 'bad'),
    );
    final err = await obtainAndroidVaultKey(isAndroidOverride: true);
    expect((err as AndroidVaultKeyFailure).code, 'vault_key');

    messenger.setMockMethodCallHandler(vaultChannel, null);
    final missing = await obtainAndroidVaultKey(isAndroidOverride: true);
    expect(
      (missing as AndroidVaultKeyFailure).code,
      'vault_key_channel_missing',
    );

    // wipeVaultKeyBytes zeroes mutable buffers and tolerates null, empty, and unmodifiable views.
    wipeVaultKeyBytes(null);
    wipeVaultKeyBytes(Uint8List(0));
    final mutable = Uint8List.fromList(<int>[9, 8, 7, 6]);
    wipeVaultKeyBytes(mutable);
    expect(mutable, Uint8List.fromList(<int>[0, 0, 0, 0]));

    final readOnly = Uint8List.fromList(<int>[5, 4, 3]).asUnmodifiableView();
    expect(() => wipeVaultKeyBytes(readOnly), returnsNormally);
    expect(readOnly, <int>[5, 4, 3]);
  });

  test('Android host channel contract matches Kotlin MainActivity and AndroidHostContract', () {
    final contractSrc = _resolveRepoFile(
      'android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidHostContract.kt',
    ).readAsStringSync();
    const hostKotlinFiles = <String>[
      'android/app/src/main/kotlin/dev/bistre/bistre_app/MainActivity.kt',
      'android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidHostChannelRouter.kt',
      'android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidFilePickerHost.kt',
      'android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidStartupCoordinator.kt',
      'android/app/src/main/kotlin/dev/bistre/bistre_app/AndroidPowerBridge.kt',
    ];
    final hostBridgeSrc = hostKotlinFiles
        .map((path) => _resolveRepoFile(path).readAsStringSync())
        .join('\n');

    final requiredLiterals = <String>[
      AndroidHostContract.desktopHostChannel,
      AndroidHostContract.powerGuardChannel,
      AndroidHostContract.methodConsumePendingSharedText,
      AndroidHostContract.methodConsumePendingHandoffs,
      AndroidHostContract.methodWaitForFirstFrameDisplayed,
      AndroidHostContract.methodWaitForDeferredMaintenance,
      AndroidHostContract.methodTrimHostMemory,
      AndroidHostContract.methodStartAgentService,
      AndroidHostContract.callbackPowerEvent,
      ...AndroidHostContract.androidDesktopHostCallbacks,
      ...AndroidHostContract.handoffKeys,
      ...AndroidHostContract.handoffKinds,
      AndroidHostContract.handoffPayloadKeyText,
      AndroidHostContract.handoffPayloadKeyThreadId,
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
    ).allMatches(hostBridgeSrc);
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
      hostBridgeSrc.contains(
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
    ctrl.hostHandoffController.handleSharedText(replayed!);
    expect(ctrl.composerDraftController.draftInsert, isNull);

    await ctrl.lifecycleController.bootstrap('memory');
    await Future<void>.delayed(Duration.zero);
    expect(
      ctrl.composerDraftController.draftInsert?.text,
      'Shared before boot',
    );

    // Warm-start share, workspace sync conflict/error, and picker recovery callbacks.
    final detachAll = BistreAndroidHostCallbacks.attachAll(
      onSharedText: ctrl.hostHandoffController.handleSharedText,
      onWorkspaceSync: ctrl.hostHandoffController.handleWorkspaceSyncResult,
      onPendingPicker: ctrl.hostHandoffController.handlePendingPickerResult,
    );
    addTearDown(detachAll);

    BistreAndroidHostCallbacks.handleHostCall(
      const MethodCall(
        AndroidHostContract.callbackSharedText,
        'Warm share text',
      ),
    );
    expect(ctrl.composerDraftController.draftInsert?.text, 'Warm share text');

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

  testWidgets(
    'Android bootstrap waits for onFlutterUiDisplayed while desktop starts before Frame 1',
    (tester) async {
      var androidBootCount = 0;
      var desktopBootCount = 0;
      final cancelAndroid = scheduleBootstrapAfterFirstFrame(
        isAndroidOverride: true,
        onBootstrap: () => androidBootCount++,
      );
      final cancelDesktop = scheduleBootstrapAfterFirstFrame(
        isAndroidOverride: false,
        onBootstrap: () => desktopBootCount++,
      );
      addTearDown(() {
        cancelAndroid();
        cancelDesktop();
      });

      // Desktop bootstrap must begin immediately before Frame 1 pumps; Android waits for host callback.
      expect(desktopBootCount, 1);
      expect(androidBootCount, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(desktopBootCount, 1);
      expect(androidBootCount, 0);

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final encoded = const StandardMethodCodec().encodeMethodCall(
        MethodCall(
          AndroidHostContract.callbackFlutterUiDisplayed,
          <String, Object?>{
            AndroidHostContract.bootstrapKeyDataDir:
                '/data/user/0/dev.bistre/files/bistre_data',
            AndroidHostContract.bootstrapKeyVaultKey: Uint8List.fromList(
              List<int>.filled(32, 7),
            ),
          },
        ),
      );
      await messenger.handlePlatformMessage(
        AndroidHostContract.desktopHostChannel,
        encoded,
        (_) {},
      );
      await messenger.handlePlatformMessage(
        AndroidHostContract.desktopHostChannel,
        encoded,
        (_) {},
      );
      expect(androidBootCount, 1);

      final prewarm = BistreAndroidHostCallbacks.takeBootstrapPrewarm();
      expect(prewarm?.dataDir, '/data/user/0/dev.bistre/files/bistre_data');
      expect(prewarm?.vaultKey, isA<AndroidVaultKeyReady>());
      expect(BistreAndroidHostCallbacks.takeBootstrapPrewarm(), isNull);

      final (resolvedDir, _) = await resolveBistreDataDir(
        prewarmedAndroidDir: prewarm?.dataDir,
      );
      expect(resolvedDir.path, '/data/user/0/dev.bistre/files/bistre_data');

      primePrewarmedAndroidVaultKey(prewarm?.vaultKey);
      final takenKey = takePrewarmedAndroidVaultKey();
      expect(takenKey, isA<AndroidVaultKeyReady>());
      expect((takenKey! as AndroidVaultKeyReady).bytes.length, 32);
      expect(takePrewarmedAndroidVaultKey(), isNull);
    },
  );
  test('BistreNativeBridge resolves FFI symbols lazily on first call', () {
    final bridge = BistreNativeBridge.fromLibrary(DynamicLibrary.process());
    expect(
      bridge.defaultTitlePrompt,
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message.toString(),
          'message',
          contains('bistre_default_title_prompt'),
        ),
      ),
    );
  });

  testWidgets(
    'deferPostBoot defers non-visible RPCs past settle window until needed',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_defer_test',
        deferPostBoot: true,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));

      expect(gw.callsTo('listAgentRuns'), isNotEmpty);
      expect(gw.callsTo('pendingToolApprovals').length, 1);
      expect(gw.callsTo('listUnreadDoneSummary').length, 1);

      expect(gw.callsTo('powerGuardStatus'), isEmpty);
      expect(gw.callsTo('listBackgroundTasks'), isEmpty);
      expect(gw.callsTo('getSettingsProjection'), isEmpty);
      expect(gw.callsTo('pendingUpdateVersion'), isEmpty);
      expect(gw.callsTo('getWalletDailySpendMicros'), isEmpty);
      expect(gw.callsTo('getStorageStats'), isEmpty);

      ctrl.openSettings();
      await tester.pump(const Duration(milliseconds: 50));

      expect(gw.callsTo('powerGuardStatus').length, 1);
      expect(gw.callsTo('listBackgroundTasks').length, 1);
      expect(gw.callsTo('getSettingsProjection'), isNotEmpty);
      expect(gw.callsTo('pendingUpdateVersion').length, 1);
      expect(gw.callsTo('getWalletDailySpendMicros').length, 1);
      expect(gw.callsTo('getStorageStats').length, 1);
    },
  );

  testWidgets(
    'deferPostBoot runs post-settle idle compaction after hydration and skips when disposed early',
    (tester) async {
      IdleMemoryManager.instance.resetForTest();
      addTearDown(IdleMemoryManager.instance.resetForTest);
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      var readyCount = 0;
      var reclaimCount = 0;
      ctrl.lifecycleController.reclaimIdleMemoryOverride = () async {
        reclaimCount++;
      };
      IdleMemoryManager.instance.configureGpuCacheOverride = ({
        required bool lowMemory,
        required bool idle,
      }) async {};
      IdleMemoryManager.instance.trimHostMemoryOverride = () async {};
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_idle_reclaim_test',
        deferPostBoot: true,
        onReadyPainted: () => readyCount++,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));

      expect(readyCount, 1);
      // Initial engine reclaim before trimHostMemory + trailing reclaim after frame drain.
      expect(reclaimCount, 2);

      // Disposing before the post-frame hydration runs must skip idle compaction.
      final gw2 = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl2 = FolioController(
        gateway: gw2,
        defaultThreadTitle: 'New chat',
      );
      var cancelledReclaimCount = 0;
      ctrl2.lifecycleController.reclaimIdleMemoryOverride = () async {
        cancelledReclaimCount++;
      };
      addTearDown(gw2.shutdown);

      await ctrl2.lifecycleController.bootstrap(
        '/tmp/bistre_idle_reclaim_cancel_test',
        deferPostBoot: true,
      );
      ctrl2.dispose();
      await tester.pump(const Duration(milliseconds: 50));
      expect(cancelledReclaimCount, 0);
    },
  );

  test('ensureAndroidTlsVerifierInitialized is lazy, fail-closed, and cached on success', () async {
    resetAndroidTlsVerifierStateForTest();
    addTearDown(resetAndroidTlsVerifierStateForTest);
    const ch = MethodChannel('dev.bistre.app/vault_key_tls_test');
    var calls = 0;

    // Non-Android is a no-op without touching the channel.
    await ensureAndroidTlsVerifierInitialized(
      isAndroidOverride: false,
      channelOverride: ch,
    );
    expect(calls, 0);

    // PlatformException fails closed and does not cache failure.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (call) async {
          expect(call.method, 'ensureTlsVerifierInitialized');
          calls++;
          if (calls == 1) {
            throw PlatformException(
              code: 'tls_verifier_init_failed',
              message: 'jni init failed',
            );
          }
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, null),
    );

    await expectLater(
      ensureAndroidTlsVerifierInitialized(
        isAndroidOverride: true,
        channelOverride: ch,
      ),
      throwsA(isA<StateError>()),
    );
    expect(calls, 1);

    // Retry succeeds and subsequent calls are cached without re-invoking JNI.
    await ensureAndroidTlsVerifierInitialized(
      isAndroidOverride: true,
      channelOverride: ch,
    );
    await ensureAndroidTlsVerifierInitialized(
      isAndroidOverride: true,
      channelOverride: ch,
    );
    expect(calls, 2);
  });
}
