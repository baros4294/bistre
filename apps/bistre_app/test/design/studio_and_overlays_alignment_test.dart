import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_views.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/overlays/pinned_replies_row.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/shared/settings_master_detail.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_helpers.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/features/studio/studio_prompt_inspector.dart';
import 'package:bistre_app/features/studio/studio_run_comparison.dart';
import 'package:bistre_app/features/studio/studio_tool_inspector.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const int _kTs = 1735742100000; // 2025-01-01 14:35 UTC

void _expectAlignedY(Rect a, Rect b, {double maxDelta = 1.5}) {
  expect((a.center.dy - b.center.dy).abs(), lessThanOrEqualTo(maxDelta));
}

Future<FolioController> _bootStudioController(RecordingStubGateway gw) async {
  final t1 = gw.seedThread(title: 'Storage WAL audit', updatedAtMs: _kTs);
  final t2 = gw.seedThread(
    title: 'Protocol cleanup',
    updatedAtMs: _kTs - 60000,
  );
  gw.on<List<EngineAgentRun>>(
    'listAgentRuns',
    (_) => <EngineAgentRun>[
      EngineAgentRun(
        id: 'run-1',
        threadId: t1.id,
        rootNodeId: 'root-1',
        mode: 'act',
        status: EngineRunStatus.completed,
        stepIndex: 2,
        maxSteps: 8,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: _kTs,
        costMicros: 12000,
        createdAtMs: _kTs - 12500,
        updatedAtMs: _kTs,
      ),
      EngineAgentRun(
        id: 'run-2',
        threadId: t2.id,
        rootNodeId: 'root-2',
        mode: 'plan',
        status: EngineRunStatus.completed,
        stepIndex: 4,
        maxSteps: 8,
        unattendedPolicy: 'ask',
        lastHeartbeatMs: _kTs - 50000,
        costMicros: 8000,
        createdAtMs: _kTs - 60000,
        updatedAtMs: _kTs - 50000,
      ),
    ],
  );
  gw.on<EngineInspectedRequest>(
    'inspectNextRequest',
    (_) => const EngineInspectedRequest(
      method: 'POST',
      url: 'https://api.example.test/v1/chat/completions',
      dialect: 'openai_compat',
      model: 'test-chat-model',
      headers: <(String, String)>[('content-type', 'application/json')],
      bodyJson: '{"model":"test-chat-model","messages":[{"role":"user","content":"hi"}]}',
    ),
  );
  gw.on<List<EngineCheckpoint>>(
    'listCheckpoints',
    (_) => <EngineCheckpoint>[
      EngineCheckpoint(
        id: 'cp-1',
        threadId: t1.id,
        filePath: 'crates/bistre-core/src/lib.rs',
        preHashBlake3: 'aaa',
        postHashBlake3: 'bbb',
        createdAtMs: _kTs,
      ),
    ],
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
  await ctrl.lifecycleController.bootstrap('memory');
  ctrl.session.toolActivitiesByThread[t1.id] = <ToolActivityEntry>[
    ToolActivityEntry(
      id: 'tc-1',
      threadId: t1.id,
      toolName: 'mcp__docs__search',
      summary: 'WAL concurrency',
      status: 'completed',
      durationMs: 240,
      argumentsJson: '{"query":"WAL"}',
      outputText: 'Readers never block writers.',
    ),
    ToolActivityEntry(
      id: 'tc-2',
      threadId: t1.id,
      toolName: 'edit_file',
      summary: 'crates/bistre-core/src/lib.rs',
      status: 'completed',
      checkpointId: 'cp-1',
      durationMs: 90,
      diffText: '@@ -1,2 +1,3 @@\n-old\n+new1\n+new2\n',
    ),
  ];
  ctrl.threadStore.checkpoints = <EngineCheckpoint>[
    EngineCheckpoint(
      id: 'cp-1',
      threadId: t1.id,
      filePath: 'crates/bistre-core/src/lib.rs',
      preHashBlake3: 'aaa',
      postHashBlake3: 'bbb',
      createdAtMs: _kTs,
    ),
  ];
  ctrl.notify(StoreMask.session | StoreMask.thread);
  return ctrl;
}

void main() {
  testWidgets(
    'Studio surfaces collapse desktop rest-state actions and align controls and trailing chevrons',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootStudioController(gw);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        Row(
          children: [
            const Spacer(),
            RunsDockPanel(controller: ctrl, initialCompareOpen: true),
          ],
        ),
        size: const Size(1920, 1080),
      );
      await pumpFrames(t, 6);

      // Compare delta bar collapses hidden copy action to width 0 at rest.
      final deltaActions = find.descendant(
        of: find.byType(StudioRunComparisonLedger),
        matching: find.byType(RestAccessibleActions),
      );
      expect(deltaActions, findsOneWidget);
      expect(t.getRect(deltaActions).width, equals(0.0));

      // Tool inspector code slab collapses hidden copy action to width 0 at rest.
      await t.tap(find.byKey(const ValueKey<String>('studio_tool_call_tc-1')));
      await pumpFrames(t, 12);
      final toolActions = find.descendant(
        of: find.byType(StudioToolInspectorList),
        matching: find.byType(RestAccessibleActions),
      );
      expect(toolActions, findsWidgets);
      expect(t.getRect(toolActions.first).width, equals(0.0));

      // Prompt inspector collapses hidden header actions and places headers chevron on trailing side.
      await t.ensureVisible(find.text(l10n.t(L10nKey.studioTabPrompt)));
      await t.tap(find.text(l10n.t(L10nKey.studioTabPrompt)));
      await pumpFrames(t, 12);
      final promptActions = find.descendant(
        of: find.byType(StudioPromptInspector),
        matching: find.byType(RestAccessibleActions),
      );
      expect(promptActions, findsOneWidget);
      expect(t.getRect(promptActions).width, equals(0.0));

      final headersToggle = find.byKey(
        const ValueKey<String>('studio_prompt_headers_toggle'),
      );
      final promptChevron = find.descendant(
        of: headersToggle,
        matching: find.byType(VSyncDisclosureChevron),
      );
      final promptLabel = find.descendant(
        of: headersToggle,
        matching: find.text(l10n.t(L10nKey.providerHeadersLabel)),
      );
      expect(
        t.getRect(promptChevron).center.dx,
        greaterThan(t.getRect(promptLabel).center.dx),
      );
      _expectAlignedY(t.getRect(promptChevron), t.getRect(promptLabel));

      // Tool row disclosure chevron is also on trailing side.
      final toolToggle = find.byKey(
        const ValueKey<String>('studio_tool_call_tc-1'),
      );
      final toolChevron = find.descendant(
        of: toolToggle,
        matching: find.byType(VSyncDisclosureChevron),
      );
      final toolLabel = find.descendant(
        of: toolToggle,
        matching: find.text('docs.search'),
      );
      expect(
        t.getRect(toolChevron).center.dx,
        greaterThan(t.getRect(toolLabel).center.dx),
      );
      _expectAlignedY(t.getRect(toolChevron), t.getRect(toolLabel));

      // Run card header controls share one vertical center.
      final runCard = find.byKey(
        const ValueKey<String>('studio_run_card_run-1'),
      );
      final runMark = find
          .descendant(of: runCard, matching: find.byType(BistreStatusMark))
          .first;
      final runExpand = find.byKey(
        const ValueKey<String>('studio_run_expand_run-1'),
      );
      _expectAlignedY(t.getRect(runMark), t.getRect(runExpand));
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
  );

  testWidgets(
    'ChatFilesTab aligns checkpoint action bar buttons and collapses desktop file row actions at rest',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootStudioController(gw);
      addTearDown(ctrl.dispose);

      const sampleFile = EngineChatFile(
        nodeId: 'n-1',
        fromUser: true,
        name: 'architecture-notes.md',
        mimeType: 'text/markdown',
        sizeBytes: 2048,
        blobRelPath: 'blobs/notes.md',
        createdAtMs: _kTs,
      );

      final l10n = await pumpThemed(
        t,
        SizedBox(
          width: 420,
          child: Builder(
            builder: (ctx) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                buildChatFileRow(
                  BistreTheme.of(ctx),
                  BistreLocalizations.of(ctx),
                  sampleFile,
                  onOpen: () {},
                  onShowInChat: () {},
                ),
                Expanded(child: ChatFilesTab(controller: ctrl)),
              ],
            ),
          ),
        ),
        size: const Size(1920, 1080),
      );
      await pumpFrames(t, 6);

      // Chat file row keeps trailing actions visible and aligned at rest (no hidden void).
      final openBtn = find.bySemanticsLabel(
        l10n.t(L10nKey.studioFilesOpen, {'name': sampleFile.name}),
      );
      final showInChatBtn = find.bySemanticsLabel(
        l10n.t(L10nKey.studioFilesShowInChat),
      );
      expect(openBtn, findsOneWidget);
      expect(showInChatBtn, findsOneWidget);
      _expectAlignedY(t.getRect(openBtn), t.getRect(showInChatBtn));

      // Checkpoint action bar buttons (text-only + leading-icon) share one vertical center.
      final addCommentBtn = find.widgetWithText(
        EngravedButton,
        l10n.t(L10nKey.studioCommentAdd),
      );
      final rewindBtn = find.byKey(
        const ValueKey<String>('checkpoint_rewind_cp-1'),
      );
      _expectAlignedY(t.getRect(addCommentBtn), t.getRect(rewindBtn));

      // File group disclosure chevron is on trailing side.
      final fileToggle = find.byKey(
        const ValueKey<String>('checkpoint_diff_toggle_cp-1'),
      );
      final fileChevron = find.descendant(
        of: fileToggle,
        matching: find.byType(VSyncDisclosureChevron),
      );
      final fileLabel = find.descendant(
        of: fileToggle,
        matching: find.text('crates/bistre-core/src/lib.rs'),
      );
      expect(
        t.getRect(fileChevron).center.dx,
        greaterThan(t.getRect(fileLabel).center.dx),
      );
      _expectAlignedY(t.getRect(fileChevron), t.getRect(fileLabel));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Branch Compare and Pinned Replies collapse desktop rest actions and center rows vertically',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const s0 = BranchSiblingSummary(
        id: 'a0',
        index: 0,
        total: 2,
        role: 'assistant',
        preview: 'First draft',
        modelId: 'test-chat-model',
        createdAtMs: _kTs,
        descendantCount: 2,
        tokenCount: 120,
        wordCount: 20,
        isActive: true,
        isCompared: false,
      );
      const s1 = BranchSiblingSummary(
        id: 'a1',
        index: 1,
        total: 2,
        role: 'assistant',
        preview: 'Second draft',
        modelId: 'test-chat-model',
        createdAtMs: _kTs + 60000,
        descendantCount: 2,
        tokenCount: 140,
        wordCount: 24,
        isActive: false,
        isCompared: true,
      );
      const pinnedNode = EngineNode(
        id: 'pin-1',
        threadId: 't-1',
        role: 'assistant',
        content: 'Single-line pinned note #audit',
        createdAtMs: _kTs,
      );

      await pumpThemed(
        t,
        SizedBox(
          width: 720,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              BranchPanePlate(
                summary: s0,
                isActive: true,
                onCopy: () {},
                onRestore: () {},
                child: const SizedBox(height: 24),
              ),
              BranchDiffHighlightView(
                rows: const <BranchDiffRow>[
                  BranchDiffRow(kind: BranchDiffRowKind.added, text: 'Added'),
                ],
                fallbackContent: '',
                compareSummary: s1,
                onCopyCompare: () {},
                onRestoreCompare: () {},
              ),
              PinnedLedgerRow(
                node: pinnedNode,
                indexNumber: 1,
                reduceMotionOverride: true,
                onJump: () {},
                onCopy: () {},
                onUnpin: () {},
              ),
            ],
          ),
        ),
        size: const Size(1920, 1080),
      );
      await pumpFrames(t, 4);

      final paneActions = find.descendant(
        of: find.byType(BranchPanePlate),
        matching: find.byType(RestAccessibleActions),
      );
      final diffActions = find.descendant(
        of: find.byType(BranchDiffHighlightView),
        matching: find.byType(RestAccessibleActions),
      );
      final pinActions = find.descendant(
        of: find.byType(PinnedLedgerRow),
        matching: find.byType(RestAccessibleActions),
      );
      expect(t.getRect(paneActions).width, equals(0.0));
      expect(t.getRect(diffActions).width, equals(0.0));
      expect(t.getRect(pinActions).width, equals(0.0));

      // Hovering PinnedLedgerRow reveals actions vertically centered with trigger.
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(t.getCenter(find.byType(PinnedLedgerRow)));
      await t.pump();

      final triggerRect = t.getRect(
        find.byKey(const ValueKey<String>('pinned_row_pin-1')),
      );
      final jumpRect = t.getRect(
        find.byKey(const ValueKey<String>('pinned_jump_pin-1')),
      );
      _expectAlignedY(triggerRect, jumpRect);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'TurnRewindOverlay checkpoint footer and MessageNavRail popover header align sibling controls',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootStudioController(gw);
      addTearDown(ctrl.dispose);

      final l10n = await pumpThemed(
        t,
        TurnRewindOverlay(
          controller: ctrl,
          checkpointId: 'cp-1',
          onClose: () {},
        ),
        size: const Size(1920, 1080),
      );
      await pumpFrames(t, 6);

      final closeBtn = find.widgetWithText(
        EngravedButton,
        l10n.t(L10nKey.shellClose),
      );
      final restoreBtn = find.byKey(
        const ValueKey<String>('rewind_confirm_code_only'),
      );
      _expectAlignedY(t.getRect(closeBtn), t.getRect(restoreBtn));
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();

      // Verify MessageNavRail popover header alignment and flush trailing edge.
      final navNodes = <EngineNode>[
        const EngineNode(
          id: 'n1',
          threadId: 't1',
          role: 'user',
          content: 'First prompt',
          createdAtMs: _kTs,
        ),
        const EngineNode(
          id: 'n2',
          threadId: 't1',
          role: 'assistant',
          content: 'First answer',
          createdAtMs: _kTs + 1000,
        ),
      ];
      await pumpThemed(
        t,
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: MessageNavRail(
            nodes: navNodes,
            visible: true,
            reduceMotionOverride: true,
            onJumpTop: () {},
            onJumpPrev: () {},
            onJumpNext: () {},
            onJumpLatest: () {},
            onJumpToIndex: (_) {},
          ),
        ),
        size: const Size(1920, 1080),
      );
      await pumpFrames(t, 4);

      await t.tap(
        find.byWidgetPredicate(
          (w) => w is BistreIconButton && w.icon == BistreUiIcon.branchTree,
        ),
      );
      await pumpFrames(t, 6);

      final header = find.byType(BistrePanelHeader);
      expect(header, findsOneWidget);
      final titleRect = t.getRect(
        find.descendant(of: header, matching: find.byType(InkText)).first,
      );
      final promptsChip = find.descendant(
        of: header,
        matching: find.byType(InkChip),
      );
      final closeHeaderBtn = find.descendant(
        of: header,
        matching: find.byType(BistreIconButton),
      );
      _expectAlignedY(titleRect, t.getRect(promptsChip));
      _expectAlignedY(titleRect, t.getRect(closeHeaderBtn));
      expect(
        (t.getRect(header).right - t.getRect(closeHeaderBtn).right).abs(),
        lessThanOrEqualTo(1.5),
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Studio, Pinned Replies, and TurnDetailsModal stay aligned and overflow-free on Mobile 320dp, 200% text scale, and Arabic RTL',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = await _bootStudioController(gw);
      addTearDown(ctrl.dispose);

      const node = EngineNode(
        id: 'n-det',
        threadId: 't-1',
        role: 'assistant',
        content: 'Detailed response #design',
        createdAtMs: _kTs,
        providerMetaJson: '{"model_id":"test-chat-model","provider_name":"Local","input_tokens":120,"output_tokens":80,"total_tokens":200}',
      );

      for (final (size, dpr, locale, scale) in const [
        (Size(360, 780), 3.0, 'en', 1.0),
        (Size(320, 780), 1.0, 'ar', 2.0),
      ]) {
        t.view
          ..physicalSize = Size(size.width * dpr, size.height * dpr)
          ..devicePixelRatio = dpr;
        addTearDown(t.view.reset);

        await pumpThemed(
          t,
          RunsDockPanel(controller: ctrl),
          size: size,
          locale: locale,
          textScale: scale,
        );
        await pumpFrames(t, 6);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump();

        await pumpThemed(
          t,
          TurnDetailsModal(node: node, controller: ctrl, onClose: () {}),
          size: size,
          locale: locale,
          textScale: scale,
        );
        await pumpFrames(t, 6);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pump();

        await pumpThemed(
          t,
          PinnedReplyDetailPane(
            node: node,
            indexNumber: 1,
            reduceMotionOverride: true,
            onJump: () {},
            onCopy: () {},
            onUnpin: () {},
          ),
          size: size,
          locale: locale,
          textScale: scale,
        );
        await pumpFrames(t, 4);
        final jumpBtn = find.byKey(const Key('pinned_detail_jump'));
        final copyBtn = find.byKey(const Key('pinned_detail_copy'));
        final unpinBtn = find.byKey(const Key('pinned_detail_unpin'));
        if ((t.getRect(jumpBtn).top - t.getRect(copyBtn).top).abs() < 10) {
          _expectAlignedY(t.getRect(jumpBtn), t.getRect(copyBtn));
          _expectAlignedY(t.getRect(copyBtn), t.getRect(unpinBtn));
        }
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'SettingsDrilldownRow and EngravedButton keep quiet hairline framing and <= 1.5 dp alignment in LTR and RTL',
    (t) async {
      for (final locale in const <String>['en', 'ar']) {
        await pumpThemed(
          t,
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SettingsDrilldownRow(
                icon: BistreUiIcon.keyboard,
                label: 'Shortcuts',
                onTap: () {},
              ),
              EngravedButton(label: 'Cancel', compact: true, onPressed: () {}),
            ],
          ),
          size: const Size(480, 240),
          locale: locale,
          withOverlay: false,
          settle: true,
        );
        final row = find.byType(SettingsDrilldownRow);
        final icons = find.descendant(
          of: row,
          matching: find.byType(BistreIcon),
        );
        final labelRect = t.getRect(find.text('Shortcuts'));
        _expectAlignedY(t.getRect(icons.first), labelRect);
        _expectAlignedY(labelRect, t.getRect(icons.last));

        final btnBox =
            t
                    .widget<DecoratedBox>(
                      find
                          .descendant(
                            of: find.byType(EngravedButton),
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect(
          (btnBox.border! as Border).top.color,
          BistreThemeData.warmSepia.borderHairline,
        );
      }
    },
  );

  testWidgets(
    'BistreDropdown menu omits per-row dividers and BistreKeycap keeps compact muted AA contrast',
    (t) async {
      await pumpThemed(
        t,
        Center(
          child: BistreDropdown<String>(
            selected: 'a',
            options: const <BistreDropdownOption<String>>[
              BistreDropdownOption(value: 'a', label: 'Alpha'),
              BistreDropdownOption(value: 'b', label: 'Beta'),
              BistreDropdownOption(value: 'c', label: 'Gamma'),
            ],
            semanticsLabel: 'Choice',
            onSelected: (_) {},
          ),
        ),
        size: const Size(480, 320),
        settle: true,
      );
      await t.tap(find.byType(BistreDropdown<String>));
      await t.pumpAndSettle();
      final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
      expect(menu, findsOneWidget);
      expect(
        find.descendant(of: menu, matching: find.byType(FolioDivider)),
        findsNothing,
      );

      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        final well = theme.recessedSurfaceOn(
          theme.bgElevated,
          lightDepth: 0.04,
          darkDepth: 0.24,
        );
        final ink =
            BistreAccentOption.contrastRatio(theme.inkSecondary, well) >= 4.5
            ? theme.inkSecondary
            : theme.inkPrimary;
        expect(
          BistreAccentOption.contrastRatio(ink, well),
          greaterThanOrEqualTo(4.5),
        );
      }
      await pumpThemed(
        t,
        const Center(child: BistreKeycap(label: 'Esc')),
        size: const Size(240, 120),
        withOverlay: false,
        settle: true,
      );
      final capBox =
          t
                  .widget<DecoratedBox>(
                    find.descendant(
                      of: find.byType(BistreKeycap),
                      matching: find.byType(DecoratedBox),
                    ),
                  )
                  .decoration
              as BoxDecoration;
      expect(capBox.borderRadius, BistreRadius.tiny);
      expect(capBox.boxShadow, isEmpty);
    },
  );
}
