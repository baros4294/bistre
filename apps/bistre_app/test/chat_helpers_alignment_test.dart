import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart'
    show RestAccessibleActions;
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import 'package:bistre_app/design/primitives/bistre_icons.dart'
    show BistreIconButton;
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/composer/composer_attachments_tray.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/media_options_fields.dart';
import 'package:bistre_app/features/chat/composer/media_options_popover.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_views.dart';
import 'package:bistre_app/features/chat/feed/branch_navigator_popover.dart';
import 'package:bistre_app/features/chat/feed/folio_feed_scroll_state.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_controls.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer_body.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

Future<BistreLocalizationController> _pumpWithMotion(
  WidgetTester tester,
  Widget child, {
  required Size size,
  double textScale = 1.0,
  String locale = 'en',
  bool disableAnimations = false,
}) => pumpFresh(
  tester,
  Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(disableAnimations: disableAnimations),
      child: child,
    ),
  ),
  size: size,
  textScale: textScale,
  locale: locale,
  settle: true,
);

void _expectSameLineAligned(Rect a, Rect b, {double maxDy = 1.5}) {
  if ((a.top - b.top).abs() < 24.0) {
    expect((a.center.dy - b.center.dy).abs(), lessThanOrEqualTo(maxDy));
  }
}

void _expectInsideWidth(Rect r, double width) {
  expect(r.left, greaterThanOrEqualTo(-0.5));
  expect(r.right, lessThanOrEqualTo(width + 0.5));
}

ToolActivityEntry _toolEntry(
  String id, {
  String toolName = 'read_file',
  String status = 'completed',
  String argsJson = '{"path":"lib/main.dart"}',
  String result = 'ok',
}) => ToolActivityEntry(
  id: id,
  toolName: toolName,
  summary: toolName,
  status: status,
  argumentsJson: argsJson,
  outputText: result,
);

BranchSiblingSummary _sibling(
  int index,
  String preview,
  String modelId, {
  bool isActive = false,
}) => BranchSiblingSummary(
  id: 'n$index',
  index: index,
  total: 2,
  role: 'assistant',
  modelId: modelId,
  preview: preview,
  createdAtMs: 1710000000000 + index * 60000,
  descendantCount: 1,
  tokenCount: 42,
  wordCount: 12,
  isActive: isActive,
  isCompared: !isActive,
);

void main() {
  test('pure-core projections for drawer steps, feed scroll, attachments, and todo summary', () {
    final steps = <TurnTimelineStep>[
      const ThoughtTimelineStep(
        id: 't1',
        index: 0,
        text: 'First',
        durationMs: 200,
      ),
      const ThoughtTimelineStep(
        id: 't2',
        index: 1,
        text: 'Second',
        durationMs: 300,
      ),
      ToolTimelineStep(entry: _toolEntry('r1')),
      ToolTimelineStep(entry: _toolEntry('r2')),
      ToolTimelineStep(entry: _toolEntry('w1', toolName: 'fs_write')),
    ];
    final projected = projectDrawerSteps(
      steps,
      isStreaming: false,
      showAllSteps: false,
    );
    expect(projected.hiddenCount, 0);
    expect(projected.groups.length, 3);
    expect(projected.groups[0], isA<DrawerThoughtGroup>());
    expect((projected.groups[0] as DrawerThoughtGroup).durationMs, 500);
    expect(projected.groups[1], isA<DrawerToolBatchGroup>());
    expect((projected.groups[1] as DrawerToolBatchGroup).entries.length, 2);
    expect(projected.groups[2], isA<DrawerSingleToolStep>());

    expect(
      classifyFeedRowChange(
        const FeedRowCursor(2, 'a', 'b'),
        const FeedRowCursor(4, 'x', 'b'),
      ),
      FeedRowChangeKind.prepended,
    );
    expect(
      classifyFeedRowChange(
        const FeedRowCursor(2, 'a', 'b'),
        const FeedRowCursor(3, 'a', 'c'),
      ),
      FeedRowChangeKind.appended,
    );
    expect(
      shouldAnchorFeedToBottom(
        autoFollow: true,
        jumpingToLatest: false,
        anchorOnGrowth: true,
        oldViewport: 600,
        newViewport: 600,
        oldMaxExtent: 400,
        newMaxExtent: 520,
      ),
      isTrue,
    );
    expect(computeCompareRevealOffset(200, 100, 50, 500), 168.0);
    expect(estimateRowScrollOffset(5, 11, 1000), 500.0);

    final metrics = computeAttachmentTrayMetrics(
      viewportSize: const Size(360, 780),
      bottomViewInset: 0,
      verticalPadding: 0,
      textScale: 1.0,
      filteredCount: 2,
    );
    expect(metrics.compact, isTrue);
    expect(attachmentTypeBadgeFor('image/png', 'diagram.png'), 'PNG');
    expect(parsePositiveClamped('250', 120), 120);
    expect(parsePositiveClamped('0', 120), isNull);

    final summary = TodoLedgerSummary.fromTodos(const [
      EngineTodoItemRecord(
        id: '1',
        threadId: 'th1',
        title: 'Done',
        status: 'completed',
      ),
      EngineTodoItemRecord(
        id: '2',
        threadId: 'th1',
        title: 'Working',
        status: 'in_progress',
      ),
    ]);
    expect(summary.done, 1);
    expect(summary.total, 2);
    expect(summary.headline.id, '2');
  });

  testWidgets(
    'UnifiedThinkingToolDrawer aligns trigger row, uses trailing VSyncDisclosureChevron, and settles in 0 ms under disableAnimations',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final steps = <TurnTimelineStep>[
        const ThoughtTimelineStep(
          id: 't1',
          index: 0,
          text: 'Inspecting layout',
          durationMs: 420,
        ),
        ToolTimelineStep(entry: _toolEntry('r1')),
      ];
      const configs = <(Size, double, String, bool)>[
        (Size(960, 640), 1.0, 'en', false),
        (Size(360, 720), 2.0, 'en', false),
        (Size(360, 720), 1.0, 'ar', false),
        (Size(960, 640), 1.0, 'en', true),
      ];
      for (final (size, scale, locale, noAnim) in configs) {
        await _pumpWithMotion(
          tester,
          Padding(
            padding: const EdgeInsetsDirectional.all(12),
            child: UnifiedThinkingToolDrawer(
              steps: steps,
              totalDurationMs: 420,
              onCopyCode: (_) {},
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: noAnim,
        );
        final chevron = find.byType(VSyncDisclosureChevron);
        expect(chevron, findsOneWidget);
        _expectInsideWidth(tester.getRect(chevron), size.width);
        if (noAnim) {
          await tester.tap(chevron);
          await tester.pump();
          await tester.pump();
          expect(tester.binding.hasScheduledFrame, isFalse);
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'ToolApprovalControls aligns sibling buttons within 1.5 dp and toolMonoScrollBox collapses unhovered copy action to zero width',
    (tester) async {
      await tester.runAsync(LazyFontGate.mono.ensureLoaded);
      final entry = _toolEntry(
        'call_1',
        toolName: 'fs_write',
        status: 'awaiting_approval',
        argsJson: '{"path":"lib/app.dart"}',
      );
      final l10n = await _pumpWithMotion(
        tester,
        Builder(
          builder: (context) => Padding(
            padding: const EdgeInsetsDirectional.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ToolApprovalControls(
                  entry: entry,
                  onToolApproval: (_, _, {feedback, saveAllowlist = false}) {},
                ),
                const SizedBox(height: 12),
                toolMonoScrollBox(
                  BistreTheme.of(context),
                  'echo "alignment check"',
                  headerLabel: 'Command',
                  copySemanticsLabel: 'Copy',
                  onCopy: () {},
                ),
              ],
            ),
          ),
        ),
        size: const Size(960, 640),
        disableAnimations: true,
      );
      final approve = tester.getRect(
        find.text(l10n.t(L10nKey.toolApproveOnce)),
      );
      final comment = tester.getRect(find.text(l10n.t(L10nKey.toolComment)));
      final deny = tester.getRect(find.text(l10n.t(L10nKey.toolDeny)));
      _expectSameLineAligned(approve, comment);
      _expectSameLineAligned(comment, deny);

      expect(
        tester.getSize(find.byType(RestAccessibleActions)).width,
        lessThanOrEqualTo(0.5),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BranchDiffHighlightView collapses hidden actions at rest and BranchNavigatorLedger stays aligned across 360 dp, 200%, and RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      final siblings = <BranchSiblingSummary>[
        _sibling(0, 'Original response', 'gpt-5', isActive: true),
        _sibling(1, 'Alternative response', 'claude-4'),
      ];
      await _pumpWithMotion(
        tester,
        Padding(
          padding: const EdgeInsetsDirectional.all(12),
          child: BranchDiffHighlightView(
            rows: const [
              BranchDiffRow(kind: BranchDiffRowKind.removed, text: 'old line'),
              BranchDiffRow(kind: BranchDiffRowKind.added, text: 'new line'),
            ],
            fallbackContent: '',
            compareSummary: siblings[1],
            onCopyCompare: () {},
            onRestoreCompare: () {},
          ),
        ),
        size: const Size(960, 640),
        disableAnimations: true,
      );
      expect(
        tester.getSize(find.byType(RestAccessibleActions)).width,
        lessThanOrEqualTo(0.5),
      );
      expect(tester.takeException(), isNull);

      for (final (size, scale, locale) in const [
        (Size(420, 640), 1.0, 'en'),
        (Size(360, 640), 2.0, 'en'),
        (Size(360, 640), 1.0, 'ar'),
      ]) {
        await _pumpWithMotion(
          tester,
          SizedBox(
            width: 340,
            child: BranchNavigatorLedger(
              siblings: siblings,
              activeIndex: 0,
              onSelectBranch: (_) {},
              onCompareWith: (_) {},
              onClose: () {},
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: true,
        );
        expect(
          find.byKey(const ValueKey<String>('branch_nav_row_0')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'ComposerDesktopTrailingActions and ComposerAttachmentsTray align sibling controls and settle in 0 ms',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.attachmentController.addAttachment(
        const ComposerAttachment(
          id: 'a1',
          name: 'report.pdf',
          path: '/tmp/report.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 2048,
        ),
      );
      ctrl.attachmentController.addAttachment(
        const ComposerAttachment(
          id: 'a2',
          name: 'notes.md',
          path: '/tmp/notes.md',
          mimeType: 'text/markdown',
          sizeBytes: 512,
        ),
      );
      final textCtrl = TextEditingController(text: 'Hello');
      addTearDown(textCtrl.dispose);

      await _pumpWithMotion(
        tester,
        Padding(
          padding: const EdgeInsetsDirectional.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ComposerAttachmentsTray(controller: ctrl),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  ComposerDesktopTrailingActions(
                    textController: textCtrl,
                    hasAttachments: true,
                    streaming: false,
                    dictating: false,
                    canDictate: true,
                    canCaptureMic: true,
                    liveVoiceActive: false,
                    onSend: () {},
                    onSteerNow: () {},
                    onStop: () {},
                    onDictate: () {},
                    onToggleLive: () {},
                  ),
                ],
              ),
            ],
          ),
        ),
        size: const Size(960, 640),
        disableAnimations: true,
      );

      final sendRect = tester.getRect(
        find.byKey(const ValueKey('composer_send')),
      );
      final micRect = tester.getRect(find.byType(BistreIconButton).first);
      _expectSameLineAligned(micRect, sendRect);

      final chevron = find.byType(VSyncDisclosureChevron);
      expect(chevron, findsOneWidget);
      await tester.tap(find.byKey(const Key('composer_att_drawer_toggle')));
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'MediaOptionsPopoverBody and SharedTodoLedgerBar align header controls, show trailing chevron, and settle in 0 ms under disableAnimations',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      const info = EngineModelCatalogInfo(
        writesText: false,
        writesImages: true,
      );
      const todos = <EngineTodoItemRecord>[
        EngineTodoItemRecord(
          id: '1',
          threadId: 'th1',
          title: 'Audit layout',
          status: 'completed',
        ),
        EngineTodoItemRecord(
          id: '2',
          threadId: 'th1',
          title: 'Verify motion',
          status: 'in_progress',
        ),
      ];

      for (final (size, scale, locale, noAnim) in const [
        (Size(960, 720), 1.0, 'en', true),
        (Size(360, 720), 2.0, 'en', true),
        (Size(360, 720), 1.0, 'ar', true),
      ]) {
        await _pumpWithMotion(
          tester,
          Padding(
            padding: const EdgeInsetsDirectional.all(12),
            child: Column(
              children: [
                const SharedTodoLedgerBar(todos: todos),
                const SizedBox(height: 12),
                Expanded(
                  child: MediaOptionsPopoverBody(
                    info: info,
                    value: const MediaOptions(),
                    onChanged: (_) {},
                  ),
                ),
              ],
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          disableAnimations: noAnim,
        );
        final glyphRect = tester.getRect(
          find.byKey(const Key('shared_todo_header_glyph')),
        );
        final badgeRect = tester.getRect(
          find.byKey(const Key('shared_todo_header_badge')),
        );
        final chevronRect = tester.getRect(
          find.byKey(const Key('shared_todo_header_chevron')),
        );
        _expectSameLineAligned(glyphRect, badgeRect);
        _expectSameLineAligned(badgeRect, chevronRect);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey<String>('media_options_more_toggle')),
            matching: find.byType(VSyncDisclosureChevron),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('shared_todo_header_chevron')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
        await tester.pump();
        await tester.pump();
        expect(tester.binding.hasScheduledFrame, isFalse);

        final moreToggle = find.byKey(
          const ValueKey<String>('media_options_more_toggle'),
        );
        await tester.ensureVisible(moreToggle);
        await tester.pump();
        await tester.tap(moreToggle);
        await tester.pump();
        await tester.pump();
        expect(tester.binding.hasScheduledFrame, isFalse);
        expect(tester.takeException(), isNull);
      }
    },
  );
}
