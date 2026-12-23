import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_app.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_window_bounds.dart';
import 'package:bistre_app/platform/quick_ask_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

void registerQuickAskTests() {
  testWidgets(
    'QuickAskScreen never auto-reads clipboard, attaches on click, pins, escapes, and hands off',
    (tester) async {
      tester.view.physicalSize = const Size(480, 440);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final hostCalls = <(String, Map<String, Object?>?)>[];
      BistreQuickAskHost.debugInvokeOverride = (method, args) async {
        hostCalls.add((method, args));
        return true;
      };
      addTearDown(() => BistreQuickAskHost.debugInvokeOverride = null);
      var clipboardReads = 0;
      String? clipText = 'Snippet from clipboard';
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final l10n = loadShellCatalogs();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
        translateKey: l10n.t,
      );
      addTearDown(ctrl.dispose);
      await ctrl.bootstrap('memory');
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
                  onReadClipboardAttachments: () async {
                    clipboardReads++;
                    return (files: const <String>[], png: null);
                  },
                  onReadClipboardText: () async => clipText,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Finder iconBtn(BistreUiIcon icon) => find.byWidgetPredicate(
        (w) => w is BistreIconButton && w.icon == icon,
      );

      expect(clipboardReads, 0);
      await tester.tap(iconBtn(BistreUiIcon.paperclip));
      await tester.pumpAndSettle();
      expect(clipboardReads, 1);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'Snippet from clipboard',
      );
      clipText = '';
      await tester.tap(iconBtn(BistreUiIcon.paperclip));
      await tester.pumpAndSettle();
      expect(clipboardReads, 2);
      expect(find.text(l10n.t(L10nKey.quickAskClipboardEmpty)), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(hostCalls.any((c) => c.$1 == 'hideQuickAskWindow'), isTrue);
      hostCalls.clear();

      await tester.tap(iconBtn(BistreUiIcon.pin));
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

      await tester.tap(iconBtn(BistreUiIcon.exportIcon));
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

    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"active"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: false, unsupported: false),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"refused"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: true, unsupported: false),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+B","status":"unsupported"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      (refused: false, unsupported: true),
    );
    expect(
      BistreQuickAskHost.parseLinuxHotkeyStatusJson(
        '{"combo":"Ctrl+Alt+K","status":"refused"}',
        expectedCombo: 'Ctrl+Alt+B',
      ),
      isNull,
    );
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

  testWidgets(
    'buildQuickAskAttachmentChip wraps remove control in TapTargetExpander(minTapTarget) and adjacent chips hit-test cleanly',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        final removed = <String>[];
        await pumpFresh(
          tester,
          Builder(
            builder: (context) {
              final theme = BistreTheme.of(context);
              return Center(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    buildQuickAskAttachmentChip(
                      theme,
                      name: 'first.png',
                      onRemove: () => removed.add('first.png'),
                    ),
                    buildQuickAskAttachmentChip(
                      theme,
                      name: 'second.png',
                      onRemove: () => removed.add('second.png'),
                    ),
                  ],
                ),
              );
            },
          ),
          size: const Size(420, 120),
        );

        final expanders = find.byType(TapTargetExpander);
        expect(expanders, findsNWidgets(2));
        for (final exp in tester.widgetList<TapTargetExpander>(expanders)) {
          expect(exp.minSize, minTapTarget);
          expect(exp.minSize, greaterThanOrEqualTo(24.0));
        }

        final closeButtons = find.byType(BistreInteractive);
        expect(closeButtons, findsNWidgets(2));
        final firstBounds = tester.getSemantics(expanders.first).rect;
        expect(firstBounds.width, greaterThanOrEqualTo(minTapTarget));
        expect(firstBounds.height, greaterThanOrEqualTo(minTapTarget));

        final firstCenter = tester.getCenter(closeButtons.first);
        final secondCenter = tester.getCenter(closeButtons.last);
        expect(
          (secondCenter - firstCenter).distance,
          greaterThanOrEqualTo(24.0),
        );

        // Tap outside the 12x12 glyph within the expanded 24x24 hit area of chip 1.
        await tester.tapAt(firstCenter + const Offset(0, 10));
        await tester.pump();
        expect(removed, <String>['first.png']);

        // Tap outside the 12x12 glyph within the expanded 24x24 hit area of chip 2.
        await tester.tapAt(secondCenter + const Offset(0, -10));
        await tester.pump();
        expect(removed, <String>['first.png', 'second.png']);
      } finally {
        handle.dispose();
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'buildQuickAskAttachmentChip expands hit area to 48 dp on touch platforms',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await pumpFresh(
          tester,
          Builder(
            builder: (context) => buildQuickAskAttachmentChip(
              BistreTheme.of(context),
              name: 'photo.png',
              onRemove: () {},
            ),
          ),
          size: const Size(320, 120),
        );
        final expander = find.byType(TapTargetExpander);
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
      await ctrl.bootstrap('memory');

      await tester.pumpWidget(
        BistreQuickAskApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      BuildContext screenContext() =>
          tester.element(find.byType(QuickAskScreen));
      expect(MediaQuery.of(screenContext()).disableAnimations, isFalse);

      // Unchanged (AppAppearance, highContrast) reuses the cached BistreThemeData instance.
      final initialTheme = BistreTheme.of(screenContext());
      l10n.setLocale('vi');
      await tester.pump();
      expect(identical(BistreTheme.of(screenContext()), initialTheme), isTrue);

      // In-app Reduce Motion enables MediaQuery.disableAnimations inside Quick Ask.
      await ctrl.updateSettings(
        ctrl.settings.copyWith(reduceMotionOverride: true),
      );
      await tester.pump();
      expect(MediaQuery.of(screenContext()).disableAnimations, isTrue);

      // OS High Contrast updates rebuild Quick Ask and resolve a high-contrast theme.
      final beforeHighContrast = BistreTheme.of(screenContext());
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(highContrast: true);
      await tester.pump();
      final highContrastTheme = BistreTheme.of(screenContext());
      expect(identical(highContrastTheme, beforeHighContrast), isFalse);
      expect(highContrastTheme.borderHairline.a, greaterThanOrEqualTo(0.65));
    },
  );
}
