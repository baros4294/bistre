/// Interactive UI surface gallery scenes covering Document mode, subagent drawers
/// and conflict sheets, rewind/session-tree/search/tab-switcher overlays, composer
/// prompts and trigger menus, QuickAskScreen, toast banners, and split view.
library;

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_prompts_control.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_gateway.dart';
import 'support/gallery_scenes.dart';

/// Captures full-app scenes for all 13 non-Settings interactive UI surfaces.
Future<void> shootSurfaceGalleryScenes(GalleryShooter g) async {
  await g.shoot(
    'surface-document-mode-desktop',
    theme: 'clean_paper',
    prepare: (s) async {
      if (s.ctrl.layoutMode != FolioLayoutMode.openFolio) {
        s.ctrl.toggleLayoutMode();
      }
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-document-mode-phone',
    size: GallerySize.phone,
    theme: 'warm_ivory',
    prepare: (s) async {
      if (s.ctrl.layoutMode != FolioLayoutMode.openFolio) {
        s.ctrl.toggleLayoutMode();
      }
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-subagent-live-drawer',
    size: GallerySize.wide,
    theme: 'night_blue',
    fixtures: _seedSubagentRunsAndTranscript,
    prepare: (s) async {
      await s.ctrl.refreshAgentRuns();
      await s.tester.pumpAndSettle();
      await s.tap(find.text(s.t(L10nKey.subagentActionInspect)));
    },
  );
  await g.shoot(
    'surface-subagent-conflict-sheet',
    size: GallerySize.wide,
    theme: 'deep_sepia',
    fixtures: _seedSubagentRunsAndTranscript,
    prepare: (s) async {
      await s.ctrl.refreshAgentRuns();
      await s.tester.pumpAndSettle();
      await s.tap(find.text(s.t(L10nKey.subagentConflictOpen)));
    },
  );
  await g.shoot(
    'surface-turn-rewind-overlay',
    fixtures: _seedCheckpoints,
    prepare: (s) async {
      s.ctrl.openRewindMenu();
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-session-tree-overlay',
    theme: 'warm_ivory',
    prepare: (s) async {
      s.ctrl.openSessionTree();
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-global-search-modal',
    fixtures: seedGallerySearchHits,
    prepare: (s) async {
      s.ctrl.openGlobalSearch();
      await s.tester.pumpAndSettle();
      final field = find.byType(EditableText).first;
      await s.tester.enterText(field, 'WAL');
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-tab-switcher-modal',
    theme: 'dark_slate',
    prepare: (s) async {
      await s.ctrl.selectThread('t-2');
      await s.ctrl.selectThread('t-rich');
      await s.ctrl.selectThread('t-1');
      s.ctrl.openTabSwitcher();
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-composer-prompts-popover',
    fixtures: _seedPromptTemplates,
    prepare: (s) async {
      await s.ctrl.ensureLibraryLoaded();
      await s.tap(find.byType(ComposerPromptsControl));
    },
  );
  await g.shoot(
    'surface-prompt-editor-dialog',
    fixtures: _seedPromptTemplates,
    prepare: (s) async {
      await s.ctrl.ensureLibraryLoaded();
      await s.tap(find.byType(ComposerPromptsControl));
      await s.tap(find.text(s.t(L10nKey.composerPromptsNew)));
    },
  );
  await g.shoot(
    'surface-composer-trigger-slash',
    fixtures: _seedPromptTemplates,
    prepare: (s) async {
      await s.ctrl.ensureLibraryLoaded();
      final field = find.descendant(
        of: find.byType(FolioComposer),
        matching: find.byType(EditableText),
      );
      await s.tester.tap(field);
      await s.tester.enterText(field, '/');
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-composer-trigger-mention',
    fixtures: seedContextAndSkills,
    prepare: (s) async {
      await s.ctrl.ensureLibraryLoaded();
      final field = find.descendant(
        of: find.byType(FolioComposer),
        matching: find.byType(EditableText),
      );
      await s.tester.tap(field);
      await s.tester.enterText(field, '@');
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-quick-ask-desktop',
    size: const Size(680, 480),
    theme: 'day',
    quickAsk: true,
  );
  await g.shoot(
    'surface-quick-ask-night',
    size: const Size(680, 480),
    theme: 'night',
    quickAsk: true,
  );
  await g.shoot(
    'surface-toast-banner',
    settle: false,
    prepare: (s) async {
      s.ctrl.showToast(
        L10nKey.toastSettingsSaved,
        tone: ToastTone.ok,
        duration: const Duration(seconds: 30),
      );
      await s.tester.pump(const Duration(milliseconds: 200));
    },
  );
  await g.shoot(
    'surface-split-secondary-pane',
    size: GallerySize.wide,
    theme: 'blue_cream',
    prepare: (s) async {
      s.ctrl.toggleSplitView(secondaryThreadId: 't-rich');
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-project-workspace-desktop',
    theme: 'day',
    fixtures: _seedProjectWorkspace,
    prepare: (s) async {
      s.ctrl.openProjectWorkspace('proj-bistre');
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'surface-project-workspace-phone',
    size: GallerySize.phone,
    theme: 'day',
    fixtures: _seedProjectWorkspace,
    prepare: (s) async {
      s.ctrl.openProjectWorkspace('proj-bistre');
      await s.tester.pumpAndSettle();
    },
  );
}

void _seedProjectWorkspace(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  const project = EngineProject(
    id: 'proj-bistre',
    name: 'bistre',
    folderPath: '/work/bistre',
    instructions:
        'Follow Sepia Book ink primitives and keep schema zero-migration.',
  );
  gw.threads[0] = gw.threads[0].withWorkspace(project.id);
  gw.threads[1] = gw.threads[1].withWorkspace(project.id);
  gw
    ..on<List<EngineProject>>('listProjects', (_) => const [project])
    ..on<List<EngineMemoryEntry>>(
      'listMemoryEntries',
      (_) => <EngineMemoryEntry>[
        EngineMemoryEntry(
          id: 'pm-1',
          scope: 'project',
          scopeId: project.id,
          key: 'guards',
          content: 'Keep all repository guards green before pushing.',
          pinned: true,
          updatedAtMs: now - 3600000,
        ),
        EngineMemoryEntry(
          id: 'pm-2',
          scope: 'project',
          scopeId: project.id,
          key: 'schema',
          content: 'Reuse existing workspaces, memory_entries, and cron_jobs tables.',
          updatedAtMs: now - 7200000,
        ),
      ],
    )
    ..on<List<EngineCronJob>>(
      'listCronJobs',
      (_) => <EngineCronJob>[
        EngineCronJob(
          id: 'pc-1',
          name: 'Nightly workspace audit',
          scheduleExpr: '0 2 * * *',
          prompt: 'Run cargo test and flutter analyze on /work/bistre.',
          workspaceId: project.id,
          nextRunMs: now + 21600000,
        ),
      ],
    );
}

/// Seeds global-search hits for both LTR and RTL GlobalSearchModal captures.
void seedGallerySearchHits(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  gw.on<List<EngineSearchHit>>(
    'searchMessages',
    (_) => <EngineSearchHit>[
      EngineSearchHit(
        nodeId: 'n-2b',
        threadId: 't-1',
        threadTitle: 'Refactor SQLite WAL actor',
        workspaceId: 'ws',
        role: 'assistant',
        snippet: 'Isolating writes on one actor thread eliminates SQLITE_BUSY during WAL checkpoints.',
        createdAtMs: now - 300000,
      ),
      EngineSearchHit(
        nodeId: 'n-rich-2',
        threadId: 't-rich',
        threadTitle: 'Architecture & Benchmark Report',
        workspaceId: 'ws',
        role: 'assistant',
        snippet: 'Storage | SQLite WAL | p95 <= 15 ms',
        createdAtMs: now - 430000000,
      ),
    ],
  );
}

/// Seeds active and conflict-preserved subagents for gallery Runs Dock and drawers.
void seedSubagentRuns(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  final runs = <EngineAgentRun>[
    EngineAgentRun(
      id: 'sub-worker-1',
      threadId: 't-1',
      parentRunId: 'run-main',
      subRunId: 'sub-worker-1',
      mode: 'worker',
      status: 'running',
      stepIndex: 3,
      maxSteps: 10,
      unattendedPolicy: 'ask',
      lastHeartbeatMs: now - 2000,
      costMicros: 420000,
      spawnDepth: 1,
      heldBy: 'orchestrator',
      createdAtMs: now - 42000,
      updatedAtMs: now - 2000,
    ),
    EngineAgentRun(
      id: 'sub-verify-2',
      threadId: 't-1',
      parentRunId: 'sub-worker-1',
      subRunId: 'sub-verify-2',
      mode: 'verifier',
      status: 'conflict_preserved',
      stepIndex: 4,
      maxSteps: 8,
      unattendedPolicy: 'ask',
      worktreePath: '/tmp/bistre-wt-verify',
      lastHeartbeatMs: now - 5000,
      costMicros: 180000,
      spawnDepth: 2,
      heldBy: 'user',
      createdAtMs: now - 30000,
      updatedAtMs: now - 5000,
    ),
  ];
  gw.on<List<EngineAgentRun>>('listAgentRuns', (c) {
    final onlyActive = c.named['onlyActive'] == true;
    return onlyActive ? runs.where((r) => r.isActive).toList() : runs;
  });
}

void _seedSubagentRunsAndTranscript(GalleryGateway gw) {
  seedSubagentRuns(gw);
  final now = galleryClock().millisecondsSinceEpoch;
  const conflictDiff =
      '--- a/crates/bistre-storage/src/wal.rs\n'
      '+++ b/crates/bistre-storage/src/wal.rs\n'
      '@@ -41,6 +41,7 @@\n'
      ' pub fn configure_wal(conn: &Connection) -> Result<()> {\n'
      '-    conn.pragma_update(None, "synchronous", "NORMAL")?;\n'
      '+    conn.pragma_update(None, "synchronous", "FULL")?;\n'
      '+    conn.pragma_update(None, "wal_autocheckpoint", 1000)?;\n'
      '     Ok(())\n'
      ' }';
  gw.on<String>('getSubagentConflictDiff', (_) => conflictDiff);
  gw.on<EngineWorktreePreviewResult>(
    'previewSubagentWorktree',
    (c) => EngineWorktreePreviewResult(
      subRunId: (c.arg(0) as String?) ?? 'sub-verify-2',
      status: 'conflict_preserved',
      unifiedDiff: conflictDiff,
      filesChanged: const <String>['crates/bistre-storage/src/wal.rs'],
      worktreePath: '/tmp/bistre-wt-verify',
    ),
  );
  gw.on<EngineSubagentTranscriptSlice>('listSubagentTranscript', (c) {
    final subRunId = (c.named['subRunId'] as String?) ?? 'sub-worker-1';
    final mode = (c.named['mode'] as String?) ?? 'slice';
    return EngineSubagentTranscriptSlice(
      subRunId: subRunId,
      mode: mode,
      totalEntries: 2,
      indexRows: const <EngineSubagentTranscriptIndexRow>[
        EngineSubagentTranscriptIndexRow(
          step: 1,
          eventType: 'tool_call',
          toolName: 'read',
          status: 'completed',
          charLen: 120,
          errorFlag: false,
        ),
        EngineSubagentTranscriptIndexRow(
          step: 2,
          eventType: 'tool_call',
          toolName: 'edit',
          status: 'completed',
          charLen: 260,
          errorFlag: false,
        ),
      ],
      entries: <EngineSubagentTranscriptEntry>[
        EngineSubagentTranscriptEntry(
          id: 'tr-1',
          step: 1,
          role: 'tool',
          toolName: 'read',
          content: 'Inspected crates/bistre-storage/src/wal.rs (212 lines).',
          status: 'completed',
          createdAtMs: now - 25000,
          truncated: false,
        ),
        EngineSubagentTranscriptEntry(
          id: 'tr-2',
          step: 2,
          role: 'assistant',
          toolName: 'edit',
          content: conflictDiff,
          status: 'completed',
          createdAtMs: now - 12000,
          truncated: false,
        ),
      ],
    );
  });
}

void _seedCheckpoints(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  gw.on<List<EngineCheckpoint>>(
    'listCheckpoints',
    (_) => <EngineCheckpoint>[
      EngineCheckpoint(
        id: 'cp-1',
        threadId: 't-1',
        filePath: 'crates/bistre-storage/src/wal.rs',
        preHashBlake3: 'a1b2c3d4e5f6',
        postHashBlake3: 'f6e5d4c3b2a1',
        createdAtMs: now - 180000,
        preImageBytes: 4210,
        runId: 'run-1',
        nodeId: 'n-2b',
      ),
      EngineCheckpoint(
        id: 'cp-2',
        threadId: 't-1',
        filePath: 'crates/bistre-core/src/engine/engine_runs.rs',
        preHashBlake3: '112233445566',
        postHashBlake3: '665544332211',
        createdAtMs: now - 90000,
        preImageBytes: 8192,
        runId: 'run-1',
        nodeId: 'n-2b',
      ),
    ],
  );
}

void _seedPromptTemplates(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  gw.on<List<EnginePromptTemplate>>(
    'listPromptTemplates',
    (_) => <EnginePromptTemplate>[
      EnginePromptTemplate(
        id: 'pt-1',
        title: 'WAL Checkpoint Audit',
        body: 'Review {{file}} for SQLite WAL lock contention and reader starvation.',
        tags: const <String>['rust', 'storage'],
        usageCount: 12,
        createdAtMs: now - 900000,
        updatedAtMs: now - 300000,
      ),
      EnginePromptTemplate(
        id: 'pt-2',
        title: 'Concise Release Summary',
        body: 'Summarize the key user-facing changes in 3 bullet points.',
        tags: const <String>['release'],
        usageCount: 5,
        createdAtMs: now - 600000,
        updatedAtMs: now - 200000,
      ),
    ],
  );
}
