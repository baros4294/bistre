import 'dart:ui' as ui;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/overlays/overflow_menu_button.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart'
    show ComposerPopoverAnchorScope;
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/streaming_passage_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_table_card.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_model.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_thread_tile.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const Size _kDesktop1440 = Size(1440, 900);

const TableDisplayBlock _kSampleTableBlock = TableDisplayBlock(
  id: 'tbl-1',
  alignments: [TextAlign.left, TextAlign.right],
  header: [
    DisplayTableCell(
      runs: [DisplayRun(kind: DisplayRunKind.text, text: 'Layer')],
      plain: 'Layer',
    ),
    DisplayTableCell(
      runs: [DisplayRun(kind: DisplayRunKind.text, text: 'Budget')],
      plain: 'Budget',
    ),
  ],
  rows: [
    [
      DisplayTableCell(
        runs: [DisplayRun(kind: DisplayRunKind.text, text: 'Storage')],
        plain: 'Storage',
      ),
      DisplayTableCell(
        runs: [DisplayRun(kind: DisplayRunKind.text, text: '15 ms')],
        plain: '15 ms',
      ),
    ],
  ],
  csv: 'Layer,Budget\nStorage,15 ms',
  markdown: '| Layer | Budget |\n| --- | ---: |\n| Storage | 15 ms |',
);

RecordingStubGateway _seedBranchedGateway({bool withAssistant = false}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  if (withAssistant) {
    gw.assistants.add(
      const EngineAssistant(
        id: 'ast-rust',
        name: 'Rust Architect',
        roleSubtitle: 'Systems architecture',
        systemPrompt: 'Focus on correctness.',
        defaultMode: 'act',
        badgeCode: 'RA',
        isBuiltin: false,
        createdAtMs: 1000,
      ),
    );
  }
  final thread = gw.seedThread(title: 'WAL checkpoint design');
  final user = gw.seedNode(
    threadId: thread.id,
    role: 'user',
    content: 'How should we keep SQLite WAL checkpoints fast?',
  );
  gw.seedNode(
    threadId: thread.id,
    parentId: user.id,
    role: 'assistant',
    content: 'Keep one dedicated writer thread behind a bounded channel.',
    meta: const {'model_id': kTestChatModel},
  );
  gw.seedNode(
    threadId: thread.id,
    parentId: user.id,
    role: 'assistant',
    content: 'Use WAL with PRAGMA synchronous = NORMAL for short readers.',
    meta: const {'model_id': kTestProModel},
  );
  return gw;
}

List<String> _findLeftAccentBars(WidgetTester tester, Finder root) {
  final hits = <String>[];
  void visit(Element el) {
    final w = el.widget;
    final box = el.renderObject;
    if (box is RenderBox && box.hasSize && box.attached) {
      final sz = box.size;
      if (sz.width >= 1.5 && sz.width <= 4.5 && sz.height >= 14.0) {
        if (w is ColoredBox && w.color.a > 0) {
          hits.add('ColoredBox(${sz.width}x${sz.height})');
        } else if (w is DecoratedBox && w.decoration is BoxDecoration) {
          final dec = w.decoration as BoxDecoration;
          if (dec.color != null && dec.color!.a > 0) {
            hits.add('DecoratedBox(${sz.width}x${sz.height})');
          }
        }
      }
      if (w is DecoratedBox && w.decoration is BoxDecoration) {
        final border = (w.decoration as BoxDecoration).border;
        if (border is Border &&
            border.left.width >= 1.5 &&
            border.left.color.a > 0 &&
            border.top.width == 0 &&
            border.bottom.width == 0 &&
            border.right.width == 0) {
          hits.add('Border.left(${border.left.width})');
        } else if (border is BorderDirectional &&
            border.start.width >= 1.5 &&
            border.start.color.a > 0 &&
            border.top.width == 0 &&
            border.bottom.width == 0 &&
            border.end.width == 0) {
          hits.add('BorderDirectional.start(${border.start.width})');
        }
      }
    }
    el.visitChildren(visit);
  }

  for (final el in root.evaluate()) {
    visit(el);
  }
  return hits;
}

void main() {
  testWidgets(
    'Guard 15: popovers stay unclipped above composer across text scales',
    (tester) async {
      final h200 = await ShellHarness.pump(
        tester,
        gateway: _seedBranchedGateway(),
        textScale: 2.0,
      );
      addTearDown(h200.dispose);
      configureTestView(tester, _kDesktop1440, textScale: 2.0);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('composer_model_switcher')));
      await tester.pumpAndSettle();
      final pickerRect = tester.getRect(
        find
            .descendant(
              of: find.byType(ModelPickerPopover),
              matching: find.byType(FolioSurface),
            )
            .first,
      );
      final liveComposerForPicker = tester.getRect(
        find.byType(ComposerPopoverAnchorScope).first,
      );
      expect(pickerRect.top, greaterThanOrEqualTo(0.0));
      expect(
        pickerRect.bottom,
        lessThanOrEqualTo(liveComposerForPicker.top + 1.0),
      );
      final reasoningRect = tester.getRect(
        find.byKey(const Key('model_picker_reasoning_row')),
      );
      expect(reasoningRect.bottom, lessThanOrEqualTo(pickerRect.bottom + 0.5));

      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ContextGaugeRing).first);
      await tester.pumpAndSettle();
      final ctxRect = tester.getRect(find.byType(ContextBreakdownPanel));
      final liveComposerForCtx = tester.getRect(
        find.byType(ComposerPopoverAnchorScope).first,
      );
      expect(ctxRect.top, greaterThanOrEqualTo(0.0));
      expect(ctxRect.bottom, lessThanOrEqualTo(liveComposerForCtx.top + 1.0));
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      final h100 = await ShellHarness.pump(
        tester,
        gateway: _seedBranchedGateway(),
      );
      addTearDown(h100.dispose);
      configureTestView(tester, _kDesktop1440);
      await tester.pumpAndSettle();

      final moreBtn = find.descendant(
        of: find.byType(FolioMessageFeed),
        matching: find.byType(BistreOverflowMenuButton),
      );
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: tester.getCenter(moreBtn.last));
      await tester.pumpAndSettle();
      await tester.tap(moreBtn.last);
      await tester.pumpAndSettle();

      final replyMenuItem = find.text(h100.t(L10nKey.chatActionReply));
      expect(replyMenuItem, findsOneWidget);
      final menuRect = tester.getRect(
        find
            .ancestor(of: replyMenuItem, matching: find.byType(FolioSurface))
            .first,
      );
      final liveComposer100 = tester.getRect(
        find.byType(ComposerPopoverAnchorScope).first,
      );
      expect(menuRect.top, greaterThanOrEqualTo(0.0));
      expect(menuRect.bottom, lessThanOrEqualTo(liveComposer100.top + 1.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Guard 16: active rows omit vertical left accent bars', (
    tester,
  ) async {
    final harness = await ShellHarness.pump(
      tester,
      gateway: _seedBranchedGateway(withAssistant: true),
    );
    addTearDown(harness.dispose);
    configureTestView(tester, _kDesktop1440);
    await tester.pumpAndSettle();

    expect(_findLeftAccentBars(tester, find.byType(ThreadListTile)), isEmpty);

    await tester.tap(find.text(harness.t(L10nKey.sidebarTabAssistant)));
    await tester.pumpAndSettle();
    expect(_findLeftAccentBars(tester, find.byType(FolioSidebar)), isEmpty);

    harness.controller.toggleCommandPalette();
    await tester.pumpAndSettle();
    expect(find.byType(CommandPalette), findsOneWidget);
    expect(_findLeftAccentBars(tester, find.byType(CommandPalette)), isEmpty);
    harness.controller.closeCommandPalette();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('composer_model_switcher')));
    await tester.pumpAndSettle();
    expect(
      _findLeftAccentBars(tester, find.byType(ModelPickerPopover)),
      isEmpty,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Guard 17: banners clear scrolled feed without orphaned header bars',
    (tester) async {
      final gw = _seedBranchedGateway();
      gw.on<EngineUpdateCheck>(
        'checkForUpdates',
        (_) => const EngineUpdateCheck(
          currentVersion: kTestCoreVersion,
          latestVersion: kTestNextVersion,
          updateAvailable: true,
          track: 'stable',
          ownershipMode: 'managed',
          signatureVerified: true,
          activeRunsBlocking: false,
          releaseNotes: 'Performance fixes',
          downloadUrl: 'https://example.invalid/bistre.tar.zst',
          sha256Hex: '00',
          downloadSizeBytes: 1024,
          checkedAtMs: 1000,
        ),
      );
      final harness = await ShellHarness.pump(tester, gateway: gw);
      addTearDown(harness.dispose);
      configureTestView(tester, _kDesktop1440);
      await harness.controller.checkForUpdates(background: true);
      await tester.pumpAndSettle();

      final banner = find.byType(FolioTopBanner);
      expect(banner, findsAtLeastNWidgets(1));
      final bannerRect = tester.getRect(banner.first);
      final feedRect = tester.getRect(find.byType(FolioMessageFeed));
      expect(bannerRect.bottom, lessThanOrEqualTo(feedRect.top + 1.0));

      final ctrl = harness.controller;
      const approvalTool = ToolActivityEntry(
        id: 'tool-approve',
        toolName: 'edit_file',
        summary: 'Edited wal.rs',
        status: 'awaiting_approval',
      );
      const runningTool = ToolActivityEntry(
        id: 'tool-run',
        toolName: 'shell',
        summary: 'cargo bench',
        status: 'running',
      );

      await pumpThemed(
        tester,
        Builder(
          builder: (ctx) => buildStreamingPassageCard(
            ctx,
            controller: ctrl,
            assistantName: 'Rust Architect',
            provider: ctrl.activeProvider,
            modelId: kTestChatModel,
            toolActivities: const [approvalTool],
            reduceMotionOverride: true,
            onCopyCode: (_) {},
          ),
        ),
        settle: true,
      );
      expect(find.byType(FolioStreamingCursor), findsNothing);
      expect(find.text('|'), findsNothing);

      ctrl.liveTurn.start('thread-1', 'live-1', runStartedAtMs: 1000);
      ctrl.liveTurn.appendText(
        'thread-1',
        'Streaming benchmark output',
        nodeId: 'live-1',
      );
      await pumpThemed(
        tester,
        Builder(
          builder: (ctx) => buildStreamingPassageCard(
            ctx,
            controller: ctrl,
            assistantName: 'Rust Architect',
            provider: ctrl.activeProvider,
            modelId: kTestChatModel,
            toolActivities: const [runningTool],
            reduceMotionOverride: true,
            onCopyCode: (_) {},
          ),
        ),
        settle: true,
      );
      expect(find.byType(FolioStreamingCursor), findsNothing);
      expect(find.text('|'), findsNothing);
      ctrl.liveTurn.clear();
    },
  );

  testWidgets(
    'Guard 18: settings rail caps at 720 dp with open hairline artifacts',
    (tester) async {
      final harness = await ShellHarness.pump(
        tester,
        gateway: _seedBranchedGateway(),
      );
      addTearDown(harness.dispose);
      configureTestView(tester, _kDesktop1440);
      harness.controller.openSettings(SettingsTab.general);
      await tester.pumpAndSettle();

      expect(find.byType(SettingsWorkspace), findsOneWidget);
      final scrollBody = find.descendant(
        of: find.byType(SettingsWorkspace),
        matching: find.byType(SingleChildScrollView),
      );
      final dividers = find.descendant(
        of: scrollBody,
        matching: find.byType(FolioDivider),
      );
      var checkedRows = 0;
      for (final el in dividers.evaluate()) {
        final box = el.renderObject! as RenderBox;
        if (box.size.width > 320 && box.size.height <= 2.0) {
          expect(box.size.width, lessThanOrEqualTo(720.0 + 1.0));
          checkedRows++;
        }
      }
      expect(checkedRows, greaterThan(0));

      await pumpThemed(
        tester,
        Column(
          children: [
            MarkdownTableCard(
              block: _kSampleTableBlock,
              renderMath: true,
              onCopyCode: (_) {},
              onOpenLink: (_) {},
            ),
            MathFolioView(
              latex: r'T_{\text{frame}} = \frac{a}{b}',
              onCopyLatex: (_) {},
            ),
          ],
        ),
        settle: true,
      );

      final tblBorder =
          (tester
                          .widget<DecoratedBox>(
                            find.byKey(
                              const ValueKey<String>(
                                'markdown_table_hairline_frame',
                              ),
                            ),
                          )
                          .decoration
                      as BoxDecoration)
                  .border!
              as Border;
      expect(tblBorder.top.width, greaterThan(0));
      expect(tblBorder.bottom.width, greaterThan(0));
      expect(tblBorder.left, equals(BorderSide.none));
      expect(tblBorder.right, equals(BorderSide.none));

      final mathBorder =
          (tester
                          .widget<DecoratedBox>(
                            find.byKey(const Key('math_display_plate')),
                          )
                          .decoration
                      as BoxDecoration)
                  .border!
              as Border;
      expect(mathBorder.top.width, greaterThan(0));
      expect(mathBorder.bottom.width, greaterThan(0));
      expect(mathBorder.left, equals(BorderSide.none));
      expect(mathBorder.right, equals(BorderSide.none));
      expect(find.textContaining('\u00B7'), findsNothing);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    },
  );
}
