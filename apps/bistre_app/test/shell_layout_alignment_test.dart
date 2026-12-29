import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart'
    show EngravedIcon;
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart'
    show HeaderTitleRow;
import 'package:bistre_app/features/shell/screen/shell_layout_state.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final ys = rects.map(_centerY).toList();
  final minY = ys.reduce((a, b) => a < b ? a : b);
  final maxY = ys.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  test('resolveSidebarDockMode transitions cleanly across breakpoints', () {
    expect(
      resolveSidebarDockMode(
        viewportWidth: 1280,
        panelWidth: 268,
        minDockedContentWidth: 640,
        visible: true,
      ),
      SidebarDockMode.docked,
    );
    expect(
      resolveSidebarDockMode(
        viewportWidth: 820,
        panelWidth: 268,
        minDockedContentWidth: 640,
        visible: true,
      ),
      SidebarDockMode.overlay,
    );
    expect(
      resolveSidebarDockMode(
        viewportWidth: 360,
        panelWidth: 268,
        minDockedContentWidth: 640,
        visible: false,
      ),
      SidebarDockMode.docked,
    );
  });

  test('SidebarInteractionMode enforces mutually exclusive modes', () {
    const browse = SidebarBrowseMode();
    expect(browse.isSelectionMode, isFalse);
    expect(browse.renamingThreadId, isNull);
    expect(browse.pendingDeleteThreadId, isNull);

    const renamed = SidebarRenameMode('t1');
    expect(renamed.renamingThreadId, 't1');
    expect(renamed.isSelectionMode, isFalse);
    expect(renamed.pruneMissing({'t2'}), isA<SidebarBrowseMode>());

    const del = SidebarDeleteConfirmMode('t1');
    expect(del.pendingDeleteThreadId, 't1');
    expect(del.pruneMissing({'t2'}), isA<SidebarBrowseMode>());

    final bulk = browse
        .enterSelectionWith('t1')
        .selectRange(['t1', 't2', 't3'], 't3')
        .withBulkConfirmDelete(true);
    expect(bulk.isSelectionMode, isTrue);
    expect(bulk.selectedIds, {'t1', 't2', 't3'});
    expect(bulk.isBulkConfirmDelete, isTrue);

    final (afterEsc1, handled1) = bulk.handleEscape();
    expect(handled1, isTrue);
    expect(afterEsc1.isSelectionMode, isTrue);
    expect(afterEsc1.isBulkConfirmDelete, isFalse);

    final (afterEsc2, handled2) = afterEsc1.handleEscape();
    expect(handled2, isTrue);
    expect(afterEsc2, isA<SidebarBrowseMode>());
  });

  test('ShellBackAction and ShellEscapeAction enforce priority cascade', () {
    expect(
      resolveShellBackAction(
        bootReady: false,
        hasAnchoredPopover: true,
        settingsOpen: true,
        hasSettingsSubpage: true,
        hasActiveModal: true,
        subagentOpen: true,
        workbenchOpen: true,
        searchPanelOpen: true,
        mobileDrawerOpen: true,
      ),
      ShellBackAction.exitApp,
    );
    expect(
      resolveShellBackAction(
        bootReady: true,
        hasAnchoredPopover: true,
        settingsOpen: true,
        hasSettingsSubpage: false,
        hasActiveModal: true,
        subagentOpen: false,
        workbenchOpen: true,
        searchPanelOpen: true,
        mobileDrawerOpen: true,
      ),
      ShellBackAction.dismissPopover,
    );
    expect(
      resolveShellBackAction(
        bootReady: true,
        hasAnchoredPopover: false,
        settingsOpen: true,
        hasSettingsSubpage: false,
        hasActiveModal: true,
        subagentOpen: true,
        workbenchOpen: true,
        searchPanelOpen: true,
        mobileDrawerOpen: true,
      ),
      ShellBackAction.closeSettings,
    );
    expect(
      resolveShellBackAction(
        bootReady: true,
        hasAnchoredPopover: false,
        settingsOpen: false,
        hasSettingsSubpage: false,
        hasActiveModal: false,
        subagentOpen: true,
        workbenchOpen: true,
        searchPanelOpen: true,
        mobileDrawerOpen: true,
      ),
      ShellBackAction.closeSubagent,
    );
    expect(
      resolveShellBackAction(
        bootReady: true,
        hasAnchoredPopover: false,
        settingsOpen: false,
        hasSettingsSubpage: false,
        hasActiveModal: false,
        subagentOpen: false,
        workbenchOpen: false,
        searchPanelOpen: false,
        mobileDrawerOpen: true,
      ),
      ShellBackAction.closeMobileDrawer,
    );
    expect(
      resolveShellEscapeAction(
        hasAnchoredPopover: false,
        settingsOpen: false,
        hasSettingsSubpage: false,
        mobileDrawerOpen: true,
      ),
      ShellBackAction.closeMobileDrawer,
    );
  });

  testWidgets('ShellLayoutSnapshot prevents dual trailing panels', (
    tester,
  ) async {
    final (ctrl, _, _) = await bootGalleryController(clock: galleryClock);
    addTearDown(ctrl.dispose);
    ctrl.toggleWorkbench();
    final wbDocked = ShellLayoutSnapshot.resolve(
      controller: ctrl,
      isWide: true,
      canDockInspector: true,
    );
    expect(wbDocked.trailingPanel, isA<ShellTrailingWorkbench>());
    expect(wbDocked.trailingPanel.isDocked, isTrue);
    expect(wbDocked.excludeWorkspaceSubtree, isFalse);

    final wbOverlay = ShellLayoutSnapshot.resolve(
      controller: ctrl,
      isWide: false,
      canDockInspector: false,
    );
    expect(wbOverlay.trailingPanel.isModalOverlay, isTrue);
    expect(wbOverlay.excludeWorkspaceSubtree, isTrue);
    expect(
      (wbOverlay.sidebar as ShellSidebarMobileDrawer).gestureEnabled,
      isFalse,
    );

    ctrl.openSubagentDrawer(
      const EngineAgentRun(
        id: 'run-1',
        threadId: 't-1',
        mode: 'act',
        status: EngineRunStatus.running,
        stepIndex: 1,
        maxSteps: 10,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: 0,
        costMicros: 0,
        createdAtMs: 0,
        updatedAtMs: 0,
      ),
    );
    final subSnap = ShellLayoutSnapshot.resolve(
      controller: ctrl,
      isWide: true,
      canDockInspector: true,
    );
    expect(subSnap.trailingPanel, isA<ShellTrailingSubagent>());

    ctrl.openSettings();
    final settingsSnap = ShellLayoutSnapshot.resolve(
      controller: ctrl,
      isWide: true,
      canDockInspector: true,
    );
    expect(settingsSnap.isSettingsOpen, isTrue);
    expect(settingsSnap.trailingPanel, isA<ShellTrailingNone>());
    expect(settingsSnap.excludeWorkspaceSubtree, isTrue);
  });

  testWidgets('Desktop 1280x800: header and sidebar controls align <= 1.5dp', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    resetGalleryView(tester);
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;

    final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
    addTearDown(ctrl.dispose);
    l10n.setLocale('en');
    await tester.pumpWidget(
      BistreApp(l10nController: l10n, folioController: ctrl),
    );
    await tester.pumpAndSettle();

    final sidebarRect = tester.getRect(find.byType(FolioSidebar).first);
    final dividerRect = tester.getRect(
      find.byKey(const ValueKey<String>('shell.sidebar_resize_divider')),
    );
    final titleBandRect = tester.getRect(
      find.byKey(const ValueKey<String>('shell.titlebar_band')),
    );
    expect(sidebarRect.left, closeTo(0.0, 0.5));
    expect(
      (dividerRect.left - sidebarRect.right).abs(),
      lessThanOrEqualTo(1.5),
    );
    expect(
      (titleBandRect.left - dividerRect.right).abs(),
      lessThanOrEqualTo(1.5),
    );

    final sidebarToggle = find.descendant(
      of: find.byKey(const ValueKey<String>('shell.titlebar_band')),
      matching: iconButtonByIcon(BistreUiIcon.sidebar),
    );
    final titleRow = find.descendant(
      of: find.byKey(const ValueKey<String>('shell.titlebar_band')),
      matching: find.byType(HeaderTitleRow),
    );
    _expectAlignedY([tester.getRect(sidebarToggle), tester.getRect(titleRow)]);

    final brandIcon = find.descendant(
      of: find.byType(FolioSidebar).first,
      matching: find.byType(EngravedIcon),
    );
    final newChatBtn = find.descendant(
      of: find.byType(FolioSidebar).first,
      matching: iconButtonByIcon(BistreUiIcon.newChat),
    );
    _expectAlignedY([
      tester.getRect(brandIcon.first),
      tester.getRect(newChatBtn.first),
    ]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mobile 390x844: drawer opens cleanly with aligned chrome', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    resetGalleryView(tester);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;

    final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
    addTearDown(ctrl.dispose);
    l10n.setLocale('en');
    await tester.pumpWidget(
      BistreApp(l10nController: l10n, folioController: ctrl),
    );
    await tester.pumpAndSettle();

    expect(find.byType(FolioSidebar), findsNothing);
    final titleBand = find.byKey(const ValueKey<String>('shell.titlebar_band'));
    final toggleBtn = find.descendant(
      of: titleBand,
      matching: iconButtonByIcon(BistreUiIcon.sidebar),
    );
    final titleRow = find.descendant(
      of: titleBand,
      matching: find.byType(HeaderTitleRow),
    );
    _expectAlignedY([tester.getRect(toggleBtn), tester.getRect(titleRow)]);

    await tester.tap(toggleBtn);
    await tester.pumpAndSettle();

    final sidebarRect = tester.getRect(find.byType(FolioSidebar).first);
    expect(sidebarRect.left, closeTo(0.0, 0.5));
    expect(sidebarRect.right, lessThanOrEqualTo(390.0));
    final newChatBtn = find.descendant(
      of: find.byType(FolioSidebar).first,
      matching: iconButtonByIcon(BistreUiIcon.newChat),
    );
    final closeBtn = find.descendant(
      of: find.byType(FolioSidebar).first,
      matching: iconButtonByIcon(BistreUiIcon.sidebar),
    );
    _expectAlignedY([tester.getRect(newChatBtn), tester.getRect(closeBtn)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '200% text scale and Arabic RTL mirror sidebar without overflow',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(ctrl.dispose);
      l10n.setLocale('ar');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      final sidebarRect = tester.getRect(find.byType(FolioSidebar).first);
      final titleBandRect = tester.getRect(
        find.byKey(const ValueKey<String>('shell.titlebar_band')),
      );
      expect(sidebarRect.right, closeTo(1280.0, 1.0));
      expect(titleBandRect.right, lessThanOrEqualTo(sidebarRect.left + 1.5));

      final brandIcon = find.descendant(
        of: find.byType(FolioSidebar).first,
        matching: find.byType(EngravedIcon),
      );
      final newChatBtn = find.descendant(
        of: find.byType(FolioSidebar).first,
        matching: iconButtonByIcon(BistreUiIcon.newChat),
      );
      _expectAlignedY([
        tester.getRect(brandIcon.first),
        tester.getRect(newChatBtn.first),
      ]);
      expect(tester.takeException(), isNull);
    },
  );
}
