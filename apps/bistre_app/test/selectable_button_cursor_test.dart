import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  testWidgets(
    'hovering button text inside SelectableRegion keeps click cursor while drag still selects text',
    (tester) async {
      final l10n = loadShellCatalogs();
      final selectionControls = BistreSelectionControls();
      String? copiedText;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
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

      final steps = <TurnTimelineStep>[
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'call_1',
            toolName: 'web_search',
            summary: 'Search web query',
            status: 'completed',
            durationMs: 32000,
          ),
        ),
      ];

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: BistreLocalizations(
              controller: l10n,
              child: MediaQuery(
                data: const MediaQueryData(size: Size(900, 700)),
                child: Overlay(
                  initialEntries: [
                    OverlayEntry(
                      builder: (_) => Align(
                        alignment: AlignmentDirectional.topStart,
                        child: Padding(
                          padding: const EdgeInsetsDirectional.all(24),
                          child: SizedBox(
                            width: 600,
                            child: SelectableRegion(
                              selectionControls: selectionControls,
                              contextMenuBuilder:
                                  buildBistreSelectableContextMenu,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  UnifiedThinkingToolDrawer(
                                    steps: steps,
                                    totalDurationMs: 32000,
                                    onCopyCode: (_) {},
                                  ),
                                  const SizedBox(height: 12),
                                  EngravedButton(
                                    label: '53 Sources',
                                    compact: true,
                                    onPressed: () {},
                                  ),
                                  const SizedBox(height: 12),
                                  const EngravedButton(
                                    label: 'Disabled Action',
                                    compact: true,
                                    onPressed: null,
                                  ),
                                  const SizedBox(height: 12),
                                  InkChip(
                                    label: 'Filter Chip',
                                    selected: false,
                                    onSelected: () {},
                                  ),
                                  const SizedBox(height: 12),
                                  PressableArea(
                                    label: 'Result Row',
                                    onPressed: () {},
                                    child: const InkText('Result Row'),
                                  ),
                                  const SizedBox(height: 12),
                                  const InkText('Regular selectable prose'),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: Offset.zero);
      addTearDown(pointer.removePointer);

      Future<MouseCursor?> cursorAt(Finder target) async {
        await pointer.moveTo(tester.getCenter(target));
        await tester.pump();
        return RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1);
      }

      // Hovering button labels keeps pointer/click cursor (never I-beam).
      expect(await cursorAt(find.text('53 Sources')), SystemMouseCursors.click);
      expect(
        await cursorAt(find.text('Disabled Action')),
        SystemMouseCursors.basic,
      );
      expect(
        await cursorAt(find.text('Filter Chip')),
        SystemMouseCursors.click,
      );
      expect(await cursorAt(find.text('Result Row')), SystemMouseCursors.click);
      expect(
        await cursorAt(find.textContaining('Explored 1 web search')),
        SystemMouseCursors.click,
      );
      // Regular message prose still shows the text I-beam cursor.
      expect(
        await cursorAt(find.text('Regular selectable prose')),
        SystemMouseCursors.text,
      );

      // Dragging across a button label still selects and copies its text.
      final labelRect = tester.getRect(find.text('53 Sources'));
      await pointer.down(Offset(labelRect.left + 2, labelRect.center.dy));
      await pointer.moveTo(Offset(labelRect.right - 2, labelRect.center.dy));
      await pointer.up();
      await tester.pump();
      final inside = tester.element(find.text('53 Sources'));
      Actions.invoke(inside, CopySelectionTextIntent.copy);
      await tester.pump();
      expect(copiedText, isNotNull);
      expect(copiedText, contains('Sources'));
    },
  );
}
