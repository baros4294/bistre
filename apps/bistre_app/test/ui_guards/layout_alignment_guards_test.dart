import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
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
      var minVisualDim = double.infinity;
      var minHitDim = double.infinity;
      final mobileTargets = <({Rect visual, Rect hit})>[];
      for (final elem in buttons.evaluate()) {
        final box = elem.renderObject as RenderBox?;
        if (box == null || !box.hasSize || box.size.isEmpty) continue;
        final visual = box.localToGlobal(Offset.zero) & box.size;
        if (visual.right <= 0 || visual.left >= 390) continue;
        final d = box.size.shortestSide;
        if (d < minVisualDim) minVisualDim = d;
        final expander = find.descendant(
          of: find.byElementPredicate((e) => identical(e, elem)),
          matching: find.byType(TapTargetExpander),
        );
        var hit = visual;
        if (expander.evaluate().isNotEmpty) {
          final hitBox = expander.evaluate().first.renderObject as RenderBox?;
          if (hitBox != null && hitBox.hasSize) {
            final hd = hitBox.semanticBounds.shortestSide;
            if (hd < minHitDim) minHitDim = hd;
            hit = hitBox.semanticBounds.shift(
              hitBox.localToGlobal(Offset.zero),
            );
          }
        }
        mobileTargets.add((visual: visual, hit: hit));
      }
      final rows = <List<({Rect visual, Rect hit})>>[];
      for (final t in mobileTargets) {
        final row = rows
            .where(
              (r) =>
                  (r.first.visual.center.dy - t.visual.center.dy).abs() <= 20.0,
            )
            .firstOrNull;
        row != null ? row.add(t) : rows.add([t]);
      }
      final overlapViolations = <String>[];
      var minEffectiveTapWidth = double.infinity;
      for (final row in rows) {
        row.sort((a, b) => a.visual.center.dx.compareTo(b.visual.center.dx));
        for (var i = 0; i < row.length; i++) {
          final cur = row[i];
          var effLeft = cur.hit.left;
          var effRight = cur.hit.right;
          if (i > 0) {
            final prev = row[i - 1];
            if (cur.visual.left < prev.visual.right - 0.5) {
              overlapViolations.add(
                'visual overlap ${prev.visual} vs ${cur.visual}',
              );
            }
            effLeft = math.max(
              effLeft,
              (prev.visual.right + cur.visual.left) / 2,
            );
          }
          if (i + 1 < row.length) {
            final next = row[i + 1];
            effRight = math.min(
              effRight,
              (cur.visual.right + next.visual.left) / 2,
            );
          }
          final effW = effRight - effLeft;
          if (effW < minEffectiveTapWidth) minEffectiveTapWidth = effW;
        }
      }
      expect(minVisualDim, greaterThanOrEqualTo(24.0));
      expect(minHitDim, greaterThanOrEqualTo(44.0));
      expect(overlapViolations, isEmpty);
      expect(minEffectiveTapWidth, greaterThanOrEqualTo(36.0));
    },
  );

  testWidgets(
    'Guard 6: rendered Markdown blockquotes, callouts, feed omit bare left bars',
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
      await pumpFresh(
        tester,
        DecoratedBox(
          key: const Key('guard6_bad_bar'),
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(color: theme.accentBrass, width: 3),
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
          find.byKey(const Key('guard6_bad_bar')),
        ),
        hasLength(1),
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
