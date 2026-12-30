import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

class _StatefulProbe extends StatefulWidget {
  const _StatefulProbe({required this.label});
  final String label;

  @override
  State<_StatefulProbe> createState() => _StatefulProbeState();
}

class _StatefulProbeState extends State<_StatefulProbe> {
  @override
  Widget build(BuildContext context) => SizedBox(
    width: 140,
    height: 44,
    child: Center(child: InkText(widget.label)),
  );
}

Widget _menuRow(String label, VoidCallback onTap) => BistreInteractive(
  semanticsLabel: label,
  onTap: onTap,
  builder: (_, _, _) =>
      Padding(padding: const EdgeInsets.all(8), child: InkText(label)),
);

void main() {
  testWidgets(
    'BistreIconButton with deferChrome keeps stable element identity and snaps press decoration',
    (tester) async {
      var taps = 0;
      await pumpThemed(
        tester,
        Center(
          child: BistreIconButton(
            icon: BistreUiIcon.copy,
            semanticsLabel: 'Copy item',
            deferChrome: true,
            onPressed: () => taps++,
          ),
        ),
      );

      final interactiveFinder = find.byType(BistreInteractive);
      final easeFinder = find.byType(EaseDecoration);
      expect(interactiveFinder, findsOneWidget);
      expect(easeFinder, findsOneWidget);
      final initialInteractive = tester.element(interactiveFinder);
      final initialEase = tester.element(easeFinder);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(interactiveFinder));
      await tester.pump();
      expect(
        identical(tester.element(interactiveFinder), initialInteractive),
        isTrue,
      );
      expect(identical(tester.element(easeFinder), initialEase), isTrue);

      final down = await tester.startGesture(
        tester.getCenter(interactiveFinder),
      );
      await tester.pump();
      expect(
        identical(tester.element(interactiveFinder), initialInteractive),
        isTrue,
      );
      expect(identical(tester.element(easeFinder), initialEase), isTrue);
      expect(tester.widget<EaseDecoration>(easeFinder).snap, isTrue);

      await down.up();
      await tester.pumpAndSettle();
      await mouse.removePointer();
      expect(taps, 1);
      expect(
        identical(tester.element(interactiveFinder), initialInteractive),
        isTrue,
      );
      expect(tester.widget<EaseDecoration>(easeFinder).snap, isFalse);
    },
  );

  testWidgets(
    'BistreOverflowMenuButton keeps stable element identity on first click without reparenting',
    (tester) async {
      var ran = false;
      await pumpThemed(
        tester,
        Center(
          child: BistreOverflowMenuButton(
            semanticsLabel: 'Row actions',
            menuBuilder: (_, close) => _menuRow('Duplicate', () {
              close();
              ran = true;
            }),
          ),
        ),
      );

      final btnFinder = find.byType(BistreIconButton);
      final initialBtnElement = tester.element(btnFinder);
      expect(find.byType(FolioOverlay), findsOneWidget);

      await tester.tap(btnFinder);
      await tester.pumpAndSettle();

      expect(identical(tester.element(btnFinder), initialBtnElement), isTrue);
      expect(find.text('Duplicate'), findsOneWidget);

      await tester.tap(find.text('Duplicate'));
      await tester.pumpAndSettle();
      expect(ran, isTrue);
      expect(identical(tester.element(btnFinder), initialBtnElement), isTrue);
    },
  );

  testWidgets(
    'ContextMenuRegion preserves child state across first and subsequent right-clicks',
    (tester) async {
      var actionCount = 0;
      await pumpThemed(
        tester,
        Center(
          child: ContextMenuRegion(
            entriesBuilder: () => [
              ContextMenuEntry(
                label: 'Inspect',
                icon: BistreUiIcon.search,
                onSelected: () => actionCount++,
              ),
            ],
            child: const _StatefulProbe(label: 'Target card'),
          ),
        ),
      );

      final probeFinder = find.byType(_StatefulProbe);
      final initialState = tester.state<_StatefulProbeState>(probeFinder);
      expect(find.byType(FolioOverlay), findsOneWidget);

      await tester.tapAt(
        tester.getCenter(probeFinder),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('Inspect'), findsOneWidget);
      expect(identical(tester.state(probeFinder), initialState), isTrue);

      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      expect(find.text('Inspect'), findsNothing);
      expect(identical(tester.state(probeFinder), initialState), isTrue);

      await tester.tapAt(
        tester.getCenter(probeFinder),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Inspect'));
      await tester.pumpAndSettle();
      expect(actionCount, 1);
      expect(identical(tester.state(probeFinder), initialState), isTrue);
    },
  );

  testWidgets(
    'RestAccessibleActions keeps overflow anchor pinned during outside-click fade-out while unhovered',
    (tester) async {
      var hovered = false;
      var menuMounted = false;
      late StateSetter setHostState;
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            setHostState = setState;
            return Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: const EdgeInsets.all(40),
                child: MouseRegion(
                  onEnter: (_) => setState(() => hovered = true),
                  onExit: (_) => setState(() => hovered = false),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const InkText('Passage row'),
                      RestAccessibleActions(
                        visible: hovered || menuMounted,
                        child: BistreOverflowMenuButton(
                          semanticsLabel: 'More passage actions',
                          onOpenChanged: (open) =>
                              setHostState(() => menuMounted = open),
                          menuBuilder: (_, close) =>
                              _menuRow('Branch here', close),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.text('Passage row')));
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('More passage actions'));
      await tester.pumpAndSettle();
      expect(menuMounted, isTrue);
      expect(find.text('Branch here'), findsOneWidget);

      await mouse.moveTo(const Offset(500, 500));
      await tester.pump();
      expect(hovered, isFalse);
      expect(menuMounted, isTrue);

      await tester.tapAt(const Offset(500, 500));
      await tester.pump(const Duration(milliseconds: 40));
      expect(menuMounted, isTrue);
      expect(tester.takeException(), isNull);

      await tester.pumpAndSettle();
      await mouse.removePointer();
      expect(menuMounted, isFalse);
      expect(find.text('Branch here'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ThreadListTile preserves overflow button state on hover toggle and unhovered outside-click dismissal',
    (tester) async {
      const thread = EngineThread(
        id: 't-1',
        workspaceId: 'w-1',
        title: 'Regression Thread',
        mode: 'chat',
        createdAtMs: 1700000000000,
        updatedAtMs: 1700000000000,
      );
      await pumpThemed(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 260,
            child: ThreadListTile(
              thread: thread,
              runState: ThreadRunState.idle,
              isSelected: false,
              isConfirmingDelete: false,
              isGeneratingTitle: false,
              subtitle: 'Just now',
              onTap: () {},
              onTogglePin: () {},
              onRename: () {},
              onRegenerateTitle: () {},
              onRequestDelete: () {},
            ),
          ),
        ),
      );

      final overflowFinder = find.byType(BistreOverflowMenuButton);
      expect(overflowFinder, findsOneWidget);
      final initialState = tester.state(overflowFinder);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.text('Regression Thread')));
      await tester.pumpAndSettle();
      expect(identical(tester.state(overflowFinder), initialState), isTrue);

      await tester.tap(overflowFinder);
      await tester.pumpAndSettle();
      expect(find.text('Rename'), findsOneWidget);

      await mouse.moveTo(const Offset(520, 420));
      await tester.pump();
      await tester.tapAt(const Offset(520, 420));
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      expect(identical(tester.state(overflowFinder), initialState), isTrue);

      await tester.pumpAndSettle();
      await mouse.removePointer();
      expect(find.text('Rename'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioOverlayController and BistreAnchoredPopover handle rapid close and reopen during fade-out',
    (tester) async {
      final controller = FolioOverlayController();
      final link = LayerLink();
      final anchorKey = GlobalKey();
      await pumpThemed(
        tester,
        Center(
          child: FolioOverlay(
            controller: controller,
            scaleChild: false,
            overlayBuilder: (_) => BistreAnchoredPopover(
              link: link,
              anchorContext: anchorKey.currentContext!,
              preferredWidth: 200,
              onDismiss: controller.hide,
              child: const Padding(
                padding: EdgeInsets.all(12),
                child: InkText('Popover body'),
              ),
            ),
            child: CompositedTransformTarget(
              link: link,
              child: KeyedSubtree(
                key: anchorKey,
                child: EngravedButton(
                  label: 'Toggle popover',
                  onPressed: controller.toggle,
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Toggle popover'));
      await tester.pumpAndSettle();
      expect(controller.openListenable.value, isTrue);
      expect(controller.mountedListenable.value, isTrue);
      expect(find.text('Popover body'), findsOneWidget);

      controller.hide();
      await tester.pump(const Duration(milliseconds: 40));
      expect(controller.openListenable.value, isFalse);
      expect(controller.mountedListenable.value, isTrue);

      controller.show();
      await tester.pumpAndSettle();
      expect(controller.openListenable.value, isTrue);
      expect(controller.mountedListenable.value, isTrue);
      expect(find.text('Popover body'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(controller.openListenable.value, isFalse);
      expect(controller.mountedListenable.value, isFalse);
      expect(find.text('Popover body'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BistreDropdown and ContextMenuRegion survive rapid dismiss and reopen during fade-out',
    (tester) async {
      var selected = 'alpha';
      var menuClicks = 0;
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) => Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 200,
                child: BistreDropdown<String>(
                  selected: selected,
                  semanticsLabel: 'Mode selector',
                  options: const [
                    BistreDropdownOption(value: 'alpha', label: 'Alpha'),
                    BistreDropdownOption(value: 'beta', label: 'Beta'),
                  ],
                  onSelected: (v) => setState(() => selected = v),
                ),
              ),
              const SizedBox(height: 32),
              ContextMenuRegion(
                entriesBuilder: () => [
                  ContextMenuEntry(
                    label: 'Quick action',
                    icon: BistreUiIcon.copy,
                    onSelected: () => menuClicks++,
                  ),
                ],
                child: const _StatefulProbe(label: 'Context area'),
              ),
            ],
          ),
        ),
      );

      final dropdownFinder = find.bySemanticsLabel('Mode selector');
      await tester.tap(dropdownFinder);
      await tester.pumpAndSettle();
      expect(find.text('Beta'), findsOneWidget);

      await tester.tapAt(const Offset(8, 8));
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(dropdownFinder);
      await tester.pumpAndSettle();
      expect(find.text('Beta'), findsOneWidget);

      await tester.tap(find.text('Beta'));
      await tester.pumpAndSettle();
      expect(selected, 'beta');

      final targetCenter = tester.getCenter(find.text('Context area'));
      await tester.tapAt(targetCenter, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('Quick action'), findsOneWidget);

      await tester.tapAt(const Offset(8, 8));
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tapAt(targetCenter, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Quick action'));
      await tester.pumpAndSettle();
      expect(menuClicks, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
