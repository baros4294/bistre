import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart'
    show buildComposerAttachmentChip;
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart'
    show ComposerBackoffNotice;
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_app.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_context_popover.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'quick_ask_capture_cases.dart';
import 'support/fake_context.dart' show testHealth;
import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

Finder qaIconBtn(BistreUiIcon icon) =>
    find.byWidgetPredicate((w) => w is BistreIconButton && w.icon == icon);

Future<void> pumpQuickAsk(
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
bootQuickAskCtrl({String dataDir = 'memory'}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final l10n = loadShellCatalogs();
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
    translateKey: l10n.t,
  );
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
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
      final (:gw, :l10n, :ctrl) = await bootQuickAskCtrl();
      await pumpQuickAsk(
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
      await tester.tap(qaIconBtn(BistreUiIcon.copy));
      await tester.pumpAndSettle();
      expect(clipboardReads, 1);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'Snippet from clipboard',
      );
      clipText = '';
      await tester.tap(qaIconBtn(BistreUiIcon.copy));
      await tester.pumpAndSettle();
      expect(clipboardReads, 2);
      expect(find.text(l10n.t(L10nKey.quickAskClipboardEmpty)), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isTrue);
      hostCalls.clear();

      await tester.tap(qaIconBtn(BistreUiIcon.pin));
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

      await tester.tap(qaIconBtn(BistreUiIcon.exportIcon));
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
      final (:gw, :l10n, :ctrl) = await bootQuickAskCtrl();
      final tid = ctrl.activeThread!.id;
      gw.seedNode(threadId: tid, role: 'user', content: 'Check error');
      await ctrl.selectThread(tid);
      await pumpQuickAsk(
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
      final (:gw, :l10n, :ctrl) = await bootQuickAskCtrl();
      final tid = ctrl.activeThread!.id;
      await pumpQuickAsk(tester, l10n: l10n, ctrl: ctrl);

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

  registerQuickAskCaptureTests();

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

  test('UiDisplayPrefs alert toggles default true and formatDesktopAlertBody respects masking', () {
    const defaults = UiDisplayPrefs();
    expect(defaults.desktopNotifyOnApproval, isTrue);
    expect(defaults.desktopNotifyOnFailure, isTrue);
    final roundTrip = UiDisplayPrefs.fromJson(
      defaults
          .copyWith(
            desktopNotifyOnApproval: false,
            desktopNotifyOnFailure: false,
          )
          .toJson(),
    );
    expect(roundTrip.desktopNotifyOnApproval, isFalse);
    expect(roundTrip.desktopNotifyOnFailure, isFalse);
    expect(UiDisplayPrefs.fromJson(const {}).desktopNotifyOnApproval, isTrue);
    expect(UiDisplayPrefs.fromJson(const {}).desktopNotifyOnFailure, isTrue);

    expect(
      BistreQuickAskHost.formatDesktopAlertBody(
        kind: 'approval',
        threadTitle: 'Secret Plan',
        masked: false,
        detail: 'run_shell',
      ),
      'Secret Plan - run_shell',
    );
    final maskedApproval = BistreQuickAskHost.formatDesktopAlertBody(
      kind: 'approval',
      threadTitle: 'Secret Plan',
      masked: true,
      detail: 'run_shell --token=xyz',
    );
    expect(maskedApproval, 'Tool approval needed');
    expect(maskedApproval.contains('Secret Plan'), isFalse);
    expect(maskedApproval.contains('run_shell'), isFalse);
    expect(
      BistreQuickAskHost.formatDesktopAlertBody(
        kind: 'failure',
        threadTitle: 'Secret Plan',
        masked: true,
      ),
      'Run failed',
    );
  });

  testWidgets(
    'unfocused approval and failure alerts set urgency, deduplicate diagnostics, and honor toggles',
    (tester) async {
      const channel = MethodChannel('bistre/desktop_host');
      var focused = false;
      final urgentCalls = <bool>[];
      final notifications = <Map<String, Object?>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'isWindowFocused') return focused;
            if (call.method == 'setWindowUrgent') {
              urgentCalls.add((call.arguments as Map)['urgent'] as bool);
              return true;
            }
            return null;
          });
      BistreDesktopHost.debugLinuxHostCallOverride = (action, args) async {
        if (action == 'notify') notifications.add(args);
        return true;
      };
      addTearDown(() {
        BistreDesktopHost.debugLinuxHostCallOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = gw.seedThread(title: 'Deploy Script', updatedAtMs: 1000);
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        gw
          ..emit(RunStartedEvent(threadId: chat.id, nodeId: 'n1'))
          ..emit(
            ToolApprovalRequestedEvent(
              threadId: chat.id,
              runId: 'r1',
              callId: 'c1',
              toolName: 'run_shell',
              argumentsJson: '{"cmd":"rm -rf /tmp/x"}',
              riskTier: 'high',
            ),
          );
        await tester.pump();
        expect(urgentCalls, [true]);
        expect(notifications.length, 1);
        expect(notifications.single['urgency'], 'critical');
        expect(notifications.single['body'], 'Deploy Script - run_shell');

        notifications.clear();
        urgentCalls.clear();
        gw
          ..emit(
            RunFinishedEvent(
              threadId: chat.id,
              nodeId: 'n1',
              cancelled: false,
              failed: true,
            ),
          )
          ..emit(
            DiagnosticRaisedEvent(
              threadId: chat.id,
              key: 'diag.provider.unreachable',
            ),
          );
        await tester.pump();
        expect(notifications.length, 1);
        expect(notifications.single['urgency'], 'critical');
        expect(notifications.single['body'], 'Deploy Script - Run failed');

        notifications.clear();
        await ctrl.saveUiPrefs(
          ctrl.uiPrefs.copyWith(
            desktopNotifyOnApproval: false,
            desktopNotifyOnFailure: false,
          ),
          quiet: true,
        );
        gw
          ..emit(RunStartedEvent(threadId: chat.id, nodeId: 'n2'))
          ..emit(
            ToolApprovalRequestedEvent(
              threadId: chat.id,
              runId: 'r2',
              callId: 'c2',
              toolName: 'run_shell',
              argumentsJson: '{}',
              riskTier: 'high',
            ),
          )
          ..emit(
            RunFinishedEvent(
              threadId: chat.id,
              nodeId: 'n2',
              cancelled: false,
              failed: true,
            ),
          );
        await tester.pump();
        expect(notifications, isEmpty);

        focused = true;
        await ctrl.saveUiPrefs(
          ctrl.uiPrefs.copyWith(
            desktopNotifyOnApproval: true,
            desktopNotifyOnFailure: true,
          ),
          quiet: true,
        );
        gw
          ..emit(RunStartedEvent(threadId: chat.id, nodeId: 'n3'))
          ..emit(
            RunFinishedEvent(
              threadId: chat.id,
              nodeId: 'n3',
              cancelled: false,
              failed: true,
            ),
          );
        await tester.pump();
        expect(notifications, isEmpty);
      });
    },
  );

  testWidgets(
    'QuickAskScreen attachment chips wrap remove control in TapTargetExpander(minTapTarget) and hit-test cleanly',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_chip_');
        addTearDown(() => tmpDir.deleteSync(recursive: true));
        final f1 = File('${tmpDir.path}/first.png')..writeAsBytesSync([1, 2]);
        final f2 = File('${tmpDir.path}/second.png')..writeAsBytesSync([3, 4]);
        final (:l10n, :ctrl, gw: _) = await bootQuickAskCtrl(
          dataDir: tmpDir.path,
        );
        ctrl
          ..attachLocalFile(f1.path)
          ..attachLocalFile(f2.path);
        await pumpFresh(
          tester,
          BistreLocalizations(
            controller: l10n,
            child: ListenableBuilder(
              listenable: ctrl,
              builder: (context, _) {
                final theme = BistreTheme.of(context);
                return Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      for (final att in ctrl.attachments)
                        buildComposerAttachmentChip(theme, l10n, ctrl, att),
                    ],
                  ),
                );
              },
            ),
          ),
          size: const Size(420, 120),
        );

        final closeButtons = find.byType(BistreIconButton);
        expect(closeButtons, findsNWidgets(2));
        final expanders = find.descendant(
          of: closeButtons,
          matching: find.byType(TapTargetExpander),
        );
        expect(expanders, findsNWidgets(2));
        for (final exp in tester.widgetList<TapTargetExpander>(expanders)) {
          expect(exp.minSize, minTapTarget);
          expect(exp.minSize, greaterThanOrEqualTo(24.0));
        }

        final firstBounds = tester.getSemantics(expanders.first).rect;
        expect(firstBounds.width, greaterThanOrEqualTo(minTapTarget));
        expect(firstBounds.height, greaterThanOrEqualTo(minTapTarget));

        final firstCenter = tester.getCenter(closeButtons.first);
        final secondCenter = tester.getCenter(closeButtons.last);
        expect(
          (secondCenter - firstCenter).distance,
          greaterThanOrEqualTo(24.0),
        );

        // Tap outside the 18x18 close button within the expanded 24x24 hit area of chip 1.
        await tester.tapAt(firstCenter + const Offset(0, 10));
        await tester.pump();
        expect(ctrl.attachments.map((a) => a.name).toList(), <String>[
          'second.png',
        ]);

        // Tap outside the 18x18 close button within the expanded 24x24 hit area of chip 2.
        final remainingCenter = tester.getCenter(closeButtons.first);
        await tester.tapAt(remainingCenter + const Offset(0, -10));
        await tester.pump();
        expect(ctrl.attachments, isEmpty);
      } finally {
        handle.dispose();
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'QuickAskScreen attachment chip remove control expands hit area to 48 dp on touch platforms',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        final (:l10n, :ctrl, gw: _) = await bootQuickAskCtrl();
        const att = ComposerAttachment(
          id: 'att-1',
          name: 'photo.png',
          mimeType: 'image/png',
          path: '/tmp/photo.png',
          isImage: true,
        );
        await pumpFresh(
          tester,
          BistreLocalizations(
            controller: l10n,
            child: Builder(
              builder: (context) => buildComposerAttachmentChip(
                BistreTheme.of(context),
                l10n,
                ctrl,
                att,
              ),
            ),
          ),
          size: const Size(320, 120),
        );
        final expander = find.descendant(
          of: find.byType(BistreIconButton),
          matching: find.byType(TapTargetExpander),
        );
        expect(tester.widget<TapTargetExpander>(expander).minSize, 48.0);
        final bounds = tester.getSemantics(expander).rect;
        expect(bounds.width, greaterThanOrEqualTo(48.0));
        expect(bounds.height, greaterThanOrEqualTo(48.0));
      } finally {
        handle.dispose();
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'BistreQuickAskApp applies reduceMotion, rebuilds on OS high contrast, and caches resolved theme',
    (tester) async {
      tester.view.physicalSize = const Size(480, 440);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      final (:l10n, :ctrl, gw: _) = await bootQuickAskCtrl();

      await tester.pumpWidget(
        BistreQuickAskApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      BuildContext screenContext() =>
          tester.element(find.byType(QuickAskScreen));
      expect(MediaQuery.of(screenContext()).disableAnimations, isFalse);

      final initialTheme = BistreTheme.of(screenContext());
      l10n.setLocale('vi');
      await tester.pump();
      expect(identical(BistreTheme.of(screenContext()), initialTheme), isTrue);

      await ctrl.updateSettings(
        ctrl.settings.copyWith(reduceMotionOverride: true),
      );
      await tester.pump();
      expect(MediaQuery.of(screenContext()).disableAnimations, isTrue);

      final beforeHighContrast = BistreTheme.of(screenContext());
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(highContrast: true);
      await tester.pump();
      final highContrastTheme = BistreTheme.of(screenContext());
      expect(identical(highContrastTheme, beforeHighContrast), isFalse);
      expect(highContrastTheme.borderHairline.a, greaterThanOrEqualTo(0.65));
    },
  );

  testWidgets(
    'QuickAskScreen opens AttachmentViewerModal, TurnDetailsModal, and focuses composer on Plan Revise',
    (tester) async {
      final hostCalls = _recordHostCalls();
      final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_modals_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final sentFile = File('${tmpDir.path}/notes.txt')
        ..writeAsStringSync('Sent attachment body');
      final (:gw, :l10n, :ctrl) = await bootQuickAskCtrl(dataDir: tmpDir.path);
      final tid = ctrl.activeThread!.id;
      final u = gw.seedNode(
        threadId: tid,
        role: 'user',
        content: 'Check this note',
        attachments: <EngineNodeAttachment>[
          EngineNodeAttachment(
            name: 'notes.txt',
            mimeType: 'text/plain',
            sizeBytes: 20,
            blobRelPath: sentFile.path,
          ),
        ],
      );
      final a = gw.seedNode(
        threadId: tid,
        parentId: u.id,
        role: 'assistant',
        content: 'Here is the plan.',
        meta: const {
          'input_tokens': 120,
          'output_tokens': 45,
          'model': 'test-chat-model',
        },
      );
      final call = gw.seedNode(
        threadId: tid,
        parentId: a.id,
        role: 'assistant',
        content: '',
        meta: const {
          'tool_calls': [
            {
              'call_id': 'plan-1',
              'name': 'exit_plan_mode',
              'arguments_json':
                  '{"title":"WAL Plan","summary":"Enable busy timeout."}',
            },
          ],
        },
      );
      gw.seedNode(
        threadId: tid,
        parentId: call.id,
        role: 'tool',
        content: 'Plan ready',
        meta: const {
          'tool_result': {'call_id': 'plan-1', 'name': 'exit_plan_mode'},
        },
      );
      await ctrl.selectThread(tid);
      await pumpQuickAsk(
        tester,
        l10n: l10n,
        ctrl: ctrl,
        size: const Size(520, 820),
      );

      final sentAtt = find.bySemanticsLabel('notes.txt');
      await tester.ensureVisible(sentAtt);
      await tester.tap(sentAtt);
      await tester.pumpAndSettle();
      expect(find.byType(AttachmentViewerModal), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(AttachmentViewerModal), findsNothing);
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isFalse);

      final assistantText = find.text('Here is the plan.');
      final hover = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(hover.removePointer);
      await hover.addPointer(location: Offset.zero);
      await hover.moveTo(tester.getCenter(assistantText));
      await tester.pumpAndSettle();

      final moreBtn = iconButtonByLabel(l10n.t(L10nKey.chatActionMore)).last;
      await tester.ensureVisible(moreBtn);
      await tester.tap(moreBtn);
      await tester.pumpAndSettle();
      final turnDetailsBtn = iconButtonByLabel(l10n.t(L10nKey.chatTurnDetails));
      await tester.ensureVisible(turnDetailsBtn);
      await tester.tap(turnDetailsBtn);
      await tester.pumpAndSettle();
      expect(find.byType(TurnDetailsModal), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(TurnDetailsModal), findsNothing);
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isFalse);

      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      expect(find.byType(PlanApprovalCard), findsOneWidget);
      final reviseBtn = find.text(l10n.t(L10nKey.planApprovalRevise));
      await tester.ensureVisible(reviseBtn);
      await tester.tap(reviseBtn);
      await tester.pump();
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
    },
  );

  testWidgets(
    'BistreQuickAskApp shows loading canvas, BootFailedPage on failed boot, and retries without main-window bounds',
    (tester) async {
      tester.view.physicalSize = const Size(480, 440);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final desktopCalls = <String>[];
      const desktopChannel = MethodChannel('bistre/desktop_host');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(desktopChannel, (call) async {
            desktopCalls.add(call.method);
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(desktopChannel, null),
      );
      final quickAskCalls = _recordHostCalls();

      var initAttempts = 0;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..settings = const EngineSettings(
          activeProviderId: 'openai',
          activeModelId: kTestChatModel,
          windowBoundsJson: '{"x":100,"y":80,"width":1200,"height":800}',
        )
        ..kvMeta[kQuickAskBoundsKvKey] = const QuickAskWindowBounds(
          x: 200,
          y: 120,
          width: 480,
          height: 440,
        ).toJsonString();
      gw.on<EngineHealth>('init', (_) {
        initAttempts++;
        if (initAttempts == 1) {
          throw StateError('diag.storage.unavailable: first failure');
        }
        if (initAttempts == 2) {
          throw StateError('diag.daemon.unavailable: second failure');
        }
        return testHealth(gw);
      });

      final l10n = loadShellCatalogs();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
        translateKey: l10n.t,
      );
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await tester.pumpWidget(
        BistreQuickAskApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pump();
      expect(ctrl.bootState, BootState.loading);
      expect(find.byType(QuickAskScreen), findsNothing);
      expect(find.byType(BootFailedPage), findsNothing);

      await ctrl.bootstrap(
        'memory',
        deferPostBoot: true,
        restoreMainWindowBounds: false,
      );
      await tester.pumpAndSettle();

      expect(ctrl.bootState, BootState.failed);
      expect(find.byType(BootFailedPage), findsOneWidget);
      expect(find.byType(QuickAskScreen), findsNothing);
      final firstPage = tester.widget<BootFailedPage>(
        find.byType(BootFailedPage),
      );
      expect(firstPage.diagnosticKey, 'diag.storage.unavailable');
      expect(firstPage.diagnosticDetail, contains('first failure'));
      expect(firstPage.bootDataDir, 'memory');

      await tester.tap(find.text(l10n.t(L10nKey.bootTryAgain)));
      await tester.pumpAndSettle();

      expect(initAttempts, 2);
      expect(ctrl.bootState, BootState.failed);
      expect(find.byType(BootFailedPage), findsOneWidget);
      final secondPage = tester.widget<BootFailedPage>(
        find.byType(BootFailedPage),
      );
      expect(secondPage.diagnosticKey, 'diag.daemon.unavailable');
      expect(secondPage.diagnosticDetail, contains('second failure'));
      expect(secondPage.bootDataDir, 'memory');

      await tester.tap(find.text(l10n.t(L10nKey.bootTryAgain)));
      await tester.pumpAndSettle();

      expect(initAttempts, 3);
      expect(ctrl.bootState, BootState.ready);
      expect(find.byType(BootFailedPage), findsNothing);
      expect(find.byType(QuickAskScreen), findsOneWidget);
      expect(desktopCalls.contains('setWindowBounds'), isFalse);
      expect(quickAskCalls.any((c) => c.$1 == 'setQuickAskBounds'), isTrue);
    },
  );

  testWidgets(
    'QuickAskScreen queues follow-ups on Enter while streaming and cancels only on Stop',
    (tester) async {
      final (:gw, :l10n, :ctrl) = await bootQuickAskCtrl();
      final tid = ctrl.activeThread!.id;
      final steeringItems = <EngineSteeringMessage>[];
      gw
        ..on<EngineSteeringMessage>('enqueueSteering', (call) {
          final msg = EngineSteeringMessage(
            id: 'steer-${steeringItems.length + 1}',
            threadId: call.named['threadId']! as String,
            content: call.named['content']! as String,
            lane: call.named['lane'] as String? ?? 'steer',
            status: 'pending',
            createdAtMs: ++gw.clock,
          );
          steeringItems.add(msg);
          return msg;
        })
        ..on<List<EngineSteeringMessage>>(
          'listPendingSteering',
          (_) => List<EngineSteeringMessage>.of(steeringItems),
        );
      await pumpQuickAsk(tester, l10n: l10n, ctrl: ctrl);

      gw.emit(RunStartedEvent(threadId: tid, nodeId: 'stream-1'));
      await tester.pump();
      expect(ctrl.isStreaming, isTrue);

      await tester.enterText(find.byType(EditableText), 'Check timeout flag');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpFrames(tester, 4);

      expect(gw.callsTo('cancelActiveRun'), isEmpty);
      final queued = gw.callsTo('enqueueSteering').toList();
      expect(queued.length, 1);
      expect(queued.single.named['lane'], 'follow_up');
      expect(queued.single.named['content'], 'Check timeout flag');
      expect(
        find.text(
          l10n.t(L10nKey.quickAskQueuedItem, {'text': 'Check timeout flag'}),
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('quick_ask_stop_button')));
      await pumpFrames(tester, 4);
      expect(gw.callsTo('cancelActiveRun').length, 1);
    },
  );

  testWidgets(
    'QuickAskScreen context popover targets projects, switches Act/Plan and recent threads, and sends captures to main',
    (tester) async {
      final hostCalls = _recordHostCalls();
      final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_ctx_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final sampleFile = File('${tmpDir.path}/clip.txt')
        ..writeAsStringSync('snippet');
      final (:gw, :l10n, :ctrl) = await bootQuickAskCtrl(dataDir: tmpDir.path);
      gw.on<List<EngineProject>>(
        'listProjects',
        (_) => const [EngineProject(id: 'proj-core', name: 'Bistre Core')],
      );
      await ctrl.loadProjects();
      final recent = gw.seedThread(title: 'WAL timeout notes', updatedAtMs: 5);
      await ctrl.selectThread(ctrl.activeThread!.id);
      await pumpQuickAsk(tester, l10n: l10n, ctrl: ctrl);

      await tester.tap(find.byKey(const ValueKey('quick_ask_context_pill')));
      await tester.pumpAndSettle();
      expect(find.byType(QuickAskContextPopover), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('quick_ask_mode_plan')));
      await tester.pumpAndSettle();
      expect(ctrl.activeThread?.mode, 'plan');

      await tester.tap(
        find.byKey(const ValueKey('quick_ask_project_proj-core')),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      await tester.tap(qaIconBtn(BistreUiIcon.newChat));
      await tester.pumpAndSettle();
      expect(gw.callsTo('createThread').last.named['projectId'], 'proj-core');

      await tester.tap(find.byKey(const ValueKey('quick_ask_context_pill')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('quick_ask_recent_${recent.id}')));
      await tester.pumpAndSettle();
      expect(ctrl.activeThread?.id, recent.id);

      await tester.enterText(find.byType(EditableText), 'Quote for main');
      ctrl.attachLocalFile(sampleFile.path);
      await tester.pump();
      await tester.tap(qaIconBtn(BistreUiIcon.reply));
      await tester.pumpAndSettle();

      final sendCall = hostCalls
          .where((c) => c.$1 == 'sendToActiveMainChat')
          .single;
      expect(sendCall.$2?['text'], 'Quote for main');
      expect(sendCall.$2?['attachmentPaths'], <String>[sampleFile.path]);
      expect(find.text(l10n.t(L10nKey.quickAskSentToMain)), findsOneWidget);
    },
  );

  testWidgets(
    'main shell listener receives Quick Ask capture payload without switching active thread',
    (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('bistre_qa_main_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final captured = File('${tmpDir.path}/quote.txt')
        ..writeAsStringSync('body');
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final mainChat = gw.seedThread(title: 'Main Chat', updatedAtMs: 1000);
      gw.seedThread(title: 'Other Chat', updatedAtMs: 2000);
      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.selectThread(mainChat.id);
        await tester.pumpAndSettle();
        expect(ctrl.activeThread?.id, mainChat.id);

        BistreQuickAskHost.handleHostCall(
          MethodCall('onCaptureFromQuickAsk', <String, Object?>{
            'text': '> Quoted passage',
            'attachmentPaths': <String>[captured.path],
          }),
        );
        await tester.pumpAndSettle();

        expect(ctrl.activeThread?.id, mainChat.id);
        expect(ctrl.draftInsert?.text, '> Quoted passage');
        expect(ctrl.attachments.map((a) => a.name).toList(), <String>[
          'quote.txt',
        ]);
      });
    },
  );
}
