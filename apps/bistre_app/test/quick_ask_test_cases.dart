import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart'
    show ComposerBackoffNotice;
import 'package:bistre_app/features/quick_ask/quick_ask_app.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

// Minimal valid 1x1 transparent PNG.
final Uint8List _kTinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

Finder _qaIconBtn(BistreUiIcon icon) =>
    find.byWidgetPredicate((w) => w is BistreIconButton && w.icon == icon);

Future<void> _pumpQuickAsk(
  WidgetTester tester, {
  required BistreLocalizationController l10n,
  required FolioController ctrl,
  Size size = const Size(480, 440),
  Future<({List<String> files, Uint8List? png})> Function()?
  onReadClipboardAttachments,
  Future<String?> Function()? onReadClipboardText,
  Future<void> Function()? onPickLocalFile,
  Future<Uint8List?> Function()? onCaptureScreenshot,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final theme = BistreThemeData.resolve(isDark: false, themeId: 'atelier');
  await tester.pumpWidget(
    BistreLocalizations(
      controller: l10n,
      child: BistreTheme(
        data: theme,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: WidgetsApp(
            color: theme.accentWax,
            debugShowCheckedModeBanner: false,
            pageRouteBuilder: <T>(RouteSettings s, WidgetBuilder b) =>
                PageRouteBuilder<T>(
                  settings: s,
                  pageBuilder: (ctx, _, _) => b(ctx),
                ),
            home: QuickAskScreen(
              controller: ctrl,
              onReadClipboardAttachments: onReadClipboardAttachments,
              onReadClipboardText: onReadClipboardText,
              onPickLocalFile: onPickLocalFile,
              onCaptureScreenshot: onCaptureScreenshot,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<
  ({
    RecordingStubGateway gw,
    BistreLocalizationController l10n,
    FolioController ctrl,
  })
>
_bootQuickAskCtrl({String dataDir = 'memory'}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final l10n = loadShellCatalogs();
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
    translateKey: l10n.t,
  );
  addTearDown(ctrl.dispose);
  await ctrl.bootstrap(dataDir);
  return (gw: gw, l10n: l10n, ctrl: ctrl);
}

List<(String, Map<String, Object?>?)> _recordHostCalls() {
  final calls = <(String, Map<String, Object?>?)>[];
  BistreQuickAskHost.debugInvokeOverride = (method, args) async {
    calls.add((method, args));
    return true;
  };
  addTearDown(() => BistreQuickAskHost.debugInvokeOverride = null);
  return calls;
}

void registerQuickAskTests() {
  testWidgets(
    'QuickAskScreen never auto-reads clipboard, attaches on click, pins, escapes, and hands off',
    (tester) async {
      final hostCalls = _recordHostCalls();
      var clipboardReads = 0;
      String? clipText = 'Snippet from clipboard';
      final (:gw, :l10n, :ctrl) = await _bootQuickAskCtrl();
      await _pumpQuickAsk(
        tester,
        l10n: l10n,
        ctrl: ctrl,
        onReadClipboardAttachments: () async {
          clipboardReads++;
          return (files: const <String>[], png: null);
        },
        onReadClipboardText: () async => clipText,
      );

      expect(clipboardReads, 0);
      await tester.tap(_qaIconBtn(BistreUiIcon.copy));
      await tester.pumpAndSettle();
      expect(clipboardReads, 1);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'Snippet from clipboard',
      );
      clipText = '';
      await tester.tap(_qaIconBtn(BistreUiIcon.copy));
      await tester.pumpAndSettle();
      expect(clipboardReads, 2);
      expect(find.text(l10n.t(L10nKey.quickAskClipboardEmpty)), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isTrue);
      hostCalls.clear();

      await tester.tap(_qaIconBtn(BistreUiIcon.pin));
      await tester.pump();
      expect(
        hostCalls.any(
          (c) => c.$1 == 'setQuickAskPinned' && c.$2?['pinned'] == true,
        ),
        isTrue,
      );
      hostCalls.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isFalse);

      await tester.tap(_qaIconBtn(BistreUiIcon.exportIcon));
      await tester.pump();
      expect(
        hostCalls.any(
          (c) =>
              c.$1 == 'openInMainWindow' &&
              c.$2?['threadId'] == ctrl.activeThread?.id,
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'QuickAskScreen mounts ComposerNotice and ComposerBackoffNotice cleanly at 360x320',
    (tester) async {
      String? copiedClipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedClipboard = (call.arguments as Map?)?['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final (:gw, :l10n, :ctrl) = await _bootQuickAskCtrl();
      final tid = ctrl.activeThread!.id;
      gw.seedNode(threadId: tid, role: 'user', content: 'Check error');
      await ctrl.selectThread(tid);
      await _pumpQuickAsk(
        tester,
        l10n: l10n,
        ctrl: ctrl,
        size: const Size(360, 320),
      );

      gw.emit(
        DiagnosticRaisedEvent(
          threadId: tid,
          key: 'diag.run.backoff_waiting',
          detailCode:
              'retry_in_ms=4000;attempt=1;reason=diag.provider.rate_limited',
        ),
      );
      await pumpFrames(tester, 2);
      expect(tester.takeException(), isNull);
      expect(find.byType(ComposerBackoffNotice), findsOneWidget);

      gw.emit(
        DiagnosticRaisedEvent(threadId: tid, key: 'diag.provider.rate_limited'),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(ComposerNotice), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.chatActionRegenerate)), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.chatFixSwitchModel)), findsOneWidget);

      final copyBtn = find.text(l10n.t(L10nKey.chatFixCopyDetails));
      await tester.ensureVisible(copyBtn);
      await tester.pumpAndSettle();
      await tester.tap(copyBtn);
      await tester.pump();
      expect(
        copiedClipboard,
        contains('diagnostic=diag.provider.rate_limited'),
      );
      expect(tester.takeException(), isNull);

      final dismissBtn = find
          .bySemanticsLabel(l10n.t(L10nKey.shellDismiss))
          .last;
      await tester.ensureVisible(dismissBtn);
      await tester.pumpAndSettle();
      await tester.tap(dismissBtn);
      await tester.pumpAndSettle();
      expect(find.byType(ComposerNotice), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'QuickAskScreen ComposerNotice hands off Settings and Studio fix links to main window',
    (tester) async {
      final hostCalls = _recordHostCalls();
      final (:gw, :l10n, :ctrl) = await _bootQuickAskCtrl();
      final tid = ctrl.activeThread!.id;
      await _pumpQuickAsk(tester, l10n: l10n, ctrl: ctrl);

      gw.emit(
        DiagnosticRaisedEvent(threadId: tid, key: 'diag.provider.auth_failed'),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.t(L10nKey.chatFixSwitchModel)));
      await tester.pumpAndSettle();
      expect(find.byType(ModelPickerPopover), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      await tester.tap(find.text(l10n.t(L10nKey.settingsTabProviders)));
      await tester.pump();
      expect(ctrl.settingsOpen, isFalse);
      expect(
        hostCalls.any(
          (c) => c.$1 == 'openInMainWindow' && c.$2?['threadId'] == tid,
        ),
        isTrue,
      );
      hostCalls.clear();

      gw.emit(
        DiagnosticRaisedEvent(
          threadId: tid,
          key: 'diag.run.indeterminate_halt',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.t(L10nKey.chatFixReviewRun)));
      await tester.pump();
      expect(ctrl.studioPaneOpen, isFalse);
      expect(
        hostCalls.any(
          (c) => c.$1 == 'openInMainWindow' && c.$2?['threadId'] == tid,
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'QuickAskScreen attaches picked files and screenshots and reports capture failure',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_test_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final sampleFile = File('${tmpDir.path}/notes.txt')
        ..writeAsStringSync('log content');
      Uint8List? nextScreenshot = _kTinyPng;
      final (:l10n, :ctrl, gw: _) = await _bootQuickAskCtrl(
        dataDir: tmpDir.path,
      );
      await _pumpQuickAsk(
        tester,
        l10n: l10n,
        ctrl: ctrl,
        onPickLocalFile: () async => ctrl.attachLocalFile(sampleFile.path),
        onCaptureScreenshot: () async => nextScreenshot,
      );

      await tester.tap(_qaIconBtn(BistreUiIcon.paperclip));
      await tester.pumpAndSettle();
      expect(ctrl.attachments.length, 1);
      expect(find.text('notes.txt'), findsOneWidget);

      final screenshotAttached = Completer<void>();
      void onCtrlChange() {
        if (ctrl.attachments.length >= 2 && !screenshotAttached.isCompleted) {
          screenshotAttached.complete();
        }
      }

      ctrl.addListener(onCtrlChange);
      addTearDown(() => ctrl.removeListener(onCtrlChange));

      await tester.tap(_qaIconBtn(BistreUiIcon.eye));
      for (var i = 0; i < 50 && !screenshotAttached.isCompleted; i++) {
        await tester.pump();
        await tester.runAsync(
          () => screenshotAttached.future.timeout(
            const Duration(milliseconds: 10),
            onTimeout: () {},
          ),
        );
      }
      await tester.pumpAndSettle();
      expect(ctrl.toast.value?.key, isNull);
      expect(ctrl.attachments.length, 2);
      expect(
        ctrl.attachments.any((a) => a.name.startsWith('screenshot_')),
        isTrue,
      );

      nextScreenshot = null;
      await tester.tap(_qaIconBtn(BistreUiIcon.eye));
      await tester.pumpAndSettle();
      expect(
        find.text(l10n.t(L10nKey.quickAskScreenshotFailed)),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'BistreQuickAskApp attaches dropped files and decodes screenshot payloads',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_drop_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final dropped = File('${tmpDir.path}/report.log')
        ..writeAsStringSync('trace');
      final (:l10n, :ctrl, gw: _) = await _bootQuickAskCtrl();
      tester.view.physicalSize = const Size(420, 380);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        BistreQuickAskApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      const codec = StandardMethodCodec();
      final msg = codec.encodeMethodCall(
        MethodCall('onFilesDropped', <String>[dropped.path]),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'bistre/desktop_host',
        msg,
        (_) {},
      );
      await tester.pumpAndSettle();

      expect(ctrl.attachments.length, 1);
      expect(find.text('report.log'), findsOneWidget);
      expect(
        BistreQuickAskHost.decodeScreenshotPayload(_kTinyPng),
        equals(_kTinyPng),
      );
      expect(
        BistreQuickAskHost.decodeScreenshotPayload(base64Encode(_kTinyPng)),
        equals(_kTinyPng),
      );
      expect(
        BistreQuickAskHost.decodeScreenshotPayload('not-valid-base64!!!'),
        isNull,
      );
      expect(
        BistreQuickAskHost.decodeScreenshotPayload(
          Uint8List(kMaxPastedImageBytes + 1),
        ),
        isNull,
      );
    },
  );

  test('QuickAskWindowBounds supports X11/Windows, omits x/y on Wayland, and parses Linux hotkey status', () {
    const winBounds = QuickAskWindowBounds(
      x: 180,
      y: 90,
      width: 520,
      height: 460,
    );
    expect((winBounds.x, winBounds.y), (180, 90));
    final parsedWin = QuickAskWindowBounds.tryParseJson(
      winBounds.toJsonString(),
    );
    expect(parsedWin, winBounds);
    expect(parsedWin!.toHostMap(), <String, Object>{
      'width': 520,
      'height': 460,
      'x': 180,
      'y': 90,
    });

    const waylandBounds = QuickAskWindowBounds(width: 480, height: 420);
    final parsedWayland = QuickAskWindowBounds.tryParseJson(
      waylandBounds.toJsonString(),
    );
    expect(parsedWayland, waylandBounds);
    expect(parsedWayland!.toHostMap().containsKey('x'), isFalse);
    expect(parsedWayland.toHostMap().containsKey('y'), isFalse);
    expect(
      QuickAskWindowBounds.tryParseMap(<String, Object?>{
        'width': 200,
        'height': 200,
      }),
      isNull,
    );

    ({bool refused, bool unsupported})? parse(String json) =>
        BistreQuickAskHost.parseLinuxHotkeyStatusJson(
          json,
          expectedCombo: 'Ctrl+Alt+B',
        );
    expect(parse('{"combo":"Ctrl+Alt+B","status":"active"}'), (
      refused: false,
      unsupported: false,
    ));
    expect(parse('{"combo":"Ctrl+Alt+B","status":"refused"}'), (
      refused: true,
      unsupported: false,
    ));
    expect(parse('{"combo":"Ctrl+Alt+B","status":"unsupported"}'), (
      refused: false,
      unsupported: true,
    ));
    expect(parse('{"combo":"Ctrl+Alt+K","status":"refused"}'), isNull);
  });

  testWidgets(
    'main window handoff selects exact thread and Linux settings shows unsupported notice',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final mainChat = gw.seedThread(title: 'Main Chat', updatedAtMs: 1000);
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        ctrl.openSettingsAt(SettingsTab.appearance, sectionKey: 'shortcuts');
        await tester.pumpAndSettle();
        BistreQuickAskHost.quickEntryUnsupported.value = true;
        await tester.pumpAndSettle();
        final unsupported = find.text(
          s.t(L10nKey.shortcutsQuickEntryUnsupported),
        );
        await tester.scrollUntilVisible(
          unsupported,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
        expect(unsupported, findsOneWidget);

        final quickThread = gw.seedThread(
          title: 'Quick Question',
          updatedAtMs: 2000,
        );
        gw.seedNode(
          threadId: quickThread.id,
          role: 'user',
          content: 'Explain Rust Pin',
        );
        expect(ctrl.activeThread?.id, mainChat.id);

        BistreQuickAskHost.handleHostCall(
          MethodCall('onOpenThreadFromQuickAsk', <String, Object?>{
            'threadId': quickThread.id,
          }),
        );
        await tester.pumpAndSettle();
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.activeThread?.id, quickThread.id);
      });
    },
  );
}
