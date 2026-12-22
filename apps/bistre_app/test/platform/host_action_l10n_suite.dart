import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:bistre_app/platform/power_guard_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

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
}
