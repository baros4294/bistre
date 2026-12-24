import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

void registerWorkbenchSplitDiffTests() {
  testWidgets(
    'Unified Workbench mounts single right SidebarDock on desktop, single backdrop on narrow, and switches Work | Files | Chat',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        expect(
          find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.bySemanticsLabel(s.t(L10nKey.chatInspectorTitle)),
          ),
          findsNothing,
        );
        expect(find.byType(SidebarDock), findsNWidgets(2));

        c.toggleWorkbench();
        await pumpFrames(t, 8);
        expect(c.workbenchOpen, isTrue);
        expect(c.workbenchTab, WorkbenchTab.work);
        expect(find.byType(RunsDockPanel), findsOneWidget);
        expect(find.byType(ChatInspectorDrawer), findsNothing);

        await tapVisible(t, find.text(s.t(L10nKey.studioTabFiles)));
        await pumpFrames(t, 4);
        expect(c.workbenchTab, WorkbenchTab.files);
        expect(find.byType(ChatFilesTab), findsOneWidget);

        await tapVisible(
          t,
          find.descendant(
            of: find.byType(RunsDockPanel),
            matching: find.text(s.t(L10nKey.sidebarTabChat)),
          ),
        );
        await pumpFrames(t, 4);
        expect(c.workbenchTab, WorkbenchTab.chat);
        expect(c.inspectorOpen, isTrue);
        expect(find.byType(ChatInspectorDrawer), findsOneWidget);
        expect(find.byType(SidebarDock), findsNWidgets(2));
      });

      await withShell(t, layout: ShellLayout.phone, (s) async {
        s.controller.openWorkbenchTab(WorkbenchTab.chat);
        await pumpFrames(t, 8);
        expect(find.byType(RunsDockPanel), findsOneWidget);
        expect(find.byType(ChatInspectorDrawer), findsOneWidget);
        expect(find.byType(FolioModalBackdrop), findsOneWidget);
      });
    },
  );

  testWidgets(
    'Studio run cards switch to run thread on tap and Enter while preserving indeterminate_halt actions',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'Current chat', updatedAtMs: 3000);
      final t2 = gw.seedThread(title: 'Background chat', updatedAtMs: 2000);
      final t3 = gw.seedThread(title: 'Halted chat', updatedAtMs: 1000);
      final runs = <EngineAgentRun>[
        EngineAgentRun(
          id: 'run-bg',
          threadId: t2.id,
          rootNodeId: 'root-2',
          mode: 'chat',
          status: 'running',
          stepIndex: 0,
          maxSteps: 10,
          unattendedPolicy: 'ask',
          lastHeartbeatMs: 2000,
          costMicros: 0,
          createdAtMs: 2000,
          updatedAtMs: 2000,
        ),
        EngineAgentRun(
          id: 'run-halt',
          threadId: t3.id,
          rootNodeId: 'root-3',
          mode: 'chat',
          status: 'indeterminate_halt',
          stepIndex: 0,
          maxSteps: 10,
          unattendedPolicy: 'ask',
          lastHeartbeatMs: 1000,
          costMicros: 0,
          createdAtMs: 1000,
          updatedAtMs: 1000,
        ),
      ];
      gw.on<List<EngineAgentRun>>('listAgentRuns', (_) => runs);

      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        expect(c.activeThread?.id, t1.id);
        c.openWorkbenchTab(WorkbenchTab.work);
        await pumpFrames(t, 8);

        final bgCard = find.byKey(
          const ValueKey<String>('studio_run_card_run-bg'),
        );
        expect(bgCard, findsOneWidget);
        await tapVisible(t, bgCard);
        await pumpFrames(t, 8);
        expect(c.activeThread?.id, t2.id);

        final haltCard = find.byKey(
          const ValueKey<String>('studio_run_card_run-halt'),
        );
        expect(haltCard, findsOneWidget);
        await tapVisible(t, find.text(s.t(L10nKey.studioConfirmCompleted)));
        await pumpFrames(t, 6);
        expect(gw.callsTo('resolveIndeterminateRun').length, 1);

        final surface = find.descendant(
          of: haltCard,
          matching: find.byType(FolioSurface),
        );
        Focus.of(t.element(surface)).requestFocus();
        await pumpFrames(t, 4);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpFrames(t, 8);
        expect(c.activeThread?.id, t3.id);
      });
    },
  );

  testWidgets(
    'ChatFilesTab groups checkpoints by filePath with aggregate stats and opens full-height diff in SplitSecondaryPane',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Refactor', updatedAtMs: 2000);
      gw
        ..on<List<EngineCheckpoint>>(
          'listCheckpoints',
          (_) => <EngineCheckpoint>[
            EngineCheckpoint(
              id: 'cp-2',
              threadId: th.id,
              filePath: 'lib/core/auth.dart',
              preHashBlake3: 'h1',
              postHashBlake3: 'h2',
              createdAtMs: 2000,
              preImageBytes: 20,
            ),
            EngineCheckpoint(
              id: 'cp-1',
              threadId: th.id,
              filePath: 'lib/core/auth.dart',
              preHashBlake3: 'h0',
              postHashBlake3: 'h1',
              createdAtMs: 1000,
              preImageBytes: 10,
            ),
          ],
        )
        ..on<String?>(
          'getCheckpointDiff',
          (c) => switch (c.named['checkpointId']) {
            'cp-1' => '--- a/lib/core/auth.dart\n+++ b/lib/core/auth.dart\n@@ -1,1 +1,2 @@\n-old1\n+new1\n+new2\n',
            'cp-2' => '--- a/lib/core/auth.dart\n+++ b/lib/core/auth.dart\n@@ -5,1 +5,1 @@\n-old2\n+new3\n',
            _ => null,
          },
        );

      await withShell(t, gw: gw, (s) async {
        t.view.physicalSize = const Size(1900, 900);
        await pumpFrames(t, 2);
        final c = s.controller;
        c.threadStore.workspaceRootPath = '/tmp/ws';
        c.openWorkbenchTab(WorkbenchTab.files);
        await pumpFrames(t, 10);

        expect(find.text('lib/core/auth.dart'), findsOneWidget);
        expect(
          find.text(s.t(L10nKey.toolDiffAdded, {'count': 3})),
          findsOneWidget,
        );
        expect(
          find.text(s.t(L10nKey.toolDiffRemoved, {'count': 2})),
          findsOneWidget,
        );

        await tapVisible(
          t,
          find.byKey(const ValueKey<String>('checkpoint_diff_toggle_cp-2')),
        );
        await pumpFrames(t, 8);

        expect(c.splitViewOpen, isTrue);
        expect(c.splitDiffTarget?.filePath, 'lib/core/auth.dart');
        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(find.byType(ToolDiffViewer), findsOneWidget);
        expect(find.text(s.t(L10nKey.toolDiffOriginal)), findsOneWidget);
        expect(find.text(s.t(L10nKey.toolDiffModified)), findsOneWidget);

        await tapVisible(t, find.text(s.t(L10nKey.toolDiffUnified)));
        await pumpFrames(t, 4);
        expect(find.text(s.t(L10nKey.toolDiffOriginal)), findsNothing);
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane groups tool-only turns and renders compaction_summary without wrong Assistant label',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 3000);
      final ref = gw.seedThread(title: 'History', updatedAtMs: 2000);
      final n1 = gw.seedNode(
        threadId: ref.id,
        role: 'compaction_summary',
        content: 'Earlier context compacted cleanly.',
      );
      final n2 = gw.seedNode(
        threadId: ref.id,
        parentId: n1.id,
        role: 'user',
        content: 'Run tests',
      );
      final n3 = gw.seedNode(
        threadId: ref.id,
        parentId: n2.id,
        role: 'assistant',
        content: '',
        meta: const <String, Object?>{
          'tool_calls': <Object?>[
            <String, Object?>{
              'id': 'c1',
              'name': 'read_file',
              'arguments': '{"path":"lib/main.dart"}',
            },
          ],
        },
      );
      gw.seedNode(
        threadId: ref.id,
        parentId: n3.id,
        role: 'tool',
        content: 'file contents ok',
        meta: const <String, Object?>{
          'tool_call_id': 'c1',
          'name': 'read_file',
        },
      );

      await withShell(t, gw: gw, (s) async {
        s.controller.setSplitSecondaryThread(ref.id);
        await pumpFrames(t, 8);

        final pane = find.byType(SplitSecondaryPane);
        expect(
          find.descendant(
            of: pane,
            matching: find.text(s.t(L10nKey.chatCompactedTitle)),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: pane,
            matching: find.textContaining('Earlier context compacted cleanly.'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: pane,
            matching: find.byType(UnifiedThinkingToolDrawer),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: pane,
            matching: find.text(s.t(L10nKey.shellRoleAssistant)),
          ),
          findsOneWidget,
        );
      });
    },
  );
}
