import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/layout/bistre_safe_area.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/settings/agent/mcp_permission_helpers.dart';
import 'package:bistre_app/features/settings/agent/mcp_server_row.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/shell/settings_error_banner.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/file_transfer_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled, wireOtaCheckGateway;
import '../support/test_helpers.dart';

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _txt(String s) => find.text(s);
Finder _sem(String s) => find.bySemanticsLabel(s);
Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
ScrollPosition _scrollPos(WidgetTester t) => t
    .state<ScrollableState>(
      _in(find.byType(ListView).first, find.byType(Scrollable)).first,
    )
    .position;

void main() {
  testWidgets(
    'Settings, sidebar, modals, toasts, and RTL cutouts respect safe areas',
    (t) async {
      t.view.padding = const FakeViewPadding(top: 44, bottom: 28);
      addTearDown(t.view.resetPadding);
      await withShell(t, layout: ShellLayout.phone, (s) async {
        Finder f(L10nKey k) => _txt(s.t(k));
        final c = s.controller;
        await pumpAct(t, c.openSettings);
        expect(
          t.getTopLeft(f(L10nKey.settingsTitle).first).dy,
          greaterThanOrEqualTo(44),
        );
        final upd = f(L10nKey.settingsTabUpdates);
        await t.scrollUntilVisible(
          upd,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await t.pumpAndSettle();
        expect(t.getBottomLeft(upd).dy, lessThanOrEqualTo(844.0 - 28.0));

        c.showToast(L10nKey.toastExported);
        await t.pumpAndSettle();
        expect(
          t.getTopLeft(f(L10nKey.toastExported)).dy,
          greaterThanOrEqualTo(44),
        );
        c
          ..dismissToast()
          ..closeSettings();
        await t.pumpAndSettle();

        await tapSettled(t, _sem(s.t(L10nKey.sidebarToggle)));
        final bar = find.byType(FolioSidebar);
        expect(
          t.getTopLeft(_in(bar, f(L10nKey.appTitle))).dy,
          greaterThanOrEqualTo(44),
        );
        expect(
          t.getBottomLeft(_in(bar, f(L10nKey.sidebarSettings))).dy,
          lessThanOrEqualTo(844.0 - 28.0),
        );

        await popRoute(t);
        c.toggleCommandPalette();
        await t.pumpAndSettle();
        final card = _in(
          find.byType(FolioModalBackdrop),
          find.byType(ConstrainedBox),
        ).first;
        expect(t.getTopLeft(card).dy, greaterThanOrEqualTo(44));
        expect(t.getBottomLeft(card).dy, lessThanOrEqualTo(844.0 - 28.0));
      });

      t.view.padding = const FakeViewPadding(
        top: 44,
        bottom: 28,
        left: 16,
        right: 32,
      );
      await withShell(t, layout: ShellLayout.phone, locale: 'ar', scale: 2.0, (
        s,
      ) async {
        await pumpAct(t, s.controller.openSettings);
        final title = _txt(s.t(L10nKey.settingsTitle)).first;
        expect(t.getTopLeft(title).dy, greaterThanOrEqualTo(44));
        expect(t.getTopRight(title).dx, lessThanOrEqualTo(390.0 - 32.0));
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Android Back steps through Settings sub-pages, sidebar, layers, and double-back exit',
    (t) async {
      var exits = 0;
      final m = t.binding.defaultBinaryMessenger;
      m.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        if (c.method == 'SystemNavigator.pop') exits++;
        return null;
      });
      addTearDown(
        () => m.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await withShell(t, layout: ShellLayout.phone, (s) async {
        Finder f(L10nKey k) => _txt(s.t(k));
        final c = s.controller;
        await pumpAct(t, c.openSettings);
        await tapSettled(t, f(L10nKey.settingsTabProviders));
        await tapSettled(t, _txt(c.providers.first.name).first);
        final adv = f(L10nKey.settingsProviderAdvancedTitle);
        await t.scrollUntilVisible(
          adv,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tapSettled(t, adv);
        expect(find.byType(ProviderAdvancedSubpage), findsOne);

        await popRoute(t);
        expect(find.byType(ProviderAdvancedSubpage), findsNothing);
        expect((c.settingsOpen, exits), (true, 0));

        await popRoute(t);
        expect(_txt(c.providers.first.name), findsWidgets);
        expect(c.settingsOpen, isTrue);

        await popRoute(t);
        expect(f(L10nKey.settingsTabAppearance), findsOne);
        expect(c.settingsOpen, isTrue);

        await popRoute(t);
        expect((c.settingsOpen, exits), (false, 0));

        await tapSettled(t, _sem(s.t(L10nKey.sidebarToggle)));
        expect(find.byType(FolioSidebar), findsOne);
        await popRoute(t);
        expect(find.byType(FolioSidebar), findsNothing);
        expect(exits, 0);

        await pumpAct(t, t.binding.handlePopRoute, false);
        expect(exits, 0);
        expect(f(L10nKey.toastBackAgainToExit), findsOne);
        await pumpAct(t, t.binding.handlePopRoute, false);
        expect(exits, 1);
      });

      await withShell(t, (s) async {
        final c = s.controller
          ..toggleInspector()
          ..toggleCommandPalette();
        await t.pumpAndSettle();
        expect((c.commandPaletteOpen, c.inspectorOpen), (true, true));
        await popRoute(t);
        expect((c.commandPaletteOpen, c.inspectorOpen), (false, true));
        await popRoute(t);
        expect(c.inspectorOpen, isFalse);
      });
    },
  );

  testWidgets(
    'SAF saveFileWith commits exports, discards failed writes, and pickLocalFile imports',
    (t) async {
      final (calls, pickedPath, setCommitOk, save) = setupSafMock(t);
      expect(
        await save((p) async {
          await File(p).writeAsString('{"ok":true}');
          return true;
        }),
        SaveFileResult.saved,
      );
      expect(calls, const ['saveLocalFile', 'commitSavedFile']);

      calls.clear();
      expect(await save((_) async => false), SaveFileResult.writeFailed);
      expect(calls, const ['saveLocalFile', 'discardSavedFile']);

      calls.clear();
      setCommitOk(false);
      expect(await save((_) async => true), SaveFileResult.commitFailed);
      expect(calls, const ['saveLocalFile', 'commitSavedFile']);

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.bootstrap('memory');
      final imported = await t.runAsync(() async {
        await File(pickedPath).writeAsString(await gw.exportSettingsJson());
        final chosen = await BistreDesktopHost.pickLocalFile(
          title: 'Import settings',
          filterLabel: 'JSON',
          filterSpec: '*.json',
        );
        expect(chosen, pickedPath);
        return ctrl.importSettingsFromFile(chosen!);
      });
      expect(imported, isTrue);
      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'InteractiveSidebarHost tracks 1:1 peek, reverses mid-drag, mirrors RTL, and obeys Reduce motion',
    (t) async {
      final ctrl = InteractiveSidebarController();
      addTearDown(ctrl.dispose);

      await pumpInteractiveSidebar(t, ctrl);
      expect((ctrl.progress, ctrl.isOpen), (0.0, false));

      final mid = await t.startGesture(const Offset(120, 400));
      await mid.moveBy(const Offset(100, 0));
      await t.pump();
      expect(ctrl.progress, closeTo(0.0, 0.001));
      await mid.up();

      final chat = find.byKey(const ValueKey('chat-pane'));
      final drag = await t.startGesture(const Offset(20, 400));
      await drag.moveBy(const Offset(100, 0));
      await t.pump();
      expect(ctrl.progress, closeTo(100.0 / 308.0, 0.05));
      expect(t.getTopLeft(chat).dx, greaterThan(80.0));
      await drag.moveBy(const Offset(-70, 0));
      await t.pump();
      expect(ctrl.progress, lessThan(0.2));
      await drag.up();
      await t.pumpAndSettle();
      expect(ctrl.progress, closeTo(0.0, 0.001));
      expect(ctrl.isOpen, isFalse);

      await t.flingFrom(const Offset(20, 400), const Offset(140, 0), 900);
      await t.pumpAndSettle();
      expect(ctrl.isOpen, isTrue);
      expect(ctrl.progress, closeTo(1.0, 0.001));
      await t.tapAt(const Offset(360, 400));
      await t.pumpAndSettle();
      expect(ctrl.isOpen, isFalse);

      await pumpInteractiveSidebar(t, ctrl, rtl: true);
      final rtlDrag = await t.startGesture(const Offset(370, 400));
      await rtlDrag.moveBy(const Offset(-170, 0));
      await t.pump();
      expect(ctrl.progress, greaterThan(0.5));
      expect(t.getTopLeft(chat).dx, lessThan(-140.0));
      await rtlDrag.up();
      await t.pumpAndSettle();
      expect(ctrl.isOpen, isTrue);

      await pumpInteractiveSidebar(t, ctrl, reduce: true);
      ctrl.close();
      await t.pump();
      expect(ctrl.progress, 0.0);
      ctrl.open();
      await t.pump();
      expect(ctrl.progress, 1.0);
    },
  );

  testWidgets(
    'BistreSafeArea and mobile Providers keep state, focus, and scroll when keyboard opens',
    (t) async {
      var inits = 0;
      final marker = SafeAreaStateMarker(onInit: () => inits++);
      Future<void> pumpKb(double kb, bool rtl) => pumpThemed(
        t,
        BistreSafeArea(top: false, includeKeyboard: true, child: marker),
        size: const Size(412, 902),
        locale: rtl ? 'ar' : 'en',
        padding: const EdgeInsets.only(top: 32),
        viewInsets: EdgeInsets.only(bottom: kb),
        withOverlay: false,
      );
      await pumpKb(0, false);
      for (final rtl in const [false, true]) {
        for (final kb in const [0.0, 320.0, 0.0]) {
          await pumpKb(kb, rtl);
        }
        expect(inits, 1);
      }

      final (ctrl, gw, providersTab) = await pumpMobileSettingsWorkspace(t);
      await tapSettled(t, _txt(providersTab));
      await tapSettled(t, _txt(ctrl.providers.first.name).first);

      _scrollPos(t).jumpTo(260);
      await t.pumpAndSettle();
      expect(_scrollPos(t).pixels, greaterThan(200));

      final keyField = find.byKey(const Key('provider_api_key_input'));
      await t.tap(keyField);
      await t.pump();
      final ed = _in(keyField, find.byType(EditableText));
      final beforeFocus = t.widget<EditableText>(ed).focusNode;
      expect(beforeFocus.hasFocus, isTrue);

      t.view.viewInsets = const FakeViewPadding(bottom: 340);
      await t.pumpAndSettle();
      final sameFocus = identical(
        t.widget<EditableText>(ed).focusNode,
        beforeFocus,
      );
      expect((sameFocus, beforeFocus.hasFocus), (true, true));
      expect(_scrollPos(t).pixels, greaterThan(100));

      await t.enterText(keyField, 'sk-test-android15');
      await t.pump();
      t.view.viewInsets = FakeViewPadding.zero;
      await t.pumpAndSettle();
      expect(
        (t.widget<EditableText>(ed).controller.text, beforeFocus.hasFocus),
        ('sk-test-android15', true),
      );

      _scrollPos(t).jumpTo(520);
      await t.pumpAndSettle();
      final model = find.byWidgetPredicate(
        (w) =>
            w is EditableText &&
            w.controller.text == (ctrl.activeProvider?.defaultModel ?? ''),
      );
      expect(model, findsOne);
      await t.tap(model);
      await t.pump();
      t.view.viewInsets = const FakeViewPadding(bottom: 340);
      await t.pumpAndSettle();
      expect(t.widget<EditableText>(model).focusNode.hasFocus, isTrue);
      expect(t.getRect(model).bottom, lessThanOrEqualTo(902 - 340));
      await t.pumpWidget(const SizedBox.shrink());
      ctrl.dispose();
      await gw.shutdown();
    },
  );

  testWidgets(
    'Phone Settings uses 2-step List->Detail across Providers, Assistants, and Projects',
    (t) async {
      var dismissed = false;
      AnchoredPopoverRegistry.register(() => dismissed = true);
      expect(
        (
          AnchoredPopoverRegistry.dismissTop(),
          dismissed,
          AnchoredPopoverRegistry.dismissTop(),
        ),
        (true, true, false),
      );

      await withShell(t, layout: ShellLayout.phone, (s) async {
        Finder f(L10nKey k) => _txt(s.t(k));
        final c = s.controller;
        final keyIn = find.byKey(const Key('provider_api_key_input'));
        await openSettingsOn(s, SettingsTab.providers);
        expect(f(L10nKey.settingsTabProviders), findsAtLeastNWidgets(1));
        expect(f(L10nKey.settingsSubAppearance), findsNothing);
        expect(keyIn, findsNothing);
        await tapSettled(t, _txt(c.providers.first.name).first);
        expect(keyIn, findsOne);
        await tapSettled(t, _btn(s.t(L10nKey.settingsTabProviders)));
        expect(keyIn, findsNothing);

        final back = _btn(s.t(L10nKey.settingsTitle));
        await tapSettled(t, back);
        await tapSettled(t, f(L10nKey.settingsTabAssistants).first);
        final editTitle = f(L10nKey.settingsAssistantsEditTitle);
        expect(editTitle, findsNothing);
        await tapSettled(t, _txt(c.assistants.first.name).first);
        expect(editTitle, findsOne);

        await tapSettled(t, back);
        expect(c.projects, isEmpty);
        await tapSettled(t, f(L10nKey.settingsTabProjects).first);
        expect(_btn(s.t(L10nKey.settingsProjectsNew)), findsNothing);
        expect(f(L10nKey.settingsProjectsNew), findsOne);
      });
    },
  );

  testWidgets(
    'Phone Settings card list handles back/swipe navigation and RTL cutout padding',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        Finder f(L10nKey k) => _txt(s.t(k));
        final c = s.controller;
        await pumpAct(t, c.openSettings);
        final app = f(L10nKey.settingsTabAppearance);
        final upd = f(L10nKey.settingsTabUpdates);
        expect(f(L10nKey.settingsChat), findsOne);
        expect(f(L10nKey.settingsSearchPlaceholder), findsOne);
        expect(f(L10nKey.settingsSubUpdates), findsOne);
        await t.dragUntilVisible(
          upd,
          find.byType(SingleChildScrollView).last,
          const Offset(0, -200),
        );
        expect(t.getTopLeft(upd).dy, greaterThan(t.getTopLeft(app).dy));
        expect(t.getTopLeft(upd).dx, t.getTopLeft(app).dx);

        await tapSettled(t, app);
        expect(f(L10nKey.settingsAppearanceTypographySection), findsWidgets);
        expect(upd, findsNothing);
        await popRoute(t);
        expect(app, findsOne);
        expect(c.settingsOpen, isTrue);

        await tapSettled(t, app);
        await t.dragFrom(const Offset(20, 400), const Offset(200, 0));
        await t.pumpAndSettle();
        expect(app, findsOne);
        await popRoute(t);
        expect(c.settingsOpen, isFalse);
      });

      await pumpThemed(
        t,
        const BistreScaffold(
          header: SizedBox(height: 10),
          body: SizedBox.expand(),
          footer: SizedBox(height: 10),
        ),
        locale: 'ar',
        padding: const EdgeInsets.fromLTRB(44, 12, 16, 20),
        withOverlay: false,
      );
      final r = t
          .widget<Padding>(find.byType(Padding).first)
          .padding
          .resolve(TextDirection.rtl);
      expect((r.left, r.right, r.top, r.bottom), (44, 16, 12, 20));
    },
  );

  testWidgets(
    'overlay SidebarDock and mobile InteractiveSidebarHost trap focus and dismiss on scrim or Escape',
    (t) async {
      var dockDismissed = 0;
      final dockBtnFocus = FocusNode(debugLabel: 'dock_bg');
      final drawerCtrl = InteractiveSidebarController();
      addTearDown(() {
        dockBtnFocus.dispose();
        drawerCtrl.dispose();
      });

      final l10n = await pumpThemed(
        t,
        SidebarDock(
          open: true,
          minDockedContentWidth: 400,
          reduceMotionOverride: true,
          onDismissOverlay: () => dockDismissed++,
          sidebar: SizedBox(
            width: 240,
            child: EngravedButton(label: 'Panel Action', onPressed: () {}),
          ),
          child: Center(
            child: Focus(
              focusNode: dockBtnFocus,
              child: EngravedButton(label: 'Main Action', onPressed: () {}),
            ),
          ),
        ),
        size: const Size(500, 600),
        settle: true,
      );
      final dismissLabel = l10n.t(L10nKey.shellDismiss);
      expect(_sem(dismissLabel), findsOneWidget);
      expect(
        t
            .widgetList<ExcludeFocus>(find.byType(ExcludeFocus))
            .any((w) => w.excluding),
        isTrue,
      );
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(dockDismissed, 1);
      await t.tapAt(const Offset(460, 300));
      await t.pump();
      expect(dockDismissed, 2);

      await pumpFresh(
        t,
        InteractiveSidebarHost(
          controller: drawerCtrl,
          reduceMotionOverride: true,
          sidebar: SizedBox(
            width: 260,
            child: EngravedButton(label: 'Drawer Item', onPressed: () {}),
          ),
          child: const Center(child: InkText('Main Canvas')),
        ),
        size: const Size(390, 844),
        settle: true,
      );
      drawerCtrl.open();
      await t.pumpAndSettle();
      expect(drawerCtrl.isOpen, isTrue);
      expect(_sem(dismissLabel), findsOneWidget);
      expect(
        t
            .widgetList<ExcludeFocus>(find.byType(ExcludeFocus))
            .any((w) => w.excluding),
        isTrue,
      );
      await t.tapAt(const Offset(360, 400));
      await t.pumpAndSettle();
      expect(drawerCtrl.isOpen, isFalse);
    },
  );

  testWidgets(
    'landscape phone keeps single-row composer, hides header actions, and preserves feed height',
    (t) async {
      await withShell(t, (s) async {
        await s.controller.submitPassage('Check WAL locking.');
        await t.pumpAndSettle();

        t.view.physicalSize = const Size(844, 390);
        t.view.viewInsets = FakeViewPadding.zero;
        addTearDown(t.view.resetViewInsets);
        await t.pumpAndSettle();

        expect(find.byType(ComposerTrayToggle), findsOneWidget);
        expect(find.byType(ComposerToolbar), findsNothing);
        expect(_sem(s.t(L10nKey.threadRegenerateTitle)), findsNothing);
        expect(_sem(s.t(L10nKey.threadPin)), findsNothing);

        t.view.viewInsets = const FakeViewPadding(bottom: 140);
        await t.pumpAndSettle();

        expect(find.byType(ComposerTrayToggle), findsOneWidget);
        expect(find.byType(ComposerToolbar), findsNothing);
        expect(
          t.getSize(find.byType(FolioMessageFeed)).height,
          greaterThanOrEqualTo(110),
        );

        await tapSettled(t, find.byType(ComposerTrayToggle));
        expect(_sem(s.t(L10nKey.composerAttachFile)), findsOneWidget);
        expect(find.byType(ComposerToolsControl), findsOneWidget);
        expect(find.byType(ContextGaugeRing), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'short viewport defers non-urgent update banner with keyboard open but keeps crash and active install',
    (t) async {
      final gw = wireOtaCheckGateway(
        check: const EngineUpdateCheck(
          currentVersion: '2.5.0',
          latestVersion: '2.6.0',
          updateAvailable: true,
          track: 'stable',
          ownershipMode: 'direct',
          signatureVerified: true,
          activeRunsBlocking: false,
          releaseNotes: '',
          downloadUrl: 'https://example.invalid/bistre-2.6.0.tar.gz',
          sha256Hex: '',
          downloadSizeBytes: 1024,
          checkedAtMs: 0,
        ),
      )..gate('stageUpdate');
      await withShell(t, gw: gw, (s) async {
        t.view.physicalSize = const Size(844, 390);
        t.view.viewInsets = FakeViewPadding.zero;
        addTearDown(t.view.resetViewInsets);
        await t.pumpAndSettle();

        final availText = s.t(L10nKey.settingsUpdatesAvailable, const {
          'version': '2.6.0',
        });
        expect(_txt(availText), findsOneWidget);

        t.view.viewInsets = const FakeViewPadding(bottom: 140);
        await t.pumpAndSettle();
        expect(_txt(availText), findsNothing);

        t.view.viewInsets = FakeViewPadding.zero;
        await t.pumpAndSettle();
        expect(_txt(availText), findsOneWidget);

        t.view.viewInsets = const FakeViewPadding(bottom: 140);
        await t.pumpAndSettle();
        unawaited(s.controller.stageAvailableUpdate());
        await t.pump();
        await t.pump(const Duration(milliseconds: 250));
        expect(find.textContaining('2.6.0'), findsOneWidget);
        gw.release('stageUpdate');
        await t.pumpAndSettle();

        s.controller.setPendingCrashReport('panic in core');
        await t.pumpAndSettle();
        expect(_txt(s.t(L10nKey.shellCrashBanner)), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Mobile SettingsErrorBanner renders with live region and clears on subsequent success',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        await withShell(t, layout: ShellLayout.phone, (s) async {
          final ctrl = s.controller;
          ctrl.openSettings(SettingsTab.providers);
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          final pid = ctrl.providers.first.id;
          var shouldFail = true;
          s.gateway.on<EngineProvider>('setProviderApiKey', (_) {
            if (shouldFail) {
              throw StateError(
                'diag.storage.io_error: reason=vault_write_failed',
              );
            }
            return ctrl.providers.first;
          });

          expect(
            await ctrl.saveProviderApiKey(pid, 'sk-test-mobile-key'),
            isFalse,
          );
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          final banner = find.byType(SettingsErrorBanner);
          final msgFinder = find.descendant(
            of: banner,
            matching: find.text(s.t(L10nKey.diagStorageIoError)),
          );
          expect(banner, findsOneWidget);
          expect(
            t
                .getSemantics(msgFinder)
                .getSemanticsData()
                .flagsCollection
                .isLiveRegion,
            isTrue,
          );

          shouldFail = false;
          expect(
            await ctrl.saveProviderApiKey(pid, 'sk-test-mobile-key'),
            isTrue,
          );
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          expect(find.byType(SettingsErrorBanner), findsNothing);
          expect(
            (ctrl.settingsDiagnostic, ctrl.lastDiagnosticKey),
            (null, null),
          );
        });
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets('Hierarchical MCP permissions in McpServerRow', (t) async {
    const srv = EngineMcpServerConfig(
      id: 'srv1',
      name: 'GitHub',
      transport: 'http',
      url: 'https://mcp.test',
    );
    final gw = RecordingStubGateway();
    await gw.setKvMeta('agent.mcp_servers', jsonEncode([srv.toJson()]));
    const cache =
        '[{"server_id":"srv1","name":"create_issue"},{"server_id":"srv1","name":"read_issue"}]';
    await gw.setKvMeta('mcp.tools_cache:srv1', cache);
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(c.dispose);
    await c.loadAgentWorkspaceConfig();
    String eff(String n) => effectiveMcpToolPermissionFor(c, 'srv1', n);
    expect(cachedMcpToolsFor(c, 'srv1'), ['create_issue', 'read_issue']);
    expect(eff('read_issue'), 'ask');
    final w = AnimatedBuilder(
      animation: c,
      builder: (_, _) => McpServerRow(
        controller: c,
        server: srv,
        report: null,
        onDiscover: () {},
      ),
    );
    await pumpFresh(
      t,
      SizedBox(width: 360, child: w),
      size: const Size(360, 900),
      textScale: 2.0,
      settle: true,
    );
    await tapSettled(t, find.byKey(const ValueKey('mcp_tools_toggle_srv1')));
    expect(_txt('read_issue'), findsOneWidget);
    expect(_txt('create_issue'), findsOneWidget);
    Future<void> pick(String k, String v) async {
      t.widget<BistreDropdown<String>>(find.byKey(ValueKey(k))).onSelected(v);
      await t.pumpAndSettle();
    }

    await pick('mcp_server_perm_srv1', 'allow');
    expect(_txt('Inherit (Allow)'), findsNWidgets(2));
    await pick('mcp_tool_perm_srv1_create_issue', 'ask');
    await setMcpToolEnabledFromContext(c, 'srv1', 'read_issue', false);
    final off = eff('read_issue');
    await setMcpToolEnabledFromContext(c, 'srv1', 'read_issue', true);
    final raw = (await gw.getKvMeta('agent.tool_permissions'))!;
    expect((off, eff('read_issue'), t.takeException()), ('off', 'allow', null));
    expect(jsonDecode(raw), {
      'mcp_server:srv1': 'allow',
      'mcp_tool:srv1:create_issue': 'ask',
    });
  });
}
