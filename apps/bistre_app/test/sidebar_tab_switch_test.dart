import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/folio_surface_deck.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _MountCounter extends StatefulWidget {
  const _MountCounter({required this.label, required this.onInit});

  final String label;
  final VoidCallback onInit;

  @override
  State<_MountCounter> createState() => _MountCounterState();
}

class _MountCounterState extends State<_MountCounter> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => Text(widget.label);
}

void main() {
  testWidgets(
    'BistreSegmentedControl settles without post-glide EaseDecoration reflash',
    (tester) async {
      var selected = SidebarTab.chat;
      var selectCalls = 0;
      late StateSetter setHostState;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemePreset.tryById('day')!.theme,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 240,
                child: StatefulBuilder(
                  builder: (_, setState) {
                    setHostState = setState;
                    return BistreSegmentedControl<SidebarTab>(
                      expand: true,
                      selected: selected,
                      onSelected: (tab) {
                        selectCalls++;
                        setState(() => selected = tab);
                      },
                      options: const [
                        BistreSegmentedOption(
                          value: SidebarTab.assistant,
                          label: 'Assistant',
                        ),
                        BistreSegmentedOption(
                          value: SidebarTab.chat,
                          label: 'Chat',
                        ),
                        BistreSegmentedOption(
                          value: SidebarTab.pinned,
                          label: 'Pinned',
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Clicking the already-selected tab must not re-fire onSelected.
      await tester.tap(find.text('Chat'));
      await tester.pump();
      expect(selectCalls, 0);

      // Click Pinned with a mouse pointer (leaving hover active on Pinned).
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      final pinnedCenter = tester.getCenter(find.text('Pinned'));
      await gesture.moveTo(pinnedCenter);
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.down(pinnedCenter);
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pump();
      expect(selectCalls, 1);

      // While gliding, the Pinned tile EaseDecoration must snap (no 80 ms fade-in).
      final pinnedTile = find.ancestor(
        of: find.text('Pinned'),
        matching: find.byType(EaseDecoration),
      );
      expect(tester.widget<EaseDecoration>(pinnedTile).snap, isTrue);

      // Step through the spring until glide stops and verify no post-glide
      // EaseDecoration animation starts after the resting indicator appears.
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      final settledDec =
          tester.widget<EaseDecoration>(pinnedTile).decoration as BoxDecoration;
      expect(settledDec.color != null || settledDec.border != null, isTrue);

      // Unrelated parent rebuild must not restart animation or alter selection.
      setHostState(() {});
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.widget<EaseDecoration>(pinnedTile).snap, isFalse);
      expect(selectCalls, 1);
    },
  );

  testWidgets(
    'FolioSurfaceDeck.indexed preserves tab child state across switches without remount',
    (tester) async {
      var activeIndex = 1;
      var assistantMounts = 0;
      var chatMounts = 0;
      var pinnedMounts = 0;
      late StateSetter setHostState;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemePreset.tryById('day')!.theme,
            child: SizedBox(
              width: 240,
              height: 400,
              child: StatefulBuilder(
                builder: (_, setState) {
                  setHostState = setState;
                  return FolioSurfaceDeck.indexed(
                    index: activeIndex,
                    itemCount: 3,
                    slidePixels: 6.0,
                    itemBuilder: (_, i) => switch (i) {
                      0 => _MountCounter(
                        label: 'AssistantBody',
                        onInit: () => assistantMounts++,
                      ),
                      1 => _MountCounter(
                        label: 'ChatBody',
                        onInit: () => chatMounts++,
                      ),
                      _ => _MountCounter(
                        label: 'PinnedBody',
                        onInit: () => pinnedMounts++,
                      ),
                    },
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(chatMounts, 1);

      setHostState(() => activeIndex = 0);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(assistantMounts, 1);
      expect(chatMounts, 1);

      setHostState(() => activeIndex = 2);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(pinnedMounts, 1);

      setHostState(() => activeIndex = 1);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(assistantMounts, 1);
      expect(chatMounts, 1);
      expect(pinnedMounts, 1);
    },
  );

  testWidgets('FolioSurfaceDeck.indexed freezes offstage itemBuilder calls', (
    tester,
  ) async {
    var activeIndex = 0;
    var itemCount = 3;
    var keepAlive = true;
    var invalidation = 0;
    final builds = <int, int>{0: 0, 1: 0, 2: 0};
    final mounts = <int, int>{0: 0, 1: 0, 2: 0};
    late StateSetter setHostState;

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: BistreTheme(
          data: BistreThemePreset.tryById('day')!.theme,
          child: SizedBox(
            width: 240,
            height: 400,
            child: StatefulBuilder(
              builder: (_, setState) {
                setHostState = setState;
                return FolioSurfaceDeck.indexed(
                  index: activeIndex,
                  itemCount: itemCount,
                  keepAlive: keepAlive,
                  invalidationKey: invalidation,
                  slidePixels: 0.0,
                  itemBuilder: (_, i) {
                    builds[i] = (builds[i] ?? 0) + 1;
                    return _MountCounter(
                      label: 'Slot$i',
                      onInit: () => mounts[i] = (mounts[i] ?? 0) + 1,
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(builds, <int, int>{0: 1, 1: 0, 2: 0});

    // Switch to slot 1: slot 0 stays frozen while slot 1 builds.
    setHostState(() => activeIndex = 1);
    await tester.pump();
    expect(builds, <int, int>{0: 1, 1: 1, 2: 0});

    // Parent rebuild ticks only rebuild active slot 1; offstage slot 0 is frozen.
    setHostState(() {});
    await tester.pump();
    setHostState(() {});
    await tester.pump();
    expect(builds[0], 1);
    expect(builds[1], 3);
    expect(mounts[0], 1);
    expect(mounts[1], 1);

    // Explicit invalidationKey refreshes mounted offstage slot without remount.
    setHostState(() => invalidation = 1);
    await tester.pump();
    expect(builds[0], 2);
    expect(builds[1], 4);
    expect(mounts[0], 1);

    // Shrinking itemCount drops removed slot caches.
    setHostState(() {
      activeIndex = 0;
      itemCount = 1;
    });
    await tester.pump();
    expect(builds[0], 3);
    expect(builds[1], 4);

    // Switching keepAlive to false drops cached offstage widgets.
    setHostState(() {
      itemCount = 2;
      activeIndex = 1;
      keepAlive = false;
    });
    await tester.pump();
    expect(find.text('Slot0', skipOffstage: false), findsNothing);
    expect(find.text('Slot1'), findsOneWidget);
  });

  testWidgets('SidebarDock defers sidebarBuilder while closed', (tester) async {
    var open = false;
    var sidebarBuilds = 0;
    late StateSetter setHostState;

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: BistreTheme(
          data: BistreThemePreset.tryById('day')!.theme,
          child: SizedBox(
            width: 900,
            height: 600,
            child: StatefulBuilder(
              builder: (_, setState) {
                setHostState = setState;
                return SidebarDock(
                  open: open,
                  reduceMotionOverride: true,
                  sidebarBuilder: (_) {
                    sidebarBuilds++;
                    return const SizedBox(width: 240, child: Text('DockPanel'));
                  },
                  child: const Text('MainBody'),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(sidebarBuilds, 0);
    expect(find.text('DockPanel', skipOffstage: false), findsNothing);

    setHostState(() => open = true);
    await tester.pumpAndSettle();
    expect(sidebarBuilds, greaterThanOrEqualTo(1));
    expect(find.text('DockPanel'), findsOneWidget);
  });

  testWidgets('InteractiveSidebarHost defers sidebarBuilder until dragged', (
    tester,
  ) async {
    final controller = InteractiveSidebarController();
    addTearDown(controller.dispose);
    var sidebarBuilds = 0;

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: BistreTheme(
          data: BistreThemePreset.tryById('day')!.theme,
          child: SizedBox(
            width: 400,
            height: 700,
            child: InteractiveSidebarHost(
              controller: controller,
              reduceMotionOverride: true,
              sidebarBuilder: (_) {
                sidebarBuilds++;
                return const SizedBox(width: 260, child: Text('DrawerPanel'));
              },
              child: const ColoredBox(
                color: Color(0xFFFFFFFF),
                child: Text('MobileBody'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(sidebarBuilds, 0);
    expect(find.text('DrawerPanel', skipOffstage: false), findsNothing);

    // Drag from the leading bezel to mount the drawer on demand.
    await tester.dragFrom(const Offset(10, 200), const Offset(220, 0));
    await tester.pumpAndSettle();
    expect(sidebarBuilds, 1);
    expect(find.text('DrawerPanel'), findsOneWidget);
  });
}
