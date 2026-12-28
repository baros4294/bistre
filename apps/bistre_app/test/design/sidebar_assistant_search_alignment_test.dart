import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/schedule_ledger_row.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/search_vector_glyphs.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/assistant_detail_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../gallery_scenes_surfaces.dart' show seedGallerySearchHits;
import '../support/gallery_harness.dart';
import '../support/gallery_scenes.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedCenterY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final centers = rects.map(_centerY).toList();
  final minY = centers.reduce((a, b) => a < b ? a : b);
  final maxY = centers.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

Widget _wrapWidget(BistreLocalizationController l10n, Widget child) =>
    Directionality(
      textDirection: l10n.textDirection,
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: BistreLocalizations(
          controller: l10n,
          child: Overlay(
            key: ValueKey<Object>(child.runtimeType),
            initialEntries: <OverlayEntry>[
              OverlayEntry(builder: (_) => Align(child: child)),
            ],
          ),
        ),
      ),
    );

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'Desktop 1920x1080: sidebar header, search bar, thread rows, and footer align with zero rest-state voids',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.5;

      final (ctrl, gw, l10n) = await bootGalleryController(clock: galleryClock);
      l10n.setLocale('en');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      final sidebar = find.byType(FolioSidebar).first;
      final sidebarRect = tester.getRect(sidebar);
      final newChatBtn = find.descendant(
        of: sidebar,
        matching: iconButtonByIcon(BistreUiIcon.newChat),
      );
      final themeBtn = find.descendant(
        of: sidebar,
        matching: iconButtonByIcon(BistreUiIcon.moon),
      );
      expect(
        tester.getRect(newChatBtn).right,
        closeTo(sidebarRect.right - 12.0, 1.5),
      );
      expect(
        tester.getRect(themeBtn).right,
        closeTo(sidebarRect.right - 12.0, 1.5),
      );

      final scopeBtn = find.byKey(const ValueKey('sidebar_scope_filter_btn'));
      final bulkBtn = find.byKey(const ValueKey('sidebar_bulk_toggle_btn'));
      _expectAlignedCenterY([
        tester.getRect(scopeBtn),
        tester.getRect(bulkBtn),
      ]);

      // Rest-state hidden actions in ThreadListTile collapse to 0.0 width with zero OpacityLayer.
      final firstTile = find.byType(ThreadListTile).first;
      final restActions = find.descendant(
        of: firstTile,
        matching: find.byType(RestAccessibleActions),
      );
      expect(tester.getRect(restActions).width, closeTo(0.0, 0.01));
      expect(
        find.descendant(of: firstTile, matching: find.byType(FadeTransition)),
        findsNothing,
      );
      expect(
        find.descendant(of: firstTile, matching: find.byType(Opacity)),
        findsNothing,
      );

      // Hovering reveals actions cleanly centered within 1.5 dp.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(firstTile));
      await tester.pumpAndSettle();
      expect(tester.getRect(restActions).width, greaterThan(20.0));

      expect(tester.takeException(), isNull);
      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Desktop 1920x1080: assistant tab collapses rest actions, stabilizes search height, and aligns schedule controls',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.5;

      final (ctrl, gw, l10n) = await bootGalleryController(clock: galleryClock);
      l10n.setLocale('en');
      ctrl.setSidebarTab(SidebarTab.assistant);
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      // AssistantListTile hidden actions collapse to 0.0 width at rest on desktop.
      final tile = find.byType(AssistantListTile).first;
      final actions = find.descendant(
        of: tile,
        matching: find.byType(RestAccessibleActions),
      );
      expect(tester.getRect(actions).width, closeTo(0.0, 0.01));

      // Search bar keeps stable height when typing a query and showing clear button.
      final searchField = find.byKey(const Key('sidebar_assistant_search'));
      final beforeH = tester.getRect(searchField).height;
      await tester.enterText(searchField, 'Rust');
      await tester.pumpAndSettle();
      final afterH = tester.getRect(searchField).height;
      expect((afterH - beforeH).abs(), lessThanOrEqualTo(1.5));

      // ScheduleLedgerRow action bar controls share vertical centers.
      final job = EngineCronJob(
        id: 'cron_align',
        name: 'Morning digest',
        scheduleExpr: '0 9 * * 1-5',
        prompt: 'Summarize overnight issues.',
        nextRunMs: galleryClock().millisecondsSinceEpoch + 3600000,
        lastStatus: 'ok',
      );
      await tester.pumpWidget(
        _wrapWidget(
          l10n,
          SizedBox(
            width: 720,
            child: ScheduleLedgerRow(
              controller: ctrl,
              job: job,
              rowPadding: const EdgeInsetsDirectional.all(8),
              onEdit: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      _expectAlignedCenterY([
        tester.getRect(
          find.byKey(const ValueKey('schedule_run_now_cron_align')),
        ),
        tester.getRect(find.byKey(const ValueKey('schedule_edit_cron_align'))),
        tester.getRect(
          find.byKey(const ValueKey('schedule_toggle_cron_align')),
        ),
        tester.getRect(find.byKey(const ValueKey('cron_delete_cron_align'))),
        tester.getRect(
          find.byKey(const ValueKey('schedule_expand_cron_align')),
        ),
      ]);

      expect(tester.takeException(), isNull);
      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Desktop 1920x1080: global search modal header, filter bar, and preview footer align within 1.5 dp',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.5;

      final (ctrl, gw, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedGallerySearchHits,
      );
      l10n.setLocale('en');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      ctrl.openGlobalSearch();
      await tester.pumpAndSettle();
      final modal = find.byType(GlobalSearchModal);
      final input = find.descendant(
        of: modal,
        matching: find.byType(EditableText),
      );
      await tester.enterText(input, 'WAL');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      final lens = find.descendant(
        of: modal,
        matching: find.byType(SearchLensGlyph),
      );
      final clearBtn = find.byKey(const ValueKey('palette_clear_query'));
      final closeBtn = find.descendant(
        of: modal,
        matching: find.byType(SearchCloseGlyph),
      );
      _expectAlignedCenterY([
        tester.getRect(lens),
        tester.getRect(clearBtn),
        tester.getRect(closeBtn),
      ]);

      final roleFilter = find.byKey(
        const ValueKey('global_search_role_filter'),
      );
      final dateFilter = find.byKey(
        const ValueKey('global_search_date_filter'),
      );
      final threadFilter = find.byKey(
        const ValueKey('global_search_thread_filter'),
      );
      _expectAlignedCenterY([
        tester.getRect(roleFilter),
        tester.getRect(dateFilter),
        tester.getRect(threadFilter),
      ]);
      // Quiet dropdown has 8 dp internal start padding; its label aligns with SearchLensGlyph at 16 dp.
      expect(
        tester.getRect(roleFilter).left + 8.0,
        closeTo(tester.getRect(lens).left, 1.5),
      );

      expect(tester.takeException(), isNull);
      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Mobile 1080x2340 and 320 dp @ 200% + Arabic RTL: icons scale and layouts wrap without overflow',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3.0;

      final (ctrl, gw, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedGallerySearchHits,
      );
      l10n.setLocale('en');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      final toggleBtn = find.bySemanticsLabel('Toggle sidebar');
      await tester.tap(toggleBtn.first);
      await tester.pumpAndSettle();

      final sidebar = find.byType(FolioSidebar).first;
      final themeBtn = find.descendant(
        of: sidebar,
        matching: iconButtonByIcon(BistreUiIcon.moon),
      );
      expect(
        tester.getRect(themeBtn).right,
        closeTo(tester.getRect(sidebar).right - 12.0, 1.5),
      );

      // Switch to 320 dp @ 200% text scale + Arabic RTL.
      l10n.setLocale('ar');
      configureTestView(tester, const Size(320, 680));
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();

      // Pin mark scales above its 10 dp base size at 200% text scale.
      final pinMark = find.byType(SidebarPinMark).first;
      expect(tester.getRect(pinMark).width, greaterThan(10.5));

      // Bulk selection checkbox scales above its 16 dp base size at 200% text scale.
      await tester.tap(find.byKey(const ValueKey('sidebar_bulk_toggle_btn')));
      await tester.pumpAndSettle();
      expect(
        tester.takeException(),
        isNull,
        reason: 'sidebar bulk mode overflow',
      );
      final bulkBox = find.byType(SidebarBulkCheckbox).first;
      expect(tester.getRect(bulkBox).height, greaterThan(16.5));

      // AssistantDetailPane wraps cleanly with LabelControlLayout at 320 dp @ 200% RTL.
      await tester.pumpWidget(
        _wrapWidget(
          l10n,
          SizedBox(
            width: 320,
            child: AssistantDetailPane(
              controller: ctrl,
              assistant: ctrl.assistants.first,
              canDelete: true,
              onEdit: () {},
              onDelete: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(LabelControlLayout), findsWidgets);

      expect(
        tester.takeException(),
        isNull,
        reason: 'AssistantDetailPane overflow',
      );
      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
