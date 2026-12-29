import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';
import 'support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final ys = rects.map(_centerY).toList();
  final minY = ys.reduce((a, b) => a < b ? a : b);
  final maxY = ys.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

EngineThread _thread(String id, String title, {bool pinned = false}) =>
    EngineThread(
      id: id,
      workspaceId: 'ws-align',
      title: title,
      mode: 'chat',
      isPinned: pinned,
      createdAtMs: 1700000000000,
      updatedAtMs: 1700000000000,
    );

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'ThreadListTile has zero idle hover gap, aligned hover actions, and 0ms reduced-motion reveal',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const longTitle =
          'Audit SQLite WAL checkpoint cadence across long-running local sessions';
      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 268,
            child: ThreadListTile(
              key: const ValueKey<String>('align_thread_tile'),
              thread: _thread('t1', longTitle),
              runState: ThreadRunState.running,
              isSelected: false,
              isConfirmingDelete: false,
              isGeneratingTitle: false,
              subtitle: null,
              timestampLabel: '14:30',
              reduceMotionOverride: true,
              onTap: () {},
              onTogglePin: () {},
              onRename: () {},
              onRegenerateTitle: () {},
              onRequestDelete: () {},
            ),
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final tileRect = tester.getRect(
        find.byKey(const ValueKey<String>('align_thread_tile')),
      );
      final tsFinder = find.text('14:30');
      expect(tsFinder, findsOneWidget);
      final tsWidget = tester.widget<InkText>(
        find.ancestor(of: tsFinder, matching: find.byType(InkText)).first,
      );
      expect(tsWidget.tabularFigures, isTrue);
      expect(tileRect.right - tester.getRect(tsFinder).right, lessThan(14.0));

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tileRect.center);
      await tester.pump();

      final pinBtn = find.byType(SidebarPinMark);
      final overflowBtn = find.byType(BistreOverflowMenuButton);
      expect(pinBtn, findsOneWidget);
      expect(overflowBtn, findsOneWidget);
      _expectAlignedY([tester.getRect(pinBtn), tester.getRect(overflowBtn)]);
      await mouse.removePointer();
    },
  );

  testWidgets(
    'SidebarBulkActionBar aligns action and confirm rows and stays overflow-free at 200% RTL',
    (tester) async {
      var confirming = false;
      late StateSetter setLocalState;
      await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            setLocalState = setState;
            return Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 268,
                child: SidebarBulkActionBar(
                  visible: true,
                  selectedCount: 3,
                  allPinned: false,
                  allArchived: false,
                  confirmingDelete: confirming,
                  reduceMotionOverride: true,
                  onTogglePin: () {},
                  onToggleArchive: () {},
                  onRequestDelete: () {},
                  onCancelDelete: () {},
                  onClear: () {},
                ),
              ),
            );
          },
        ),
        locale: 'ar',
        size: const Size(320, 680),
        textScale: 2.0,
        settle: true,
      );

      final bar = find.byKey(const ValueKey<String>('sidebar_bulk_action_bar'));
      expect(bar, findsOneWidget);
      final pinRect = tester.getRect(
        find.byKey(const ValueKey<String>('sidebar_bulk_pin_btn')),
      );
      final archiveRect = tester.getRect(
        find.byKey(const ValueKey<String>('sidebar_bulk_archive_btn')),
      );
      final deleteRect = tester.getRect(
        find.byKey(const ValueKey<String>('sidebar_bulk_delete_btn')),
      );
      _expectAlignedY([pinRect, archiveRect, deleteRect]);

      final captionTexts = tester
          .widgetList<InkText>(
            find.descendant(of: bar, matching: find.byType(InkText)),
          )
          .map((w) => w.data)
          .join(' ');
      expect(captionTexts.contains('\u2066'), isFalse);
      expect(captionTexts.contains('\u2069'), isFalse);

      setLocalState(() => confirming = true);
      await tester.pump();
      _expectAlignedY([
        tester.getRect(
          find.byKey(const ValueKey<String>('sidebar_bulk_confirm_delete_btn')),
        ),
        tester.getRect(
          find.byKey(const ValueKey<String>('sidebar_bulk_cancel_delete_btn')),
        ),
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'sidebarSectionHeader, SidebarPinnedList, and sidebarQuietFooter maintain uniform alignment',
    (tester) async {
      final (ctrl, gw, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      final nodes = ctrl.visibleBranchNodes;
      for (final node in nodes.take(2)) {
        await ctrl.threadBranchController.togglePinNode(node.id);
      }

      await pumpFresh(
        tester,
        SizedBox(
          width: 268,
          height: 600,
          child: Builder(
            builder: (context) => Column(
              children: [
                sidebarSectionHeader(
                  BistreTheme.of(context),
                  'Pinned',
                  count: 2,
                  isPinnedGroup: true,
                  trailing: EngravedButton(
                    key: const ValueKey<String>('header_trailing_btn'),
                    label: 'Open',
                    compact: true,
                    onPressed: () {},
                  ),
                ),
                Expanded(
                  child: SidebarPinnedList(
                    ctrl: ctrl,
                    buildThreadRow: (t) => Text(t.title),
                    onCloseThen: (fn) => fn(),
                  ),
                ),
                sidebarQuietFooter(
                  BistreTheme.of(context),
                  l10n,
                  ctrl: ctrl,
                  showStudioButton: true,
                  onCloseThen: (fn) => fn(),
                ),
              ],
            ),
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      _expectAlignedY([
        tester.getRect(find.byType(SidebarPinMark).first),
        tester.getRect(
          find.byKey(const ValueKey<String>('header_trailing_btn')),
        ),
      ]);

      final pinned = ctrl.filteredPinnedNodes;
      expect(pinned.length, greaterThanOrEqualTo(2));
      final unpin0 = tester.getRect(
        find.byKey(ValueKey<String>('sidebar_pinned_unpin_${pinned[0].id}')),
      );
      final jump0 = tester.getRect(
        find.byKey(ValueKey<String>('sidebar_pinned_jump_${pinned[0].id}')),
      );
      final jump1 = tester.getRect(
        find.byKey(ValueKey<String>('sidebar_pinned_jump_${pinned[1].id}')),
      );
      _expectAlignedY([unpin0, jump0]);
      expect((jump0.width - unpin0.width).abs(), lessThanOrEqualTo(0.5));
      expect((jump0.right - jump1.right).abs(), lessThanOrEqualTo(0.5));

      final studioBtn = iconButtonByIcon(BistreUiIcon.server);
      final themeBtn = iconButtonByIcon(BistreUiIcon.moon);
      _expectAlignedY([tester.getRect(studioBtn), tester.getRect(themeBtn)]);
    },
  );

  testWidgets(
    'HeaderTitleRow aligns sibling controls and buildShellChatColumn clamps helper height',
    (tester) async {
      final (ctrl, gw, _) = await bootGalleryController(clock: galleryClock);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpFresh(
        tester,
        Column(
          children: [
            SizedBox(
              width: 720,
              child: HeaderTitleRow(
                active: ctrl.activeThread,
                controller: ctrl,
              ),
            ),
            SizedBox(
              width: 360,
              height: 120,
              child: buildShellChatColumn(
                hideComposer: false,
                feed: const SizedBox.expand(),
                helperStrip: const SizedBox(height: 200),
                composer: const SizedBox(height: 80),
              ),
            ),
          ],
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final titleBtn = find.byType(HeaderPressable);
      final refreshBtn = iconButtonByIcon(BistreUiIcon.refresh);
      final pinBtn = iconButtonByIcon(
        ctrl.activeThread!.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
      );
      _expectAlignedY([
        tester.getRect(titleBtn),
        tester.getRect(refreshBtn),
        tester.getRect(pinBtn),
      ]);
      expect(tester.takeException(), isNull);
    },
  );
}
