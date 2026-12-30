import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shell_harness.dart';

const EngineNodeAttachment kSentAttachment = EngineNodeAttachment(
  name: 'notes.pdf',
  mimeType: 'application/pdf',
  sizeBytes: 900,
  blobRelPath: 'attachments/def.pdf',
);

const EngineNodeAttachment kMadeAttachment = EngineNodeAttachment(
  name: 'summary.pdf',
  mimeType: 'application/pdf',
  sizeBytes: 700,
  blobRelPath: 'attachments/ghi.pdf',
);

/// Pumps a shell with a 1-turn conversation carrying user-sent and assistant-made attachments.
Future<ShellHarness> pumpFilesChat(
  WidgetTester tester,
  UiDisplayPrefs prefs, {
  required ShellLayout layout,
  required String locale,
  ShellHarness? prev,
}) async {
  if (prev != null) await prev.dispose();
  await tester.pumpWidget(const SizedBox());
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final chat = gw.seedThread(title: 'Files', updatedAtMs: 1000);
  final ask = gw.seedNode(
    threadId: chat.id,
    role: 'user',
    content: 'Sum this up',
    attachments: const [kSentAttachment],
  );
  gw.seedNode(
    threadId: chat.id,
    parentId: ask.id,
    role: 'assistant',
    content: 'Here it is.',
    attachments: const [kMadeAttachment],
  );
  gw.kvMeta[kUiPrefsKvKey] = jsonEncode(prefs.toWireMap());
  final s = await ShellHarness.pump(
    tester,
    gateway: gw,
    layout: layout,
    locale: locale,
  );
  await tester.pumpAndSettle();
  return s;
}

/// Wires Studio overview RPCs (background tasks, agent runs, thread goal) and returns backing lists.
(RecordingStubGateway, List<EngineBackgroundTask>, List<EngineAgentRun>)
wireStudioOverviewGateway() {
  final tasks = <EngineBackgroundTask>[];
  final runs = <EngineAgentRun>[];
  EngineThreadGoal? goal;
  final gw = RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<List<EngineBackgroundTask>>(
      'listBackgroundTasks',
      (_) => List.of(tasks),
    )
    ..on<bool>('killBackgroundTask', (c) {
      final id = c.arg(0)! as String;
      final i = tasks.indexWhere((t) => t.id == id);
      if (i < 0) return false;
      final o = tasks[i];
      tasks[i] = EngineBackgroundTask(
        id: o.id,
        threadId: o.threadId,
        label: o.label,
        command: o.command,
        status: 'killed',
        outputTail: o.outputTail,
        startedAtMs: o.startedAtMs,
        finishedAtMs: 200,
      );
      return true;
    })
    ..on<List<EngineAgentRun>>('listAgentRuns', (_) => List.of(runs))
    ..on<EngineThreadGoal?>('getThreadGoal', (_) => goal)
    ..on<EngineThreadGoal?>('setThreadGoal', (c) {
      return goal = EngineThreadGoal(
        objective: c.named['objective']! as String,
        completed: false,
      );
    });
  return (gw, tasks, runs);
}

/// Seeds 1 running + 3 completed tasks (ordered newest-first so check 4 is collapsed) and 2 subagent runs.
void seedStudioOverviewData(
  String tid,
  List<EngineBackgroundTask> tasks,
  List<EngineAgentRun> runs,
) {
  tasks.add(
    EngineBackgroundTask(
      id: 'bg-1',
      threadId: tid,
      label: 'Run verification suite',
      command: 'cargo nextest run',
      status: 'running',
      outputTail: 'Running 42 tests...',
      startedAtMs: 100,
    ),
  );
  for (var i = 2; i <= 4; i++) {
    tasks.add(
      EngineBackgroundTask(
        id: 'bg-$i',
        threadId: tid,
        label: 'Completed check $i',
        command: 'echo ok $i',
        status: 'completed',
        exitCode: 0,
        startedAtMs: 90 - i,
        finishedAtMs: 95 - i,
      ),
    );
  }
  runs.addAll([
    EngineAgentRun(
      id: 'sub-1',
      threadId: tid,
      parentRunId: 'run-parent',
      mode: 'act',
      status: EngineRunStatus.running,
      stepIndex: 1,
      maxSteps: 8,
      unattendedPolicy: 'ask',
      lastHeartbeatMs: 100,
      costMicros: 0,
      partialThinkingBuffer: 'Audit storage layer',
      partialTextBuffer: 'Checked WAL pool concurrency',
      createdAtMs: 10,
      updatedAtMs: 20,
    ),
    EngineAgentRun(
      id: 'sub-2',
      threadId: tid,
      parentRunId: 'run-parent',
      mode: 'act',
      status: EngineRunStatus.completed,
      stepIndex: 2,
      maxSteps: 8,
      unattendedPolicy: 'ask',
      lastHeartbeatMs: 100,
      costMicros: 0,
      partialThinkingBuffer: 'Inspect FFI bridge',
      partialTextBuffer: 'Verified DTO mapping',
      createdAtMs: 11,
      updatedAtMs: 21,
    ),
  ]);
}

/// Wires `generateThreadTitle` and `translateNode` on a fresh gateway.
RecordingStubGateway wireTitleAndTranslateGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw
    ..on<EngineThread>('generateThreadTitle', (c) {
      final tid = c.arg(0)! as String;
      final i = gw.threads.indexWhere((t) => t.id == tid);
      final o = gw.threads[i];
      return gw.threads[i] = EngineThread(
        id: o.id,
        workspaceId: o.workspaceId,
        title: 'Clean Auto Title',
        mode: o.mode,
        createdAtMs: o.createdAtMs,
        updatedAtMs: ++gw.clock,
      );
    })
    ..on<EngineNode>('translateNode', (c) {
      final tid = c.named['threadId']! as String;
      final nid = c.named['nodeId']! as String;
      final orig = gw.nodes.firstWhere((n) => n.id == nid);
      final tr = gw.seedNode(
        threadId: tid,
        parentId: orig.parentId,
        role: orig.role,
        content: 'Translated: ${orig.content}',
      );
      gw.emit(NodeCommittedEvent(tr));
      return tr;
    });
  return gw;
}

/// Seeds initial created/edited checkpoints for Studio Files checks.
List<EngineCheckpoint> seedInitialCheckpoints(String tid) => [
  EngineCheckpoint(
    id: 'cp-created',
    threadId: tid,
    filePath: 'lib/new_widget.dart',
    preHashBlake3: kAbsentFileDigest,
    postHashBlake3: '1122334455667788',
    createdAtMs: 1000,
  ),
  EngineCheckpoint(
    id: 'cp-edited',
    threadId: tid,
    filePath: 'lib/existing.dart',
    preHashBlake3: 'aabbccdd11223344',
    postHashBlake3: '9988776655443322',
    createdAtMs: 2000,
  ),
];

/// Emits a `ToolExecutionUpdatedEvent` matching a live `fs_write` checkpoint.
ToolExecutionUpdatedEvent makeLiveCheckpointEvent(String tid) =>
    ToolExecutionUpdatedEvent(
      threadId: tid,
      runId: 'run-live',
      callId: 'call-1',
      toolName: 'fs_write',
      riskTier: 'tier1_workspace_write',
      status: 'completed',
      summary: 'fs_write lib/live_created.dart',
      outputText: 'ok',
      checkpointId: 'cp-live',
    );

/// Builds a [GoalUpdatedEvent] with status `'waiting_tasks'`.
GoalUpdatedEvent makeWaitingTasksGoalEvent(String tid) => GoalUpdatedEvent(
  threadId: tid,
  objective: 'Ship reactive tasks and studio view',
  status: 'waiting_tasks',
  completed: false,
  summary: '',
  verification: '',
  checkCount: 1,
  maxChecks: 3,
);

/// Wires `workspaceHooksStatus` and `approveWorkspaceHooks` on a fresh gateway.
RecordingStubGateway wireWorkspaceHooksGateway() {
  var approved = false;
  return RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<EngineWorkspaceHooksStatus?>(
      'workspaceHooksStatus',
      (_) => EngineWorkspaceHooksStatus(
        hooks: const [
          EngineWorkspaceHook(
            event: 'pre_tool_use',
            command: 'cargo fmt --check',
            toolFilter: 'edit',
          ),
        ],
        digest: 'abc123',
        approved: approved,
      ),
    )
    ..on<void>('approveWorkspaceHooks', (_) => approved = true);
}

/// Wires paged `searchMcpRegistry` on a fresh gateway.
RecordingStubGateway wireMcpRegistryGateway(
  EngineMcpRegistryEntry Function(String name) entry,
) => RecordingStubGateway(seedConnectedOpenAi: true)
  ..on<EngineMcpRegistryPage>('searchMcpRegistry', (c) {
    final q = c.arg(0)! as String;
    return c.named['cursor'] == null
        ? EngineMcpRegistryPage(
            entries: [entry('notes$q')],
            nextCursor: 'page2',
          )
        : EngineMcpRegistryPage(entries: [entry('files')]);
  });

/// Wires an OTA download-progress event with [mb] downloaded of 10 MB.
UpdateDownloadProgressEvent makeOtaProgress(int mb, String phase) =>
    UpdateDownloadProgressEvent(
      UpdateDownloadProgress(
        version: '1.3.0',
        downloadedBytes: mb * 1024 * 1024,
        totalBytes: 10 * 1024 * 1024,
        phase: phase,
      ),
    );

/// Wires a gateway that fails `stageUpdate` and `installStagedUpdate` with pending `9.0.0`.
RecordingStubGateway wireOtaFailureGateway() =>
    RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<String>(
        'stageUpdate',
        (_) => throw StateError('diag.ota.integrity_failed:asset_mismatch'),
      )
      ..on<String?>('pendingUpdateVersion', (_) => '9.0.0')
      ..on<String>(
        'installStagedUpdate',
        (_) => throw StateError('diag.ota.install_failed:install_cancelled'),
      );

/// Wires `importSettingsJson` that rejects unless `allowLoosening == true`.
RecordingStubGateway wireSafetyImportGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.on<EngineSettings>('importSettingsJson', (c) {
    if (c.args['allowLoosening'] != true) {
      throw StateError('diag.import.loosens_safety');
    }
    return gw.settings;
  });
  return gw;
}

/// Wires Studio chat files + request inspector (togglable error) on a 1-turn trip gateway.
RecordingStubGateway wireStudioFilesAndInspectGateway({
  required List<EngineChatFile> files,
  required bool Function() shouldFail,
}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final th = gw.seedThread(title: 'Trip', updatedAtMs: 2000);
  final ask = gw.seedNode(threadId: th.id, role: 'user', content: 'Where to?');
  gw.seedNode(
    threadId: th.id,
    parentId: ask.id,
    role: 'assistant',
    content: 'Porto.',
  );
  gw
    ..on<List<EngineChatFile>>('listChatFiles', (_) => files)
    ..on<EngineInspectedRequest>('inspectNextRequest', (_) {
      if (shouldFail()) throw StateError('diag.provider.headers_invalid');
      return const EngineInspectedRequest(
        method: 'POST',
        url: 'https://api.openai.com/v1/responses',
        dialect: 'openai',
        model: kTestChatModel,
        headers: [('content-type', 'application/json')],
        bodyJson: '{}',
      );
    });
  return gw;
}

/// Builds a live `cp-live` checkpoint for Studio Files checks.
EngineCheckpoint makeLiveCheckpoint(String tid) => EngineCheckpoint(
  id: 'cp-live',
  threadId: tid,
  filePath: 'lib/live_created.dart',
  preHashBlake3: kAbsentFileDigest,
  postHashBlake3: 'ffeeddccbbaa9988',
  createdAtMs: 3000,
);

/// Adds one stdio and one HTTP MCP server to [ctrl].
Future<void> seedLocalAndRemoteMcp(FolioController ctrl) async {
  await ctrl.addMcpServer(
    const EngineMcpServerConfig(
      id: 'mcp_local',
      name: 'Local',
      transport: 'stdio',
      command: 'mcp-local',
    ),
  );
  await ctrl.addMcpServer(
    const EngineMcpServerConfig(
      id: 'mcp_remote',
      name: 'Remote',
      transport: 'http',
      url: 'https://mcp.example.com/mcp',
    ),
  );
}

/// Builds a gateway stubbing `checkForUpdates` with [check] or throwing [error].
RecordingStubGateway wireOtaCheckGateway({
  EngineUpdateCheck? check,
  String? error,
  bool autoCheck = true,
}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  if (!autoCheck) gw.settings = const EngineSettings(otaAutoCheck: false);
  gw.on<EngineUpdateCheck>('checkForUpdates', (_) {
    if (error != null) throw StateError(error);
    return check!;
  });
  return gw;
}

/// Returns the global [TextBox] for [part] inside the passage header [Wrap] matching [speaker] + [model].
TextBox findRichHeaderBox(
  WidgetTester t,
  String speaker,
  String model,
  String part,
) {
  final headerWrap = find.byWidgetPredicate((w) {
    if (w is! Wrap) return false;
    final texts = w.children
        .whereType<Text>()
        .map((c) => c.data ?? '')
        .join(' ');
    return texts.contains(speaker) && texts.contains(model);
  });
  final hdr = t.renderObject<RenderParagraph>(
    find.descendant(
      of: headerWrap,
      matching: find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().contains(part),
      ),
    ),
  );
  final i = hdr.text.toPlainText().indexOf(part);
  final local = hdr
      .getBoxesForSelection(
        TextSelection(baseOffset: i, extentOffset: i + part.length),
      )
      .first;
  final origin = hdr.localToGlobal(Offset.zero);
  return TextBox.fromLTRBD(
    local.left + origin.dx,
    local.top + origin.dy,
    local.right + origin.dx,
    local.bottom + origin.dy,
    local.direction,
  );
}

/// Taps [f] and pumps until settled.
Future<void> tapSettled(WidgetTester t, Finder f) async {
  await t.tap(f);
  await t.pumpAndSettle(const Duration(milliseconds: 250));
}

/// Ensures [f] is visible, settles, then taps [f] and settles.
Future<void> tapVisible(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pumpAndSettle(const Duration(milliseconds: 250));
  await tapSettled(t, f);
}

/// Enters [text] into [box], dispatches Done, unfocuses, and settles.
Future<void> submitTextField(WidgetTester t, Finder box, String text) async {
  await t.enterText(box, text);
  await t.testTextInput.receiveAction(TextInputAction.done);
  FocusManager.instance.primaryFocus?.unfocus();
  await t.pumpAndSettle(const Duration(milliseconds: 250));
}
