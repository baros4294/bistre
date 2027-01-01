import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/branch_compare_wire.dart';
import 'package:bistre_app/design/controls/bistre_diagnostic_banner.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_header.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'ui_guard_helpers.dart';

void main() {
  testWidgets('Guard 11: branch compare pickers align cleanly', (tester) async {
    const frame = BranchCompareFrame(
      parentKey: 'p-1',
      activeIndex: 0,
      compareIndex: 1,
      siblings: <BranchSiblingSummary>[
        BranchSiblingSummary(
          id: 'n-a',
          index: 0,
          total: 2,
          role: 'assistant',
          modelId: kTestChatModel,
          preview: 'Primary WAL implementation',
          createdAtMs: 1700000000000,
          descendantCount: 1,
          tokenCount: 120,
          wordCount: 40,
          isActive: true,
          isCompared: false,
        ),
        BranchSiblingSummary(
          id: 'n-b',
          index: 1,
          total: 2,
          role: 'assistant',
          modelId: kTestProModel,
          preview: 'Alternative single-writer actor',
          createdAtMs: 1700000001000,
          descendantCount: 1,
          tokenCount: 135,
          wordCount: 45,
          isActive: false,
          isCompared: true,
        ),
      ],
      addedLines: 4,
      removedLines: 2,
      unchangedLines: 8,
      wordDelta: 5,
    );

    Widget buildHeader({required bool compact}) => BranchCompareHeader(
      frame: frame,
      activeIndex: 0,
      safeBase: 0,
      safeCompare: 1,
      viewMode: BranchCompareViewMode.diffHighlight,
      promoteTarget: 1,
      compact: compact,
      reduceMotionOverride: true,
      swapAnimation: kAlwaysCompleteAnimation,
      swapTurns: 0,
      isSwapTransition: false,
      onSelectBase: (_) {},
      onSelectCompare: (_) {},
      onSwap: () {},
      onSelectMode: (_) {},
      onPromote: (_) {},
      onClose: () {},
    );

    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(width: 390, child: buildHeader(compact: true)),
      ),
      size: const Size(390, 400),
      settle: true,
    );
    expectUniformColumnControls(tester, <Finder>[
      find.byKey(const ValueKey<String>('branch_compare_picker_a')),
      find.byKey(const ValueKey<String>('branch_compare_picker_b')),
    ]);

    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(width: 900, child: buildHeader(compact: false)),
      ),
      size: const Size(960, 240),
      settle: true,
    );
    final rectA = tester.getRect(
      find.byKey(const ValueKey<String>('branch_compare_picker_a')),
    );
    final rectB = tester.getRect(
      find.byKey(const ValueKey<String>('branch_compare_picker_b')),
    );
    expect((rectA.width - rectB.width).abs(), lessThanOrEqualTo(0.5));
    expect((rectA.center.dy - rectB.center.dy).abs(), lessThanOrEqualTo(1.5));
  });

  testWidgets('Guard 12: branch pager aligns siblings, supports arrow keys', (
    tester,
  ) async {
    int? stepped;
    await pumpFresh(
      tester,
      Center(
        child: Builder(
          builder: (context) => buildPassageBranchPager(
            BistreTheme.of(context),
            BistreLocalizations.of(context),
            index: 1,
            total: 3,
            onDelta: (d) => stepped = d,
            onOpenNavigator: () {},
            onToggleCompare: () {},
          ),
        ),
      ),
      size: const Size(480, 160),
      settle: true,
    );

    final counter = find.byKey(
      const ValueKey<String>('passage_branch_counter'),
    );
    final buttons = find.descendant(
      of: find.byKey(const ValueKey<String>('passage_branch_pager')),
      matching: find.byType(BistreIconButton),
    );
    expect(buttons, findsNWidgets(3));
    expectHorizontalCenterAlignment(tester, <Finder>[
      buttons.at(0),
      counter,
      buttons.at(1),
      buttons.at(2),
    ]);

    Focus.of(
      tester.element(
        find.descendant(of: counter, matching: find.byType(DecoratedBox)).first,
      ),
    ).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(stepped, 1);
  });

  testWidgets(
    'Guard 13: thinking pill stays compact and todo ledger chevron aligns to trailing edge',
    (tester) async {
      const todo = EngineTodoItemRecord(
        id: 'todo-1',
        threadId: 'thread-1',
        title: 'Inspect WAL checkpoint',
        status: 'in_progress',
        updatedAtMs: 1700000000000,
      );
      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: BistreSpacing.s8,
              children: <Widget>[
                UnifiedThinkingToolDrawer(
                  key: const Key('guard13_thinking_drawer'),
                  steps: const <TurnTimelineStep>[
                    ThoughtTimelineStep(
                      id: 'th-1',
                      index: 0,
                      text: 'Checking WAL checkpoint invariants.',
                      durationMs: 2100,
                    ),
                  ],
                  totalDurationMs: 2100,
                  reduceMotionOverride: true,
                  onCopyCode: (_) {},
                ),
                const SharedTodoLedgerBar(
                  key: Key('guard13_todo_ledger'),
                  todos: <EngineTodoItemRecord>[todo],
                  reduceMotionOverride: true,
                ),
              ],
            ),
          ),
        ),
        size: const Size(640, 320),
        settle: true,
      );

      final drawerRect = tester.getRect(
        find.byKey(const Key('guard13_thinking_drawer')),
      );
      final drawerChevron = tester.getRect(
        find.descendant(
          of: find.byKey(const Key('guard13_thinking_drawer')),
          matching: find.byType(VSyncDisclosureChevron),
        ),
      );
      final ledgerRect = tester.getRect(
        find.byKey(const Key('guard13_todo_ledger')),
      );
      final ledgerChevron = tester.getRect(
        find.byKey(const Key('shared_todo_header_chevron')),
      );
      expect(drawerChevron.left, greaterThan(drawerRect.left));
      expect(drawerChevron.right, lessThan(drawerRect.left + 240.0));
      expect(ledgerRect.right - ledgerChevron.right, lessThanOrEqualTo(20.0));
    },
  );

  testWidgets('Guard 14: diagnostic banner tints critical errors, aligns row', (
    tester,
  ) async {
    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(
          width: 560,
          child: Builder(
            builder: (context) {
              final theme = BistreTheme.of(context);
              final l10n = BistreLocalizations.of(context);
              return Column(
                mainAxisSize: MainAxisSize.min,
                spacing: BistreSpacing.s8,
                children: <Widget>[
                  buildDiagnosticBannerSurface(
                    theme,
                    l10n,
                    key: const Key('guard14_error_banner'),
                    dotColor: theme.statusErr,
                    message: 'Spending limit reached.',
                    reduceMotionOverride: true,
                    icon: BistreUiIcon.info,
                    actions: <Widget>[
                      EngravedButton(
                        key: const Key('guard14_btn_raise'),
                        label: '+1.00',
                        primary: true,
                        compact: true,
                        onPressed: () {},
                      ),
                      EngravedButton(
                        key: const Key('guard14_btn_settings'),
                        label: 'Limit',
                        quiet: true,
                        compact: true,
                        onPressed: () {},
                      ),
                    ],
                  ),
                  buildDiagnosticBannerSurface(
                    theme,
                    l10n,
                    key: const Key('guard14_info_banner'),
                    dotColor: theme.accentBrass,
                    message: 'Retrying request.',
                    reduceMotionOverride: true,
                    icon: BistreUiIcon.info,
                  ),
                ],
              );
            },
          ),
        ),
      ),
      size: const Size(640, 320),
      settle: true,
    );

    expectHorizontalCenterAlignment(tester, <Finder>[
      find.byKey(const Key('guard14_btn_raise')),
      find.byKey(const Key('guard14_btn_settings')),
    ]);

    final errBox = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byKey(const Key('guard14_error_banner')),
        matching: find.byKey(const Key('diagnostic_banner_surface')),
      ),
    );
    final infoBox = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byKey(const Key('guard14_info_banner')),
        matching: find.byKey(const Key('diagnostic_banner_surface')),
      ),
    );
    final errDec = errBox.decoration as BoxDecoration;
    final infoDec = infoBox.decoration as BoxDecoration;
    expect(errDec.color, isNot(equals(infoDec.color)));
    expect(errDec.border, isNot(equals(infoDec.border)));
  });
}
