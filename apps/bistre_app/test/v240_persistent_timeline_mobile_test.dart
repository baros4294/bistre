import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';
import 'support/shell_harness.dart';

Widget _wrap(BistreLocalizationController l10n, Widget child) =>
    BistreLocalizations(
      controller: l10n,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: BistreTheme(
          data: BistreThemeData.warmSepia,
          child: SingleChildScrollView(child: child),
        ),
      ),
    );

void main() {
  test('formatDuration rolls seconds into minutes, hours, and days', () {
    final l10n = loadDiskCatalogs();

    expect(l10n.formatDuration(0), '0s');
    expect(l10n.formatDuration(450, subSecondDecimals: true), '0.5s');
    expect(l10n.formatDuration(59000), '59s');
    expect(l10n.formatDuration(60000), '1m');
    expect(l10n.formatDuration(61000), '1m 1s');
    expect(l10n.formatDuration(281000), '4m 41s');
    expect(l10n.formatDuration(3600000), '1h');
    expect(l10n.formatDuration(3660000), '1h 1m');
    expect(l10n.formatDuration(90000000), '1d 1h');

    // Localized units in Vietnamese and Arabic.
    l10n.setLocale('vi');
    expect(l10n.formatDuration(61000), isNot('1m 1s'));
    expect(l10n.formatDuration(3600000), isNotEmpty);

    l10n.setLocale('ar');
    expect(l10n.formatDuration(61000), isNotEmpty);
    expect(l10n.formatDuration(90000000), isNotEmpty);
  });

  testWidgets(
    'UnifiedThinkingToolDrawer renders live Markdown peek without raw markers and offers bottom Collapse on long thoughts',
    (tester) async {
      final l10n = loadDiskCatalogs();
      final longThought = List<String>.filled(
        18,
        'Verifying **bold heading** and `inline_code` before answering.',
      ).join('\n\n');

      // 1. Collapsed streaming peek renders real Markdown (no raw `**`).
      await tester.pumpWidget(
        _wrap(
          l10n,
          UnifiedThinkingToolDrawer(
            steps: const <TurnTimelineStep>[],
            liveThinking:
                '**Checking root cause**\nInspecting `continue_turn` wiring.',
            isStreaming: true,
            onCopyCode: (_) {},
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byWidgetPredicate((w) => w is MarkdownFolioView && w.compact),
        findsOneWidget,
      );
      final peekText = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.textSpan?.toPlainText() ?? t.data ?? '')
          .join('\n');
      expect(peekText, contains('Checking root cause'));
      expect(peekText, isNot(contains('**Checking')));

      // 2. Expanded long thought renders bottom Collapse button that collapses the drawer.
      await tester.pumpWidget(
        _wrap(
          l10n,
          UnifiedThinkingToolDrawer(
            steps: <TurnTimelineStep>[
              ThoughtTimelineStep(
                id: 'th-long',
                index: 1,
                text: longThought,
                durationMs: 75000,
              ),
            ],
            totalDurationMs: 75000,
            autoCollapse: false,
            onCopyCode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('1m 15s'), findsOneWidget);
      final collapseBtn = find.text(l10n.t(L10nKey.chatCollapse));
      expect(collapseBtn, findsOneWidget);
      await tester.tap(collapseBtn);
      await tester.pumpAndSettle();
      expect(find.text(l10n.t(L10nKey.chatCollapse)), findsNothing);
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer displays collapsed consequence summary and trailing action count',
    (tester) async {
      final l10n = loadDiskCatalogs();
      await tester.pumpWidget(
        _wrap(
          l10n,
          UnifiedThinkingToolDrawer(
            steps: const <TurnTimelineStep>[
              ToolTimelineStep(
                entry: ToolActivityEntry(
                  id: 'r1',
                  toolName: 'read',
                  summary: 'read lib.rs',
                  status: 'completed',
                ),
              ),
              ToolTimelineStep(
                entry: ToolActivityEntry(
                  id: 'r2',
                  toolName: 'read',
                  summary: 'read main.rs',
                  status: 'completed',
                ),
              ),
              ToolTimelineStep(
                entry: ToolActivityEntry(
                  id: 'g1',
                  toolName: 'grep',
                  summary: 'grep run_turn',
                  status: 'completed',
                ),
              ),
              ToolTimelineStep(
                entry: ToolActivityEntry(
                  id: 'w1',
                  toolName: 'web_search',
                  summary: 'web_search bistre docs',
                  status: 'completed',
                ),
              ),
            ],
            totalDurationMs: 65000,
            onCopyCode: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Explored 2 files, 1 search, 1 web search'),
        findsOneWidget,
      );
      expect(find.textContaining('4 actions'), findsOneWidget);
      expect(find.textContaining('1m 5s'), findsOneWidget);
    },
  );

  testWidgets(
    'streaming turn displays single Thinking label and no duplicate speaker status',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      final threadId = shell.controller.activeThread!.id;
      shell.gateway
        ..emit(RunStartedEvent(threadId: threadId, nodeId: 'live-1'))
        ..emit(
          ThinkingDeltaEvent(
            threadId: threadId,
            nodeId: 'live-1',
            delta: '**Drafting answer**\nChecking invariants.',
          ),
        );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final thinkingLabels = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => (t.textSpan?.toPlainText() ?? t.data ?? '').trim())
          .where((s) => s == shell.t(L10nKey.chatThinkingLabel))
          .toList();
      expect(thinkingLabels.length, 1);

      shell.gateway.emit(
        RunFinishedEvent(
          threadId: threadId,
          nodeId: 'live-1',
          cancelled: false,
        ),
      );
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets(
    'Act | Plan modes, Persistent default toggle, and inline Continue action call continueTurn',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      expect(shell.controller.isPersistentMode, isTrue);
      expect(shell.controller.activeThread!.mode, 'act');

      // Switch to Plan via composer slash command and back to Act via /build legacy alias.
      final composer = find.byType(EditableText).last;
      await tester.enterText(composer, '/plan');
      await tester.pumpAndSettle();
      await tester.tap(find.text('/plan').first);
      await tester.pumpAndSettle();
      expect(shell.controller.activeThread!.mode, 'plan');

      await tester.enterText(composer, '/build');
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(shell.controller.activeThread!.mode, 'act');

      // Render an interrupted assistant node and tap inline Continue.
      final threadId = shell.controller.activeThread!.id;
      shell.gateway
        ..addSeedNode(
          EngineNode(
            id: 'u1',
            threadId: threadId,
            role: 'user',
            content: 'Explain self-healing streams.',
            createdAtMs: 1000,
          ),
        )
        ..addSeedNode(
          EngineNode(
            id: 'a1',
            threadId: threadId,
            parentId: 'u1',
            role: 'assistant',
            content: 'Partial explanation before EOF...',
            createdAtMs: 2000,
            interrupted: true,
          ),
        );
      await shell.controller.selectThread(threadId);
      await tester.pumpAndSettle();

      final continueLabel = shell.t(L10nKey.chatActionContinue);
      expect(find.text(continueLabel), findsOneWidget);
      await tester.tap(find.text(continueLabel));
      await tester.pump();

      expect(
        shell.gateway.calls.any(
          (c) =>
              c.method == 'continueTurn' && c.args['assistantNodeId'] == 'a1',
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'phone openSettings(providers) lands on Providers page and AnchoredPopoverRegistry dismisses top popover',
    (tester) async {
      final shell = await ShellHarness.pump(tester, layout: ShellLayout.phone);
      var dismissed = false;
      void dismiss() {
        dismissed = true;
      }

      AnchoredPopoverRegistry.register(dismiss);
      expect(AnchoredPopoverRegistry.dismissTop(), isTrue);
      expect(dismissed, isTrue);
      expect(AnchoredPopoverRegistry.dismissTop(), isFalse);

      shell.controller.openSettings(SettingsTab.providers);
      await tester.pumpAndSettle();
      // Deep link jumps straight into Providers content on phone (not the settings index).
      expect(
        find.text(shell.t(L10nKey.settingsTabProviders)),
        findsAtLeastNWidgets(1),
      );
      expect(find.text(shell.t(L10nKey.settingsSubAppearance)), findsNothing);
    },
  );

  testWidgets(
    'QuillInput hides its placeholder on the first typed character even when parent does not rebuild',
    (tester) async {
      final l10n = loadDiskCatalogs();
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(ctrl.dispose);
      addTearDown(focus.dispose);

      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: Overlay(
                initialEntries: <OverlayEntry>[
                  OverlayEntry(
                    builder: (_) => Center(
                      child: QuillInput(
                        controller: ctrl,
                        focusNode: focus,
                        placeholder: 'Project name',
                        maxLines: 1,
                        onSubmitted: () {},
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Project name'), findsOneWidget);

      await tester.enterText(find.byType(EditableText), 'a');
      await tester.pump();
      expect(
        find.text('Project name'),
        findsNothing,
        reason: 'placeholder must disappear immediately on the first character',
      );

      await tester.enterText(find.byType(EditableText), '');
      await tester.pump();
      expect(find.text('Project name'), findsOneWidget);
    },
  );
}
