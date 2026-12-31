import 'dart:async';
import 'dart:io';

import 'package:bistre_app/app/desktop_host_bootstrap.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main_desktop.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/host_bridge.dart';
import 'package:bistre_app/platform/host_handoff_models.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/recording_stub_gateway.dart';

class _RecordingDesktopDelegate implements DesktopHostDelegate {
  final List<String?> presentedTokens = <String?>[];
  final List<String> notifiedBodies = <String>[];
  int quitCalls = 0;

  @override
  Future<void> presentWindow({String? activationToken}) async =>
      presentedTokens.add(activationToken);

  @override
  Future<void> quitWindow() async => quitCalls++;

  @override
  String formatDesktopAlertBody({
    required String kind,
    required String threadTitle,
    required bool masked,
    String? detail,
    String Function(L10nKey key, [Map<String, Object?> args])? translateKey,
  }) => DesktopHostNotifications.formatDesktopAlertBody(
    kind: kind,
    threadTitle: threadTitle,
    masked: masked,
    detail: detail,
    translateKey: translateKey,
  );

  @override
  Future<void> notifyIfUnfocused({
    required String body,
    bool playSound = false,
    NotificationCue cue = NotificationCue.complete,
    String urgency = 'normal',
    String? threadId,
    bool Function()? shouldSkip,
  }) async => notifiedBodies.add(body);

  @override
  bool claimFailureAlert(String threadId, String key) => true;
  @override
  void clearFailureAlertForThread(String threadId) {}
  @override
  VoidCallback attachSystemThemeListener(VoidCallback callback) => () {};
  @override
  void detachSystemThemeListener(VoidCallback callback) {}
  @override
  Future<bool> playNotificationSound({
    NotificationCue cue = NotificationCue.complete,
    bool respectSystemQuiet = false,
  }) async => false;
  @override
  Future<DesktopWindowBounds?> readWindowBounds() async => null;
  @override
  Future<void> restoreWindowBounds(DesktopWindowBounds bounds) async {}
  @override
  Future<bool> setAutoStart(bool enabled) async => false;
  @override
  Future<void> setTrayEnabled(bool enabled) async {}
  @override
  Future<void> setTrayLabels({
    required String open,
    required String quit,
  }) async {}
  @override
  Future<void> setWindowTitle(String title) async {}
  @override
  Future<void> syncWindowTheme({
    required bool isDark,
    required Color captionColor,
    required Color textColor,
    required Color borderColor,
  }) async {}
}

Future<BistreLocalizationController> _loadLocale(String code) async {
  final l10n = BistreLocalizationController(
    assetLoader: (path) => File(path).readAsBytes(),
  );
  final ready = Completer<void>();
  void onChange() {
    if (l10n.activeLocale == code && !ready.isCompleted) ready.complete();
  }

  l10n.addListener(onChange);
  l10n.setLocale(code);
  if (l10n.activeLocale != code) await ready.future;
  l10n.removeListener(onChange);
  return l10n;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'WindowActionRequested routes open, focus, quit to desktop host',
    () async {
      final prevDesktop = BistreHostBridge.desktop;
      final desktop = _RecordingDesktopDelegate();
      BistreHostBridge.desktop = desktop;
      addTearDown(() => BistreHostBridge.desktop = prevDesktop);

      final gw = RecordingStubGateway();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        isDevEnvironment: true,
      );
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      ctrl.engineEventController.handleEngineEvent(
        const WindowActionRequestedEvent(
          action: 'open',
          activationToken: 'wayland-token-1',
        ),
      );
      ctrl.engineEventController.handleEngineEvent(
        const WindowActionRequestedEvent(
          action: 'focus',
          activationToken: 'wayland-token-2',
        ),
      );
      ctrl.engineEventController.handleEngineEvent(
        const WindowActionRequestedEvent(action: 'unknown'),
      );
      await Future<void>.delayed(Duration.zero);

      expect(desktop.presentedTokens, <String?>[
        'wayland-token-1',
        'wayland-token-2',
      ]);
      expect(desktop.quitCalls, 0);

      ctrl.engineEventController.handleEngineEvent(
        const WindowActionRequestedEvent(action: 'quit'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(desktop.quitCalls, 1);
    },
  );

  test(
    'Live desktop delegate forwards presentWindow token to Linux channel',
    () async {
      final prevDesktop = BistreHostBridge.desktop;
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(BistreHostBridge.channel, (
        call,
      ) async {
        calls.add(call);
        return true;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(BistreHostBridge.channel, null);
        BistreHostBridge.desktop = prevDesktop;
      });

      registerDesktopHostHooks();
      await BistreHostBridge.desktop!.presentWindow(
        activationToken: '  xdg-token-42  ',
      );
      await BistreHostBridge.desktop!.presentWindow(activationToken: '   ');

      if (Platform.isLinux) {
        expect(calls, hasLength(2));
        expect(calls[0].method, 'presentWindow');
        expect(calls[0].arguments, <String, Object?>{
          'activationToken': 'xdg-token-42',
        });
        expect(calls[1].method, 'presentWindow');
        expect(calls[1].arguments, isNull);
      } else {
        expect(calls, isEmpty);
      }
    },
  );

  test(
    'BistreHostBridge drains pending handoffs via desktop host channel',
    () async {
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(BistreHostBridge.channel, (
        call,
      ) async {
        calls.add(call);
        if (call.method == 'consumePendingHandoffs') {
          return <Object?>[
            <String, Object?>{
              'id': 'h1',
              'kind': 'sharedText',
              'payload': <String, Object?>{'text': 'Launch note'},
            },
          ];
        }
        return null;
      });
      addTearDown(
        () =>
            messenger.setMockMethodCallHandler(BistreHostBridge.channel, null),
      );

      final drained = await BistreHostBridge.consumePendingHandoffs(
        isSupportedOverride: true,
      );
      expect(calls.map((c) => c.method), <String>['consumePendingHandoffs']);
      expect(drained, hasLength(1));
      expect(drained.first.kind, HostHandoffKind.sharedText);
      expect(drained.first.sharedText, 'Launch note');

      final unsupported = await BistreHostBridge.consumePendingHandoffs(
        isSupportedOverride: false,
      );
      expect(unsupported, isEmpty);
    },
  );

  test('DesktopHostBootstrap drains Linux handoffs into controller', () async {
    final gw = RecordingStubGateway();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await DesktopHostBootstrap.drainPendingLinuxHandoffs(
      ctrl,
      () => true,
      isLinuxOverride: true,
      consumePendingHandoffs: () async => <HostHandoff>[
        HostHandoff.sharedText('Queued from runner', id: 'linux-1'),
      ],
    );
    expect(
      ctrl.composerDraftController.draftInsert?.text,
      'Queued from runner',
    );

    await DesktopHostBootstrap.drainPendingLinuxHandoffs(
      ctrl,
      () => false,
      isLinuxOverride: true,
      consumePendingHandoffs: () async => <HostHandoff>[
        HostHandoff.sharedText('Ignored unmounted', id: 'linux-2'),
      ],
    );
    expect(
      ctrl.composerDraftController.draftInsert?.text,
      'Queued from runner',
    );
  });

  test('DesktopHostBootstrap syncs localized Windows tray labels', () async {
    final l10n = await _loadLocale('vi');
    addTearDown(l10n.dispose);

    final recorded = <({String open, String quit})>[];
    DesktopHostBootstrap.syncTrayLabels(
      l10n,
      isWindowsOverride: false,
      setTrayLabels: ({required open, required quit}) async =>
          recorded.add((open: open, quit: quit)),
    );
    expect(recorded, isEmpty);

    DesktopHostBootstrap.syncTrayLabels(
      l10n,
      isWindowsOverride: true,
      setTrayLabels: ({required open, required quit}) async =>
          recorded.add((open: open, quit: quit)),
    );
    await Future<void>.delayed(Duration.zero);
    expect(recorded, hasLength(1));
    expect(recorded.first.open, 'Mở Bistre');
    expect(recorded.first.quit, 'Thoát');
  });

  test(
    'Desktop alert bodies render translated strings in non-English locales',
    () async {
      final prevDesktop = BistreHostBridge.desktop;
      final desktop = _RecordingDesktopDelegate();
      BistreHostBridge.desktop = desktop;
      addTearDown(() => BistreHostBridge.desktop = prevDesktop);

      final l10n = await _loadLocale('vi');
      addTearDown(l10n.dispose);

      expect(
        DesktopHostNotifications.formatDesktopAlertBody(
          kind: 'complete',
          threadTitle: 'Spec',
          masked: false,
          translateKey: l10n.t,
        ),
        '${bidiIsolateAuto('Spec')}: Phản hồi đã sẵn sàng',
      );
      expect(
        DesktopHostNotifications.formatDesktopAlertBody(
          kind: 'approval',
          threadTitle: 'Spec',
          masked: true,
          detail: 'rm -rf',
          translateKey: l10n.t,
        ),
        '${bidiIsolateAuto('Bistre')}: Thao tác đang chờ phê duyệt',
      );
      expect(
        DesktopHostNotifications.formatDesktopAlertBody(
          kind: 'failure',
          threadTitle: 'Spec',
          masked: false,
          translateKey: l10n.t,
        ),
        '${bidiIsolateAuto('Spec')}: Cần thao tác',
      );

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
        await gw.shutdown();
      });

      ctrl.notifyDesktopAlert('complete', 'missing-thread');
      ctrl.notifyDesktopAlert('approval', 'missing-thread');
      ctrl.notifyDesktopAlert('failure', 'missing-thread', key: 'err-1');
      await Future<void>.delayed(Duration.zero);

      expect(desktop.notifiedBodies, <String>[
        '${bidiIsolateAuto('Spec')}: Phản hồi đã sẵn sàng',
        '${bidiIsolateAuto('Spec')}: Thao tác đang chờ phê duyệt',
        '${bidiIsolateAuto('Spec')}: Cần thao tác',
      ]);
    },
  );

  test('Desktop release entrypoint stays free of Android host imports', () {
    final mainDesktop = File('lib/main_desktop.dart').readAsStringSync();
    final sharedBootstrap = File('lib/app/desktop_host_bootstrap.dart')
        .readAsStringSync();
    final androidImport = RegExp(
      r'''^\s*import\s+['"][^'"]*(android_host_contract|vault_key_host)\.dart['"]''',
      multiLine: true,
    );
    for (final src in <String>[mainDesktop, sharedBootstrap]) {
      expect(androidImport.hasMatch(src), isFalse);
    }
  });

  testWidgets('BistreDesktopApp drains Linux handoffs after first frame', (
    tester,
  ) async {
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(BistreHostBridge.channel, (call) async {
      calls.add(call.method);
      if (call.method == 'consumePendingHandoffs') {
        return <Object?>[
          <String, Object?>{
            'id': 'boot-1',
            'kind': 'sharedText',
            'payload': <String, Object?>{'text': 'Boot handoff'},
          },
        ];
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(BistreHostBridge.channel, null),
    );

    final l10n = BistreLocalizationController.fromPlatformLocale();
    final gw = RecordingStubGateway();
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      translateKey: l10n.t,
      isDevEnvironment: true,
    );
    await ctrl.lifecycleController.bootstrap('memory');
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      ctrl.dispose();
      l10n.dispose();
      await gw.shutdown();
    });

    await tester.pumpWidget(
      BistreDesktopApp(l10nController: l10n, folioController: ctrl),
    );
    await tester.pump(const Duration(milliseconds: 50));

    if (Platform.isLinux) {
      expect(calls, contains('consumePendingHandoffs'));
      expect(ctrl.composerDraftController.draftInsert?.text, 'Boot handoff');
    }
  });
}
