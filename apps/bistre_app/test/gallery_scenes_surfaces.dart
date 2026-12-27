/// Interactive UI surface gallery scenes covering Document mode, subagent drawers
/// and conflict sheets, rewind/session-tree/search/tab-switcher overlays, composer
/// prompts and trigger menus, QuickAskScreen, toast banners, and split view.
library;

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/chat/composer/composer_prompts_control.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_gateway.dart';
import 'support/gallery_scenes.dart';
import 'support/render_projection_stub.dart';

/// Captures full-app scenes for surviving interactive UI surfaces.
Future<void> shootSurfaceGalleryScenes(GalleryShooter g) async {
  await g.shoot(
    'surface-shared-todo-ledger',
    theme: 'day',
    fixtures: _seedSharedTodoLedger,
    prepare: (s) async {
      await s.ctrl.refreshTodos();
      await s.tester.pumpAndSettle();
      await s.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
    },
  );
  await g.shoot(
    'surface-subagent-live-drawer',
    size: GallerySize.wide,
    theme: 'night',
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
    'surface-inline-branch-compare',
    theme: 'day',
    prepare: (s) async {
      s.ctrl.toggleLatestForkCompare();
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
    'surface-composer-prompts-popover',
    fixtures: _seedPromptTemplates,
    prepare: (s) async {
      await s.ctrl.libraryController.ensureLibraryLoaded();
      await s.tap(find.byType(ComposerPromptsControl));
    },
  );
  await g.shoot(
    'surface-sidebar-assistant-tab',
    theme: 'day',
    prepare: (s) async {
      await s.tap(find.text(s.t(L10nKey.sidebarTabAssistant)));
    },
  );
  await g.shoot(
    'surface-assistant-editor-dialog',
    theme: 'day',
    prepare: (s) async {
      await s.tap(find.text(s.t(L10nKey.sidebarTabAssistant)));
      await s.tap(find.byKey(const Key('sidebar_add_assistant_btn')));
    },
  );
  await g.shoot(
    'surface-prompt-editor-dialog',
    fixtures: _seedPromptTemplates,
    prepare: (s) async {
      await s.ctrl.libraryController.ensureLibraryLoaded();
      await s.tap(find.byType(ComposerPromptsControl));
      await s.tap(find.text(s.t(L10nKey.composerPromptsNew)));
    },
  );
  await g.shoot(
    'surface-composer-trigger-slash',
    fixtures: _seedPromptTemplates,
    prepare: (s) async {
      await s.ctrl.libraryController.ensureLibraryLoaded();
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
      await s.ctrl.libraryController.ensureLibraryLoaded();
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
    'surface-branch-fold-more-actions-day',
    theme: 'day',
    fixtures: _seedBranchFoldBanner,
    prepare: (s) async {
      final hover = await s.tester.createGesture(kind: PointerDeviceKind.mouse);
      await hover.addPointer(location: Offset.zero);
      await hover.moveTo(
        s.tester.getCenter(find.text('Clean Single-Writer WAL Pattern')),
      );
      await s.tester.pumpAndSettle();
      final moreBtn = find.byWidgetPredicate(
        (w) =>
            w is BistreIconButton &&
            w.semanticsLabel == s.t(L10nKey.chatActionMore),
      );
      await s.tester.tap(moreBtn.last);
      await hover.removePointer();
      await s.tester.pumpAndSettle();
      await _scrollFeedToTop(s);
    },
  );
  await g.shoot(
    'surface-branch-fold-night-200-ar',
    theme: 'night',
    textScale: 2.0,
    locale: 'ar',
    fixtures: _seedBranchFoldBanner,
    prepare: _scrollFeedToTop,
  );
}

Future<void> _scrollFeedToTop(GalleryScene s) async {
  final feed = find.bySubtype<CustomScrollView>().first;
  final scrollable = find.descendant(
    of: feed,
    matching: find.byType(Scrollable),
  );
  s.tester.state<ScrollableState>(scrollable.first).position.jumpTo(0);
  await s.tester.pumpAndSettle();
}

void _seedBranchFoldBanner(GalleryGateway gw) {
  gw.on<EngineRenderProjection>('getThreadRenderProjection', (call) {
    final req = call.arg(0)! as EngineRenderProjectionRequest;
    final base = buildStubRenderProjection(gw, req);
    final foldId = 'f' * 64;
    final headId = 'a' * 64;
    final banner = EngineRenderRow(
      key: 'row:fold:$foldId',
      kind: 'branch_fold_banner',
      nodeId: foldId,
      role: 'branch_fold',
      body: 'Summarized earlier WAL lock audit and schema migration notes.',
      actions: const <String>['unfold_branch'],
      branchFold: EngineRenderBranchFold(
        foldedBranchHead: headId,
        foldedCount: 4,
        summary:
            'Summarized earlier WAL lock audit and schema migration notes.',
      ),
    );
    return EngineRenderProjection(
      schemaVersion: base.schemaVersion,
      threadId: base.threadId,
      rows: <EngineRenderRow>[banner, ...base.rows],
      visibleNodeCount: base.visibleNodeCount,
      navTurnCount: base.navTurnCount + 1,
      committedToolCallIds: base.committedToolCallIds,
      trailingLiveSteps: base.trailingLiveSteps,
      trailingDurationMs: base.trailingDurationMs,
      trailingHasSignature: base.trailingHasSignature,
      hasEarlier: base.hasEarlier,
      oldestNodeId: base.oldestNodeId,
    );
  });
}

void _seedSharedTodoLedger(GalleryGateway gw) {
  gw.on<List<EngineTodoItemRecord>>(
    'listTodosForBranch',
    (_) => const <EngineTodoItemRecord>[
      EngineTodoItemRecord(
        id: 'todo-1',
        threadId: 't-1',
        title: 'Isolate SQLite WAL writer onto dedicated actor thread',
        details: 'Keep read transactions lock-free during checkpoints.',
        status: 'completed',
        proofLinks: <EngineTodoProofLink>[
          EngineTodoProofLink(
            kind: 'file',
            target: 'crates/bistre-storage/src/wal.rs',
          ),
        ],
      ),
      EngineTodoItemRecord(
        id: 'todo-2',
        threadId: 't-1',
        title: 'Wire @file and @diff context mentions to Rust resolver',
        status: 'in_progress',
      ),
      EngineTodoItemRecord(
        id: 'todo-3',
        threadId: 't-1',
        title: 'Verify Linux gallery goldens with visual inspection',
      ),
    ],
  );
}

/// Seeds pre-cleaned global-search hits (matching Rust's `strip_markdown_snippet`
/// contract) for both LTR and RTL GlobalSearchModal captures.
void seedGallerySearchHits(GalleryGateway gw) {
  final now = galleryClock().millisecondsSinceEpoch;
  gw.on<List<EngineSearchHit>>(
    'searchNodes',
    (_) => <EngineSearchHit>[
      EngineSearchHit(
        nodeId: 'n-1',
        threadId: 't-1',
        threadTitle: 'Refactor SQLite WAL actor',
        workspaceId: 'ws',
        role: 'user',
        snippet: 'How should we keep SQLite WAL checkpoints fast without blocking UI reads?',
        highlightRanges: const [(start: 26, end: 29)],
        createdAtMs: now - 500000,
      ),
      EngineSearchHit(
        nodeId: 'n-2b',
        threadId: 't-1',
        threadTitle: 'Refactor SQLite WAL actor',
        workspaceId: 'ws',
        role: 'assistant',
        snippet: 'Clean Single-Writer WAL Pattern \u00B7 Isolating writes on one actor thread eliminates write-write SQLITE_BUSY while readers run concurrently: Writer: One thread owning the READ_WRITE handle with PRAGMA synchronous = NORMAL.',
        highlightRanges: const [(start: 20, end: 23)],
        createdAtMs: now - 300000,
      ),
      EngineSearchHit(
        nodeId: 'n-rich-2',
        threadId: 't-rich',
        threadTitle: 'Architecture & Benchmark Report',
        workspaceId: 'ws',
        role: 'assistant',
        snippet:
            '...Daemon | Rust Tokio | <= 30 MB | | Storage | SQLite WAL | p95 <= 15 ms | \u00B7 '
            'Frame budget scales with \u03C4 and \u0394 t = 16ms: T_frame = C_layout + C_paint / sqrt(N_slivers)...',
        highlightRanges: const [(start: 55, end: 58)],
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
          targetSummary: 'crates/bistre-storage/src/wal.rs',
        ),
        EngineSubagentTranscriptIndexRow(
          step: 2,
          eventType: 'tool_call',
          toolName: 'edit',
          status: 'completed',
          charLen: 260,
          errorFlag: false,
          targetSummary: 'crates/bistre-storage/src/wal.rs',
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
  final seeded = <EngineCheckpoint>[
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
  ];
  const diffsByPath = <String, String>{
    'crates/bistre-storage/src/wal.rs':
        '--- a/crates/bistre-storage/src/wal.rs\n'
        '+++ b/crates/bistre-storage/src/wal.rs\n'
        '@@ -41,5 +41,6 @@\n'
        ' pub fn configure_wal(conn: &Connection) -> Result<()> {\n'
        '-    conn.pragma_update(None, "synchronous", "FULL")?;\n'
        '+    conn.pragma_update(None, "synchronous", "NORMAL")?;\n'
        '+    conn.pragma_update(None, "wal_autocheckpoint", 1000)?;\n'
        '     Ok(())\n'
        ' }\n',
    'crates/bistre-core/src/engine/engine_runs.rs':
        '--- a/crates/bistre-core/src/engine/engine_runs.rs\n'
        '+++ b/crates/bistre-core/src/engine/engine_runs.rs\n'
        '@@ -112,4 +112,5 @@\n'
        ' pub async fn checkpoint_after_turn(actor: &WalActor) -> Result<()> {\n'
        '-    actor.truncate_blocking().await?;\n'
        '+    actor.checkpoint_passive().await?;\n'
        '     Ok(())\n'
        ' }\n',
  };
  gw.on<List<EngineCheckpoint>>('listCheckpoints', (_) => seeded);
  gw.on<EngineRewindPreview>(
    'previewRewind',
    (_) => EngineRewindPreview(
      files: <EngineRewindFilePreview>[
        for (final cp in seeded)
          EngineRewindFilePreview(
            filePath: cp.filePath,
            action: EngineRewindFileAction.restore,
            diffText: diffsByPath[cp.filePath] ?? '',
          ),
      ],
    ),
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
