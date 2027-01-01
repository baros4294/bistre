import 'dart:io';

import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/platform/android_host_contract.dart';
import 'package:bistre_app/platform/host_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/recording_stub_gateway.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Android release entrypoint excludes desktop_host.dart imports', () {
    final mainAndroid = File('lib/main_android.dart').readAsStringSync();
    final mainDev = File('lib/main.dart').readAsStringSync();
    final desktopImport = RegExp(
      r'''^\s*import\s+['"][^'"]*desktop_host(_notifications|_helpers)?\.dart['"]''',
      multiLine: true,
    );
    expect(desktopImport.hasMatch(mainAndroid), isFalse);
    expect(mainAndroid.contains('registerAndroidAlertHooks()'), isTrue);
    expect(mainDev.contains('registerAndroidAlertHooks()'), isTrue);
  });

  test('registerAndroidAlertHooks sets alerts without setting desktop', () {
    final prevDesktop = BistreHostBridge.desktop;
    final prevAlerts = BistreHostBridge.alerts;
    addTearDown(() {
      BistreHostBridge.desktop = prevDesktop;
      BistreHostBridge.alerts = prevAlerts;
    });

    BistreHostBridge.desktop = null;
    registerAndroidAlertHooks();

    expect(BistreHostBridge.desktop, isNull);
    expect(BistreHostBridge.alerts, isNotNull);
  });

  test(
    'Android alert delegate suppresses alerts while app is resumed',
    () async {
      final prevDesktop = BistreHostBridge.desktop;
      final prevAlerts = BistreHostBridge.alerts;
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(BistreHostBridge.channel, (
        call,
      ) async {
        if (call.method == 'getTotalMemoryBytes') return null;
        calls.add(call);
        return true;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(BistreHostBridge.channel, null);
        BistreHostBridge.desktop = prevDesktop;
        BistreHostBridge.alerts = prevAlerts;
      });

      BistreHostBridge.desktop = null;
      registerAndroidAlertHooks();
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );

      final l10n = BistreLocalizationController.fromPlatformLocale();
      final gw = RecordingStubGateway();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'Spec',
        translateKey: l10n.t,
        isDevEnvironment: true,
      );
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        l10n.dispose();
        await gw.shutdown();
      });

      ctrl.notifyDesktopAlert('complete', 'thread-1');
      await Future<void>.delayed(Duration.zero);

      expect(calls, isEmpty);
    },
  );

  test('Android alert delegate sends unfocused alerts with urgency', () async {
    final prevDesktop = BistreHostBridge.desktop;
    final prevAlerts = BistreHostBridge.alerts;
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(BistreHostBridge.channel, (call) async {
      if (call.method == 'getTotalMemoryBytes') return null;
      calls.add(call);
      return true;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(BistreHostBridge.channel, null);
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      BistreHostBridge.desktop = prevDesktop;
      BistreHostBridge.alerts = prevAlerts;
    });

    BistreHostBridge.desktop = null;
    registerAndroidAlertHooks();
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.paused,
    );

    final l10n = BistreLocalizationController.fromPlatformLocale();
    final gw = RecordingStubGateway();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'Secret Plan',
      translateKey: l10n.t,
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      l10n.dispose();
      await gw.shutdown();
    });

    ctrl.notifyDesktopAlert('complete', 'thread-7');
    ctrl.notifyDesktopAlert('approval', 'thread-9', detail: 'Run shell');
    ctrl.prefs.settings = ctrl.prefs.settings.copyWith(
      maskWindowTitleAndNotifications: true,
    );
    ctrl.notifyDesktopAlert('approval', 'thread-9', detail: 'Run shell');
    await Future<void>.delayed(Duration.zero);

    expect(calls, hasLength(3));
    expect(calls[0].method, 'showNotification');
    final first = calls[0].arguments as Map<Object?, Object?>;
    expect(first['urgency'], 'normal');
    expect(first['threadId'], 'thread-7');
    expect(first['body'], '${bidiIsolateAuto('Secret Plan')}: Reply ready');

    final second = calls[1].arguments as Map<Object?, Object?>;
    expect(second['urgency'], 'critical');
    expect(second['threadId'], 'thread-9');
    expect(
      second['body'],
      '${bidiIsolateAuto('Secret Plan')}: ${bidiIsolateAuto('Run shell')}',
    );

    final third = calls[2].arguments as Map<Object?, Object?>;
    expect(third['urgency'], 'critical');
    expect(
      third['body'],
      '${bidiIsolateAuto('Bistre')}: Action waiting for approval',
    );
  });

  test('Android alert delegate deduplicates failures until cleared', () async {
    final prevDesktop = BistreHostBridge.desktop;
    final prevAlerts = BistreHostBridge.alerts;
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(BistreHostBridge.channel, (call) async {
      if (call.method == 'getTotalMemoryBytes') return null;
      calls.add(call);
      return true;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(BistreHostBridge.channel, null);
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      BistreHostBridge.desktop = prevDesktop;
      BistreHostBridge.alerts = prevAlerts;
    });

    BistreHostBridge.desktop = null;
    registerAndroidAlertHooks();
    BistreHostBridge.alerts!.clearFailureAlertForThread('thread-err');
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.paused,
    );

    final l10n = BistreLocalizationController.fromPlatformLocale();
    final gw = RecordingStubGateway();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'Spec',
      translateKey: l10n.t,
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      l10n.dispose();
      await gw.shutdown();
    });

    ctrl.notifyDesktopAlert('failure', 'thread-err', key: 'node-1');
    ctrl.notifyDesktopAlert('failure', 'thread-err', key: 'node-1');
    await Future<void>.delayed(Duration.zero);
    expect(calls, hasLength(1));

    BistreHostBridge.alerts!.clearFailureAlertForThread('thread-err');
    ctrl.notifyDesktopAlert('failure', 'thread-err', key: 'node-1');
    await Future<void>.delayed(Duration.zero);
    expect(calls, hasLength(2));
  });

  test('onOpenThread routes live taps into HostHandoffController', () async {
    final l10n = BistreLocalizationController.fromPlatformLocale();
    final gw = RecordingStubGateway();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      translateKey: l10n.t,
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    final target = await gw.createThread('Target Thread', 'chat');
    addTearDown(() async {
      ctrl.dispose();
      l10n.dispose();
      await gw.shutdown();
    });

    final detach = BistreAndroidHostCallbacks.attachAll(
      onOpenThread: (h) => ctrl.hostHandoffController.handleOpenThread(
        h.threadId,
        handoffId: h.id.isEmpty ? null : h.id,
      ),
      ensureHandler: () {},
    );
    addTearDown(detach);

    final handled = BistreAndroidHostCallbacks.handleHostCall(
      MethodCall(AndroidHostContract.callbackOpenThread, <String, Object?>{
        AndroidHostContract.handoffKeyId: 'handoff-open-1',
        AndroidHostContract.handoffPayloadKeyThreadId: target.id,
      }),
    );
    expect(handled, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(ctrl.threadStore.activeThread?.id, target.id);

    // Replaying the same handoff ID is deduplicated by HostHandoffController.
    final listCallsBefore = gw.calls
        .where((c) => c.method == 'listThreads')
        .length;
    expect(listCallsBefore, greaterThanOrEqualTo(1));
    BistreAndroidHostCallbacks.handleHostCall(
      MethodCall(AndroidHostContract.callbackOpenThread, <String, Object?>{
        AndroidHostContract.handoffKeyId: 'handoff-open-1',
        AndroidHostContract.handoffPayloadKeyThreadId: target.id,
      }),
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      gw.calls.where((c) => c.method == 'listThreads').length,
      listCallsBefore,
    );
  });
}
