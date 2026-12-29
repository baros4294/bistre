import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'FolioMessageFeed memoizes committed PassageItem rows during streaming and InlineEditCardMixin allocates controllers lazily',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = await seedConversation(
        gw,
        body: (i) => i == 0 ? 'Question one' : 'Answer one',
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.threadController.selectThread(chat.id);

      await pumpFresh(
        tester,
        SizedBox(
          width: 960,
          height: 700,
          child: FolioMessageFeed(controller: ctrl, onReplyToPassage: (_) {}),
        ),
        settle: true,
      );

      final initialPassages = tester
          .widgetList<PassageItem>(find.byType(PassageItem))
          .toList();
      expect(initialPassages, hasLength(2));

      // InlineEditCardMixin must not allocate TextEditingController/FocusNode at rest.
      final editStates = tester.allStates
          .whereType<InlineEditCardMixin>()
          .toList();
      expect(editStates, isNotEmpty);
      expect(editStates.every((s) => !s.debugHasEditControllers), isTrue);

      editStates.first.beginEdit('Question one');
      await tester.pump();
      expect(editStates.first.debugHasEditControllers, isTrue);

      editStates.first.setEditing(false);
      await tester.pump();
      expect(editStates.first.debugHasEditControllers, isFalse);

      // Streaming deltas must not rebuild committed PassageItem instances.
      gw.emit(RunStartedEvent(threadId: chat.id, nodeId: 'a2'));
      await tester.pump();
      for (var i = 0; i < 6; i++) {
        gw.emit(
          ThinkingDeltaEvent(
            threadId: chat.id,
            nodeId: 'a2',
            delta: 'Thinking step $i\n',
          ),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }

      final afterPassages = tester
          .widgetList<PassageItem>(find.byType(PassageItem))
          .toList();
      expect(afterPassages, hasLength(2));
      expect(identical(afterPassages[0], initialPassages[0]), isTrue);
      expect(identical(afterPassages[1], initialPassages[1]), isTrue);

      gw.emit(
        RunFinishedEvent(threadId: chat.id, nodeId: 'a2', cancelled: false),
      );
      await tester.pumpAndSettle();
      ctrl.dispose();
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer hits header/peek caches across rebuilt step lists and throttles collapsed live peek',
    (tester) async {
      UnifiedThinkingToolDrawer.debugHeaderComputeCount = 0;
      UnifiedThinkingToolDrawer.debugPeekComputeCount = 0;

      List<TurnTimelineStep> makeSteps() => <TurnTimelineStep>[
        const ThoughtTimelineStep(id: 't1', index: 1, text: 'Initial plan'),
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'call-1',
            toolName: 'read',
            summary: 'read main.dart',
            status: 'completed',
            outputText: 'ok',
            durationMs: 12,
          ),
        ),
      ];

      late StateSetter outerSetState;
      var steps = makeSteps();
      var liveThinking = 'Thinking chunk 0';

      await pumpFresh(
        tester,
        StatefulBuilder(
          builder: (context, setState) {
            outerSetState = setState;
            return UnifiedThinkingToolDrawer(
              steps: steps,
              liveThinking: liveThinking,
              isStreaming: true,
              reduceMotionOverride: true,
              onCopyCode: (_) {},
            );
          },
        ),
      );

      expect(UnifiedThinkingToolDrawer.debugHeaderComputeCount, 1);
      expect(UnifiedThinkingToolDrawer.debugPeekComputeCount, 1);

      // Rebuilding with structurally identical newly allocated TurnTimelineStep
      // instances must hit both header and peek caches.
      outerSetState(() => steps = makeSteps());
      await tester.pump(const Duration(milliseconds: 16));
      expect(UnifiedThinkingToolDrawer.debugHeaderComputeCount, 1);
      expect(UnifiedThinkingToolDrawer.debugPeekComputeCount, 1);

      // Rapid 16 ms collapsed live-thinking chunks within 96 ms throttle window
      // must not recompute the collapsed peek on every frame.
      for (var i = 1; i <= 4; i++) {
        outerSetState(() => liveThinking = 'Thinking chunk $i');
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(UnifiedThinkingToolDrawer.debugPeekComputeCount, 1);

      // Once >= 96 ms has elapsed, the collapsed peek refreshes.
      outerSetState(() => liveThinking = 'Thinking chunk 5');
      await tester.pump(const Duration(milliseconds: 48));
      expect(UnifiedThinkingToolDrawer.debugPeekComputeCount, 2);
    },
  );

  testWidgets(
    'CollapsibleThoughtRow and GroupedActionRow build bodies lazily when collapsed',
    (tester) async {
      await pumpFresh(
        tester,
        Column(
          children: [
            CollapsibleThoughtRow(
              text: 'Deep internal reasoning',
              durationMs: 1200,
              renderMath: true,
              foldCodeBlocks: false,
              reduceMotionOverride: true,
              onCopyCode: (_) {},
            ),
            const GroupedActionRow(
              icon: BistreUiIcon.document,
              label: 'Read 2 files',
              reduceMotionOverride: true,
              entries: [
                ToolActivityEntry(
                  id: 'r1',
                  toolName: 'read',
                  summary: 'read a.dart',
                  status: 'completed',
                ),
                ToolActivityEntry(
                  id: 'r2',
                  toolName: 'read',
                  summary: 'read b.dart',
                  status: 'completed',
                ),
              ],
            ),
          ],
        ),
      );

      expect(find.byType(MarkdownFolioView), findsNothing);
      expect(find.byType(ToolTimelineRow), findsNothing);

      await tester.tap(find.byType(CollapsibleThoughtRow));
      await tester.pump();
      expect(find.byType(MarkdownFolioView), findsOneWidget);

      await tester.tap(find.byType(GroupedActionRow));
      await tester.pump();
      expect(find.byType(ToolTimelineRow), findsNWidgets(2));
    },
  );

  testWidgets(
    'ComposerDesktopTrailingActions skips keystroke rebuilds when wired to hasTextListenable',
    (tester) async {
      final textCtrl = TextEditingController();
      final hasText = ValueNotifier<bool>(false);
      addTearDown(textCtrl.dispose);
      addTearDown(hasText.dispose);

      var notifications = 0;
      hasText.addListener(() => notifications++);

      await pumpFresh(
        tester,
        ComposerDesktopTrailingActions(
          textController: textCtrl,
          hasTextListenable: hasText,
          hasAttachments: false,
          streaming: false,
          dictating: false,
          canDictate: false,
          canCaptureMic: false,
          liveVoiceActive: false,
          reduceMotionOverride: true,
          onSend: () {},
          onSteerNow: () {},
          onStop: () {},
          onDictate: () {},
          onToggleLive: () {},
        ),
      );

      textCtrl.text = 'h';
      hasText.value = true;
      await tester.pump();
      expect(notifications, 1);

      for (final next in const ['he', 'hel', 'hell', 'hello']) {
        textCtrl.text = next;
        hasText.value = next.trim().isNotEmpty;
        await tester.pump();
      }
      textCtrl.selection = const TextSelection.collapsed(offset: 2);
      await tester.pump();
      expect(notifications, 1);

      textCtrl.clear();
      hasText.value = false;
      await tester.pump();
      expect(notifications, 2);
    },
  );
}
