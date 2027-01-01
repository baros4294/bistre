import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/cost_unavailable_button.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'ui_guard_helpers.dart';

void main() {
  testWidgets(
    'Guard 1: desktop composer action bar siblings share center alignment',
    (tester) async {
      final harness = await ShellHarness.pump(tester);
      addTearDown(harness.dispose);
      expectHorizontalCenterAlignment(tester, <Finder>[
        find.byKey(const Key('composer_add_button')),
        find.byKey(const Key('composer_model_switcher')),
        find.byKey(const ValueKey('composer_send')),
      ]);
    },
  );

  testWidgets(
    'Guard 3: idle sidebar row has zero invisible hover-only trailing gap',
    (tester) async {
      const longTitle =
          'Refactor SQLite WAL actor checkpointing for deterministic zero-blocking reads 01';
      const thread = EngineThread(
        id: 't-guard-3',
        workspaceId: 'ws-guard',
        title: longTitle,
        mode: 'chat',
        createdAtMs: 1700000000000,
        updatedAtMs: 1700000000000,
      );

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 260,
            child: ThreadListTile(
              key: const Key('guard3_idle_tile'),
              thread: thread,
              runState: ThreadRunState.idle,
              isSelected: false,
              isConfirmingDelete: false,
              isGeneratingTitle: false,
              subtitle: null,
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
        find.byKey(const Key('guard3_idle_tile')),
      );
      final titleRect = tester.getRect(find.text(longTitle));
      final trailingGap = tileRect.right - titleRect.right;
      expect(trailingGap, lessThanOrEqualTo(12.0));
      expect(trailingGap, greaterThanOrEqualTo(4.0));
    },
  );

  testWidgets(
    'Guard 4: prose column <= 720 dp at 1440x900, phone buttons >= 44 dp hit',
    (tester) async {
      await pumpFresh(
        tester,
        const ReadingColumn(
          child: SizedBox(
            key: Key('guard4_prose_column'),
            width: double.infinity,
            height: 48,
          ),
        ),
        size: const Size(1440, 900),
        settle: true,
      );
      final proseWidth = tester
          .getSize(find.byKey(const Key('guard4_prose_column')))
          .width;
      expect(proseWidth, lessThanOrEqualTo(720.0));

      final harness = await ShellHarness.pump(
        tester,
        layout: ShellLayout.phone,
      );
      addTearDown(harness.dispose);
      final buttons = find.byType(BistreIconButton);
      expect(buttons, findsWidgets);
      var minHitDim = double.infinity;
      final mobileTargets = <Rect>[];
      for (final elem in buttons.evaluate()) {
        final box = elem.renderObject as RenderBox?;
        if (box == null || !box.hasSize || box.size.isEmpty) continue;
        final rect = box.localToGlobal(Offset.zero) & box.size;
        if (rect.right <= 0 || rect.left >= 390) continue;
        final d = box.size.shortestSide;
        if (d < minHitDim) minHitDim = d;
        mobileTargets.add(rect);
      }
      final rows = <List<Rect>>[];
      for (final rect in mobileTargets) {
        final row = rows
            .where((r) => (r.first.center.dy - rect.center.dy).abs() <= 20.0)
            .firstOrNull;
        row != null ? row.add(rect) : rows.add([rect]);
      }
      final overlapViolations = <String>[];
      for (final row in rows) {
        row.sort((a, b) => a.center.dx.compareTo(b.center.dx));
        for (var i = 1; i < row.length; i++) {
          final prev = row[i - 1], cur = row[i];
          if (cur.left < prev.right - 0.5) {
            overlapViolations.add('hit overlap $prev vs $cur');
          }
        }
      }
      expect(mobileTargets, isNotEmpty);
      expect(minHitDim, greaterThanOrEqualTo(44.0));
      expect(overlapViolations, isEmpty);

      // Verify real edge pointer taps on a phone shell icon button register.
      final addBtn = find.byKey(const Key('composer_add_button'));
      final addRect = tester.getRect(addBtn);
      expect(addRect.shortestSide, greaterThanOrEqualTo(44.0));
      for (final edge in <Offset>[
        Offset(addRect.left + 2, addRect.center.dy),
        Offset(addRect.right - 2, addRect.center.dy),
        Offset(addRect.center.dx, addRect.top + 2),
        Offset(addRect.center.dx, addRect.bottom - 2),
      ]) {
        await tester.tapAt(edge);
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets('Guard 4b: phone compact bars accept edge taps across 44 dp', (
    tester,
  ) async {
    var branchDelta = 0, navOpens = 0, compares = 0, copies = 0, engraved = 0;
    var chipSelected = false;
    const usage = NodeUsageMeta(
      modelId: 'test-chat-model',
      inputTokens: 120,
      outputTokens: 64,
      costKnown: false,
    );
    Future<void> expectEdgeTaps(Finder target, int Function() reads) async {
      final rect = tester.getRect(target);
      expect(rect.shortestSide, greaterThanOrEqualTo(44.0));
      final before = reads();
      for (final pt in <Offset>[
        Offset(rect.left + 2, rect.center.dy),
        Offset(rect.right - 2, rect.center.dy),
        Offset(rect.center.dx, rect.top + 2),
        Offset(rect.center.dx, rect.bottom - 2),
      ]) {
        await tester.tapAt(pt);
        await tester.pump();
      }
      expect(reads() - before, 4);
    }

    await pumpFresh(
      tester,
      Builder(
        builder: (ctx) {
          final theme = BistreTheme.of(ctx), l10n = BistreLocalizations.of(ctx);
          final actionBtn = passageActionBuilder(l10n, dimension: 28);
          return Align(
            alignment: Alignment.topLeft,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                buildPassageBranchPager(
                  theme,
                  l10n,
                  index: 1,
                  total: 3,
                  onDelta: (d) => branchDelta += d,
                  onOpenNavigator: () => navOpens++,
                  onToggleCompare: () => compares++,
                ),
                bistreRow([
                  ?actionBtn(
                    BistreUiIcon.copy,
                    L10nKey.chatActionCopy,
                    () => copies++,
                  ),
                  const CostUnavailableButton(
                    key: Key('guard4b_cost'),
                    usage: usage,
                  ),
                ], spacing: 2),
                bistreRow([
                  EngravedButton(
                    key: const Key('guard4b_engraved'),
                    label: 'Run',
                    compact: true,
                    onPressed: () => engraved++,
                  ),
                  InkChip(
                    key: const Key('guard4b_chip'),
                    label: 'Filter',
                    selected: chipSelected,
                    onSelected: () => chipSelected = !chipSelected,
                  ),
                ], spacing: 4),
              ],
            ),
          );
        },
      ),
      size: const Size(390, 844),
      settle: true,
    );

    final pagerButtons = find.descendant(
      of: find.byKey(const ValueKey<String>('passage_branch_pager')),
      matching: find.byType(BistreIconButton),
    );
    await expectEdgeTaps(pagerButtons.at(0), () => -branchDelta);
    await expectEdgeTaps(pagerButtons.at(1), () => branchDelta);
    await expectEdgeTaps(pagerButtons.at(2), () => compares);
    await expectEdgeTaps(
      find.byKey(const ValueKey<String>('passage_branch_counter')),
      () => navOpens,
    );
    await expectEdgeTaps(find.bySemanticsLabel('Copy'), () => copies);
    await expectEdgeTaps(
      find.byKey(const Key('guard4b_engraved')),
      () => engraved,
    );
    final chipRect = tester.getRect(find.byKey(const Key('guard4b_chip')));
    expect(chipRect.shortestSide, greaterThanOrEqualTo(44.0));
    await tester.tapAt(Offset(chipRect.left + 2, chipRect.top + 2));
    await tester.pump();
    expect(chipSelected, isTrue);

    final costRect = tester.getRect(find.byKey(const Key('guard4b_cost')));
    expect(costRect.shortestSide, greaterThanOrEqualTo(44.0));
    await tester.tapAt(Offset(costRect.left + 2, costRect.bottom - 2));
    await tester.pumpAndSettle();
    expect(find.byType(BistreAnchoredPopover), findsOneWidget);
  });

  testWidgets('Guard 4c: compact bars fit 320 dp at 200% text scale in RTL', (
    tester,
  ) async {
    const usage = NodeUsageMeta(
      modelId: 'test-chat-model',
      inputTokens: 120,
      outputTokens: 64,
      costKnown: false,
    );
    await pumpFresh(
      tester,
      MediaQuery(
        data: const MediaQueryData(
          size: Size(320, 640),
          textScaler: TextScaler.linear(2.0),
        ),
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: Builder(
            builder: (ctx) {
              final theme = BistreTheme.of(ctx);
              final l10n = BistreLocalizations.of(ctx);
              final actionBtn = passageActionBuilder(l10n, dimension: 28);
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  buildPassageBranchPager(
                    theme,
                    l10n,
                    index: 1,
                    total: 3,
                    onDelta: (_) {},
                    onOpenNavigator: () {},
                    onToggleCompare: () {},
                  ),
                  bistreWrap(
                    [
                      ?actionBtn(
                        BistreUiIcon.edit,
                        L10nKey.chatActionEdit,
                        () {},
                      ),
                      ?actionBtn(
                        BistreUiIcon.copy,
                        L10nKey.chatActionCopy,
                        () {},
                      ),
                      ?actionBtn(
                        BistreUiIcon.refresh,
                        L10nKey.chatActionRegenerate,
                        () {},
                      ),
                      const CostUnavailableButton(usage: usage),
                    ],
                    spacing: 2,
                    runSpacing: 2,
                  ),
                ],
              );
            },
          ),
        ),
      ),
      size: const Size(320, 640),
      settle: true,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Guard 6: folio margin rules use thin directional start borders (<= 2.5 dp) and forbid physical left or oversized bars',
    (tester) async {
      const sampleMarkdown = '''
> Archival quotation rendered inside a rounded container.

> [!WARNING]
> Checkpoints pause briefly while WAL frames flush.
''';
      await pumpFresh(
        tester,
        SizedBox(
          width: 640,
          child: MarkdownFolioView(
            key: const Key('guard6_markdown_view'),
            markdown: sampleMarkdown,
            reduceMotionOverride: true,
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );
      expect(find.textContaining('Archival quotation'), findsOneWidget);
      expectNoStandaloneColorizedBlockquoteBars(
        tester,
        find.byKey(const Key('guard6_markdown_view')),
      );

      final harness = await ShellHarness.pump(
        tester,
        gateway: seedBranchedGateway(),
      );
      addTearDown(harness.dispose);
      expectNoStandaloneColorizedBlockquoteBars(
        tester,
        find.byType(FolioMessageFeed),
      );

      final theme = BistreThemePreset.presets.first.theme;
      // Thin directional gilt/vermilion margin rule (<= 2.5 dp) is valid.
      await pumpFresh(
        tester,
        DecoratedBox(
          key: const Key('guard6_good_rule'),
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(color: theme.accentWax, width: 2.0),
            ),
          ),
          child: const SizedBox(width: 120, height: 24),
        ),
        size: const Size(320, 120),
        settle: true,
      );
      expect(
        findStandaloneColorizedBlockquoteViolations(
          tester,
          find.byKey(const Key('guard6_good_rule')),
        ),
        isEmpty,
      );

      // Oversized (> 2.5 dp) directional bar or physical non-RTL Border(left) fails.
      await pumpFresh(
        tester,
        Column(
          key: const Key('guard6_bad_bars'),
          mainAxisSize: MainAxisSize.min,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: theme.accentBrass, width: 3.5),
                ),
              ),
              child: const SizedBox(width: 120, height: 24),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: theme.accentWax, width: 2.0),
                ),
              ),
              child: const SizedBox(width: 120, height: 24),
            ),
          ],
        ),
        size: const Size(320, 120),
        settle: true,
      );
      expect(
        findStandaloneColorizedBlockquoteViolations(
          tester,
          find.byKey(const Key('guard6_bad_bars')),
        ),
        hasLength(2),
      );
    },
  );

  testWidgets('Guard 10: touch viewport sidebar tile meets 44 dp min height', (
    tester,
  ) async {
    const thread = EngineThread(
      id: 't-guard-10',
      workspaceId: 'ws-guard',
      title: 'Touch viewport thread row',
      mode: 'chat',
      createdAtMs: 1700000000000,
      updatedAtMs: 1700000000000,
    );
    await pumpFresh(
      tester,
      Align(
        alignment: AlignmentDirectional.topStart,
        child: SizedBox(
          width: 280,
          child: ThreadListTile(
            key: const Key('guard10_touch_tile'),
            thread: thread,
            runState: ThreadRunState.idle,
            isSelected: true,
            isConfirmingDelete: false,
            isGeneratingTitle: false,
            subtitle: null,
            onTap: () {},
            onTogglePin: () {},
            onRename: () {},
            onRegenerateTitle: () {},
            onRequestDelete: () {},
          ),
        ),
      ),
      size: const Size(390, 844),
      settle: true,
    );
    final rect = tester.getRect(find.byKey(const Key('guard10_touch_tile')));
    expect(rect.height, greaterThanOrEqualTo(44.0));
  });
}
