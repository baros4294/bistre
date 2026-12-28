import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_table_card.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_gateway.dart' show GalleryGateway;
import '../support/shell_harness.dart';

void main() {
  testWidgets(
    'Mermaid horizontal flowchart uses compact canvas height and disposes painters',
    (tester) async {
      const source = 'flowchart LR\n  A[Spec] --> B[Rust]\n  B --> C[Folio]';
      final size = MermaidCanvasView.debugComputeCanvasSize(source);

      expect(size.height, lessThan(100));
      expect(size.width, greaterThanOrEqualTo(420));

      await pumpThemed(
        tester,
        MermaidCanvasView(source: source, onCopySource: (_) {}),
        size: const Size(720, 320),
        settle: true,
      );
      expect(find.byType(MermaidCanvasView), findsOneWidget);
      expect(tester.takeException(), isNull);

      await pumpThemed(tester, const SizedBox.shrink(), settle: true);
      expect(MermaidCanvasView.debugActiveTextPainters, 0);
    },
  );

  testWidgets(
    'Markdown table uses warm hairline borders, high-contrast fallback, and tabular figures',
    (tester) async {
      const md = '| Layer | Latency |\n| --- | ---: |\n| Engine | 1.4 ms |';
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
        ),
        size: const Size(720, 400),
        settle: true,
      );

      final table = tester.widget<Table>(find.byType(Table));
      expect(
        table.border?.horizontalInside.color,
        BistreThemeData.warmSepia.borderHairline,
      );
      final cellText = tester.widget<RichText>(
        find.text('1.4 ms', findRichText: true),
      );
      final span = cellText.text as TextSpan;
      final features = <FontFeature>[
        ...?span.style?.fontFeatures,
        for (final child in span.children ?? const <InlineSpan>[])
          ...?child.style?.fontFeatures,
      ];
      expect(features, contains(const FontFeature.tabularFigures()));

      final hc = BistreThemeData.resolve(isDark: false, highContrast: true);
      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
        ),
        theme: hc,
        size: const Size(720, 400),
        settle: true,
      );
      final hcTable = tester.widget<Table>(find.byType(Table));
      expect(hcTable.border?.horizontalInside.color, hc.borderControl);
    },
  );

  testWidgets(
    'ToolDiffViewer unifies file path and diff stats in header and hides redundant file headers',
    (tester) async {
      const diff =
          '--- a/lib/main.dart\n'
          '+++ b/lib/main.dart\n'
          '@@ -10,2 +10,2 @@\n'
          '-oldVal\n'
          '+newVal\n';
      await pumpThemed(
        tester,
        const SingleChildScrollView(
          child: ToolDiffViewer(diffText: diff, filePath: 'lib/main.dart'),
        ),
        size: const Size(820, 420),
        settle: true,
      );

      final header = find.byKey(const ValueKey<String>('tool_diff_header'));
      expect(header, findsOneWidget);
      expect(
        find.descendant(of: header, matching: find.text('lib/main.dart')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('+1')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: header, matching: find.text('-1')),
        findsOneWidget,
      );
      expect(find.textContaining('--- a/lib/main.dart'), findsNothing);
      expect(
        find.textContaining('-oldVal', findRichText: true),
        findsOneWidget,
      );

      await tester.tap(find.text('Split'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer renders isolated StreamingPulseDot for running tool and honors reducedEffects',
    (tester) async {
      const runningStep = ToolTimelineStep(
        entry: ToolActivityEntry(
          id: 't-run-1',
          threadId: 'th-1',
          toolName: 'Shell',
          status: 'running',
          summary: 'cargo test',
        ),
      );
      final drawer = UnifiedThinkingToolDrawer(
        steps: const <TurnTimelineStep>[runningStep],
        isStreaming: true,
        onCopyCode: (_) {},
      );

      await pumpThemed(
        tester,
        SingleChildScrollView(child: drawer),
        size: const Size(760, 420),
      );
      await tester.pump(const Duration(milliseconds: 64));
      final pulseFinder = find.byType(StreamingPulseDot);
      expect(pulseFinder, findsOneWidget);
      expect(
        find.ancestor(of: pulseFinder, matching: find.byType(RepaintBoundary)),
        findsWidgets,
      );

      final hc = BistreThemeData.resolve(isDark: false, highContrast: true);
      await pumpThemed(
        tester,
        SingleChildScrollView(child: drawer),
        theme: hc,
        size: const Size(760, 420),
        settle: true,
      );
      expect(find.byType(StreamingPulseDot), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BranchCompareCanvas aligns active and compare branch bodies on the same baseline in LTR and RTL',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Baseline Compare', updatedAtMs: 2000);
      final u = gw.seedNode(threadId: th.id, role: 'user', content: 'Compare');
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Alpha branch opening line.',
      );
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Beta branch opening line.\n\nExtra paragraph to create unequal column heights.',
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.selectThread(th.id);
      ctrl.setCompareViewMode(u.id, BranchCompareViewMode.sideBySide);

      for (final locale in const <String>['en', 'ar']) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: BranchCompareCanvas(
              controller: ctrl,
              parentKey: u.id,
              activeIndex: 1,
              onSelectBranch: (_) {},
              onClose: () {},
            ),
          ),
          size: const Size(920, 600),
          locale: locale,
          settle: true,
        );
        final panes = find.descendant(
          of: find.byType(BranchCompareCanvas),
          matching: find.byType(MarkdownFolioView),
        );
        expect(panes, findsNWidgets(2), reason: 'locale=$locale');
        final firstTop = tester.getTopLeft(panes.at(0)).dy;
        final secondTop = tester.getTopLeft(panes.at(1)).dy;
        expect(firstTop, closeTo(secondTop, 0.5), reason: 'locale=$locale');
      }
    },
  );

  testWidgets(
    'ToolDiffViewer pins Split/Unified toggle flush to far end in LTR and RTL and ellipsizes long paths',
    (tester) async {
      const diff =
          '--- a/crates/bistre-storage/src/wal.rs\n'
          '+++ b/crates/bistre-storage/src/wal.rs\n'
          '@@ -1,2 +1,2 @@\n'
          '-synchronous = FULL\n'
          '+synchronous = NORMAL\n';
      const headerKey = ValueKey<String>('tool_diff_header');
      const toggleKey = ValueKey<String>('tool_diff_mode_toggle');

      // LTR short file path: toggle flush to far right (8 dp end padding).
      await pumpThemed(
        tester,
        const SizedBox(
          width: 680,
          child: ToolDiffViewer(diffText: diff, filePath: 'wal.rs'),
        ),
        size: const Size(820, 420),
        settle: true,
      );
      final ltrHeader = tester.getRect(find.byKey(headerKey));
      final ltrToggle = tester.getRect(find.byKey(toggleKey));
      expect(ltrToggle.right, closeTo(ltrHeader.right - 8.0, 1.0));

      // RTL short file path: toggle flush to far left (8 dp end padding).
      await pumpThemed(
        tester,
        const Directionality(
          textDirection: TextDirection.rtl,
          child: SizedBox(
            width: 680,
            child: ToolDiffViewer(diffText: diff, filePath: 'wal.rs'),
          ),
        ),
        size: const Size(820, 420),
        locale: 'ar',
        settle: true,
      );
      final rtlHeader = tester.getRect(find.byKey(headerKey));
      final rtlToggle = tester.getRect(find.byKey(toggleKey));
      expect(rtlToggle.left, closeTo(rtlHeader.left + 8.0, 1.0));

      // Very long path ellipsizes cleanly without overflow and keeps toggle pinned flush.
      await pumpThemed(
        tester,
        const SizedBox(
          width: 680,
          child: ToolDiffViewer(
            diffText: diff,
            filePath: 'packages/deeply/nested/workspace/directory/structure/with/a/very/long/file/name/for/ellipsis_check.dart',
          ),
        ),
        size: const Size(820, 420),
        settle: true,
      );
      final longHeader = tester.getRect(find.byKey(headerKey));
      final longToggle = tester.getRect(find.byKey(toggleKey));
      expect(longToggle.right, closeTo(longHeader.right - 8.0, 1.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Branched AI response omits redundant Tip callout while keeping 2/2 switching and inline compare',
    (tester) async {
      final gw = GalleryGateway(connected: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(h.dispose);

      expect(find.textContaining('Tip: Switch between versions'), findsNothing);
      expect(find.text('2 / 2'), findsWidgets);

      final prevBtn = find.bySemanticsLabel('Previous version');
      expect(prevBtn, findsWidgets);
      await tester.tap(prevBtn.first);
      await tester.pumpAndSettle();
      expect(find.text('1 / 2'), findsWidgets);

      final compareBtn = find.bySemanticsLabel(
        h.l10n.t(L10nKey.chatBranchCompare),
      );
      expect(compareBtn, findsWidgets);
      await tester.tap(compareBtn.first);
      await tester.pumpAndSettle();
      expect(find.byType(BranchCompareCanvas), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BranchCompareCanvas shows Branch N title and singular turn count in wide and compact viewports',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Active Header', updatedAtMs: 2000);
      final u = gw.seedNode(threadId: th.id, role: 'user', content: 'Compare');
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Alpha reply.',
      );
      gw.seedNode(
        threadId: th.id,
        parentId: u.id,
        role: 'assistant',
        content: 'Beta reply.',
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.selectThread(th.id);

      for (final size in const <Size>[Size(920, 600), Size(360, 640)]) {
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: BranchCompareCanvas(
              controller: ctrl,
              parentKey: u.id,
              activeIndex: 1,
              onSelectBranch: (_) {},
              onClose: () {},
            ),
          ),
          size: size,
          settle: true,
        );
        expect(
          find.textContaining('Branch 2', findRichText: true),
          findsAtLeastNWidgets(1),
        );
        expect(
          find.textContaining('Branch 1', findRichText: true),
          findsAtLeastNWidgets(1),
        );
        expect(
          find.textContaining('1 turn', findRichText: true),
          findsAtLeastNWidgets(2),
        );
        expect(
          find.textContaining('1 turns', findRichText: true),
          findsNothing,
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'chat.branch.compare_turns formats CLDR ICU plurals across en, ar, and vi',
    (tester) async {
      final en = await pumpThemed(tester, const SizedBox.shrink());
      expect(en.t(L10nKey.chatBranchCompareTurns, {'count': 1}), '1 turn');
      expect(en.t(L10nKey.chatBranchCompareTurns, {'count': 2}), '2 turns');

      final ar = await pumpThemed(
        tester,
        const SizedBox.shrink(),
        locale: 'ar',
      );
      expect(ar.t(L10nKey.chatBranchCompareTurns, {'count': 0}), '0 أدوار');
      expect(ar.t(L10nKey.chatBranchCompareTurns, {'count': 1}), 'دور واحد');
      expect(ar.t(L10nKey.chatBranchCompareTurns, {'count': 2}), 'دوران');
      expect(ar.t(L10nKey.chatBranchCompareTurns, {'count': 3}), '3 أدوار');
      expect(ar.t(L10nKey.chatBranchCompareTurns, {'count': 11}), '11 دورًا');
      expect(ar.t(L10nKey.chatBranchCompareTurns, {'count': 100}), '100 دور');

      final vi = await pumpThemed(
        tester,
        const SizedBox.shrink(),
        locale: 'vi',
      );
      expect(vi.t(L10nKey.chatBranchCompareTurns, {'count': 1}), '1 lượt');
      expect(vi.t(L10nKey.chatBranchCompareTurns, {'count': 3}), '3 lượt');
    },
  );

  testWidgets(
    'MarkdownTableCard keeps single-line header at 200% scale on 320 dp phone and BranchFoldBannerCard preserves LTR prose in RTL Arabic',
    (tester) async {
      const block = TableDisplayBlock(
        id: 'tbl-1',
        header: <DisplayTableCell>[
          DisplayTableCell(
            runs: <DisplayRun>[
              DisplayRun(kind: DisplayRunKind.text, text: 'Region'),
            ],
            plain: 'Region',
          ),
          DisplayTableCell(
            runs: <DisplayRun>[
              DisplayRun(kind: DisplayRunKind.text, text: 'Spend'),
            ],
            plain: 'Spend',
          ),
          DisplayTableCell(
            runs: <DisplayRun>[
              DisplayRun(kind: DisplayRunKind.text, text: 'Delta'),
            ],
            plain: 'Delta',
          ),
          DisplayTableCell(
            runs: <DisplayRun>[
              DisplayRun(kind: DisplayRunKind.text, text: 'Status'),
            ],
            plain: 'Status',
          ),
        ],
        alignments: <TextAlign>[
          TextAlign.start,
          TextAlign.end,
          TextAlign.end,
          TextAlign.start,
        ],
        rows: <List<DisplayTableCell>>[
          <DisplayTableCell>[
            DisplayTableCell(
              runs: <DisplayRun>[
                DisplayRun(kind: DisplayRunKind.text, text: 'eu-west-1'),
              ],
              plain: 'eu-west-1',
            ),
            DisplayTableCell(
              runs: <DisplayRun>[
                DisplayRun(kind: DisplayRunKind.text, text: '48,210'),
              ],
              plain: '48,210',
            ),
            DisplayTableCell(
              runs: <DisplayRun>[
                DisplayRun(kind: DisplayRunKind.text, text: '+12%'),
              ],
              plain: '+12%',
            ),
            DisplayTableCell(
              runs: <DisplayRun>[
                DisplayRun(kind: DisplayRunKind.text, text: 'OK'),
              ],
              plain: 'OK',
            ),
          ],
        ],
        csv: 'Region,Spend,Delta,Status\neu-west-1,48210,+12%,OK',
        markdown: '| Region | Spend | Delta | Status |',
      );
      await pumpThemed(
        tester,
        SizedBox(
          width: 300,
          child: MarkdownTableCard(
            block: block,
            renderMath: false,
            onCopyCode: (_) {},
            onOpenLink: (_) {},
          ),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        withOverlay: false,
      );
      await tester.pumpAndSettle();
      final headerText = tester.widget<Text>(
        find.descendant(
          of: find.byType(MarkdownTableCard),
          matching: find.textContaining('Table'),
        ),
      );
      expect(headerText.maxLines, 1);
      expect(headerText.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);

      await pumpThemed(
        tester,
        const BranchFoldBannerCard(
          fold: EngineRenderBranchFold(
            foldedBranchHead: 'head-1',
            foldedCount: 4,
            summary: 'Summarized earlier WAL lock audit notes.',
          ),
        ),
        locale: 'ar',
        textScale: 2.0,
        withOverlay: false,
      );
      final summaryText = tester.widget<Text>(
        find.text('Summarized earlier WAL lock audit notes.'),
      );
      expect(summaryText.textDirection, TextDirection.ltr);
    },
  );
}
