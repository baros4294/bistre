import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart'
    show persistShellPrefixAllowlistUpdate, reloadShellPrefixAllowlist;

mixin FolioStudioMixin on FolioControllerBase {
  // --- Session Tree, Multimodal Attachments & Provider QoL ---

  bool get sessionTreeOpen => prefs.sessionTreeOpen;

  bool get sessionTreePromptsOnly => prefs.sessionTreePromptsOnly;

  bool get rewindMenuOpen => prefs.rewindMenuOpen;

  String? get rewindCheckpointId => prefs.rewindCheckpointId;

  List<ComposerAttachment> get attachments =>
      media.attachmentsFor(threadStore.activeThread?.id);

  List<EngineNode> get allThreadNodes => threadStore.nodes;

  Map<String, List<String>> get shellPrefixAllowlist =>
      threadStore.shellPrefixAllowlist;

  Future<void> refreshShellPrefixAllowlist() =>
      reloadShellPrefixAllowlist(this);

  Future<void> removeShellPrefixAllowlistEntry(String ws, String p) =>
      persistShellPrefixAllowlistUpdate(this, ws, p);

  Future<void> clearShellPrefixAllowlist() =>
      persistShellPrefixAllowlistUpdate(this);

  void openSessionTree({bool onlyUserPrompts = false}) {
    // Load lightweight tree outline (`A-076`) instead of paging full message bodies into RAM.
    unawaited(refreshTreeOutline());
    prefs.sessionTreeOpen = true;
    prefs.sessionTreePromptsOnly = onlyUserPrompts;
    prefs.commandPaletteOpen = false;
    notify(StoreMask.prefs);
  }

  void closeSessionTree() {
    if (!prefs.sessionTreeOpen) return;
    prefs.sessionTreeOpen = false;
    notify(StoreMask.prefs);
  }

  void openRewindMenu({String? checkpointId}) {
    unawaited(refreshCheckpoints());
    prefs.rewindMenuOpen = true;
    prefs.rewindCheckpointId = checkpointId;
    prefs.commandPaletteOpen = false;
    notify(StoreMask.prefs);
  }

  /// Refreshes thread checkpoints and nodes after a confirmed turn or checkpoint rewind.
  Future<void> applyRewindResult(EngineRewindResult res) async {
    final active = threadStore.activeThread;
    if (active == null || session.disposed) return;
    threadStore.checkpoints = await gateway.listCheckpoints(active.id);
    if (res.conversationRewound) {
      threadStore.nodes = await gateway.listNodes(active.id);
      threadStore.branchSelectionVersion++;
      threadStore.branchGeneration++;
    }
    prefs.rewindMenuOpen = false;
    prefs.rewindCheckpointId = null;
    showToast(L10nKey.rewindToastDone);
    notify(StoreMask.thread | StoreMask.prefs);
  }

  /// Selects every ancestor branch index needed so `targetNodeId` appears on the active visible branch.
  void focusBranchNode(String targetNodeId) {
    final byId = <String, EngineNode>{
      for (final n in threadStore.nodes) n.id: n,
    };
    final grouped = threadStore.childrenByParent;
    var cursor = byId[targetNodeId];
    var guard = 0;
    while (cursor != null && guard < threadStore.nodes.length + 1) {
      guard++;
      final parentKey = threadStore.parentKeyOf(cursor);
      final siblings = grouped[parentKey];
      if (siblings != null) {
        final idx = siblings.indexWhere((s) => s.id == cursor!.id);
        if (idx >= 0) {
          threadStore.selectedChildIndex[parentKey] = idx;
          threadStore.branchSelectionVersion++;
          threadStore.branchGeneration++;
        }
      }
      cursor = cursor.parentId != null ? byId[cursor.parentId!] : null;
    }
    notify(StoreMask.threadCtx);
  }

  /// Attaches a file to the target thread's composer, capping images at 4 (`A-095`).
  void addAttachment(ComposerAttachment item, {String? threadId}) {
    final tid = threadId ?? threadStore.activeThread?.id;
    media.addAttachmentFor(tid, item, maxAttachments: 12, maxImages: 4);
    PastedFileStaging.markAttachedFor(this, item.path);
    notify(StoreMask.media);
  }

  void removeAttachment(String id, {String? threadId}) {
    final tid = threadId ?? threadStore.activeThread?.id;
    media.removeAttachmentFor(tid, id);
    notify(StoreMask.media);
  }

  @override
  void reconcileStagedAttachments() {
    PastedFileStaging.reconcileOwner(
      this,
      () => media.attachmentsByThread.values
          .expand((list) => list)
          .map((item) => item.path)
          .where((path) => path.isNotEmpty),
      wipeRequested: catalog.library.wipePending,
      dataDir: session.bootDataDir,
    );
  }

  @override
  void cleanupThreadState(String threadId) {
    super.cleanupThreadState(threadId);
    reconcileStagedAttachments();
  }

  @override
  void dispose() {
    unawaited(PastedFileStaging.wipeOwner(this, dataDir: session.bootDataDir));
    super.dispose();
  }

  void attachInlineFileComment(String filePath, String lineRange) {
    final cleanRange = lineRange.trim();
    final ref = cleanRange.isEmpty ? '@$filePath' : '@$filePath:$cleanRange';
    addAttachment(
      ComposerAttachment(
        id: 'ref_${DateTime.now().millisecondsSinceEpoch}',
        name: ref,
        mimeType: 'text/plain',
        path: filePath,
        inlineReference: ref,
      ),
    );
  }

  Future<void> pickComposerAttachment({
    required String title,
    required String filterLabel,
  }) async {
    final targetThreadId = threadStore.activeThread?.id;
    final path = await BistreDesktopHost.pickLocalFile(
      title: title,
      filterLabel: filterLabel,
      filterSpec: kComposerAttachmentFilterSpec,
    );
    if (session.disposed || path == null || path.trim().isEmpty) return;
    attachLocalFile(path, threadId: targetThreadId);
  }

  /// Ctrl+V in the composer. Returns the text to type, or null when the clipboard became
  /// attachments: copied files or a picture (Windows), or text longer than
  /// [kPasteAsFileChars] as a `.txt` file named [textFileName].
  Future<String?> takeComposerPaste({
    required String textFileName,
    required String imageFileName,
  }) {
    final targetThreadId = threadStore.activeThread?.id;
    return guardOr<String?>(null, () async {
      // Copied files or a picture are read first; when that read fails (no `wl-paste`
      // or `xclip` on Linux, a host error), plain text still pastes.
      final copied = await runNonFatal<({List<String> files, Uint8List? png})?>(
        'clipboard_attachments',
        BistreDesktopHost.clipboardAttachments,
        null,
      );
      if (session.disposed) return null;
      if (copied != null && copied.files.isNotEmpty) {
        for (final f in copied.files) {
          attachLocalFile(f, threadId: targetThreadId);
        }
        return null;
      }
      final png = copied?.png;
      if (png != null) {
        await _stageAndAttachPasted('$imageFileName.png', png, targetThreadId);
        return null;
      }
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      if (session.disposed) return null;
      if (text.length <= kPasteAsFileChars) return text;
      await _stageAndAttachPasted(
        '$textFileName.txt',
        utf8.encode(text),
        targetThreadId,
      );
      return null;
    }, threadId: targetThreadId);
  }

  /// Attaches an image or GIF delivered by the Android IME (`InputConnection.commitContent`).
  /// Fails closed on empty, oversized, or unrecognised payloads without mutating composer text.
  Future<bool> attachInsertedImage({
    required String mimeType,
    required Uint8List? bytes,
    required String imageFileName,
  }) async {
    final targetThreadId = threadStore.activeThread?.id;
    final ext = validateInsertedImagePayload(
      this,
      mimeType: mimeType,
      bytes: bytes,
    );
    if (ext == null) return false;
    try {
      return await _stageAndAttachPasted(
        '$imageFileName.$ext',
        bytes!,
        targetThreadId,
      );
    } catch (e) {
      fail(e, threadId: targetThreadId);
      showToast(L10nKey.toastImageAttachFailed, tone: ToastTone.error);
      return false;
    }
  }

  /// Stages pasted bytes in Bistre's private owner-only temp directory and attaches the file.
  Future<bool> _stageAndAttachPasted(
    String name,
    List<int> bytes,
    String? threadId,
  ) async {
    final staging = PastedFileStaging.forOwner(
      this,
      dataDir: session.bootDataDir,
    );
    final written = await staging.stageBytes(
      bytes,
      fileName: name,
      markPendingAttach: true,
    );
    if (session.disposed) {
      unawaited(staging.unlink(written));
      return false;
    }
    attachLocalFile(written, threadId: threadId, displayName: name);
    return true;
  }

  /// Adds a local file to the message being written (picked, dropped, or pasted), its kind
  /// taken from the extension.
  void attachLocalFile(String path, {String? threadId, String? displayName}) {
    final clean = path.trim();
    if (clean.isEmpty) return;
    final targetThreadId = threadId ?? threadStore.activeThread?.id;
    final trimmedName = displayName?.trim() ?? '';
    final name = trimmedName.isNotEmpty
        ? trimmedName
        : clean.split(RegExp(r'[/\\]')).last;
    final meta = inferAttachmentFileMeta(name);
    final id =
        'att_${DateTime.now().millisecondsSinceEpoch}_${++media.attachmentSeq}';
    addAttachment(
      ComposerAttachment(
        id: id,
        name: name,
        mimeType: meta.mimeType,
        path: clean,
        isImage: meta.isImage,
      ),
      threadId: targetThreadId,
    );
    unawaited(_populateAttachmentSize(id, clean, threadId: targetThreadId));
  }

  Future<void> _populateAttachmentSize(
    String id,
    String path, {
    String? threadId,
  }) => runNonFatal<void>('attachment_size', () async {
    final size = await File(path).length();
    if (session.disposed) return;
    if (media.updateAttachmentSizeFor(threadId, id, size)) {
      notify(StoreMask.media);
    }
  }, null);

  Future<(String, String)> loadProviderOverrides(String providerId) =>
      runNonFatal('provider_overrides_load', () async {
        final raw = await gateway.getKvMeta('provider.overrides:$providerId');
        if (raw == null || raw.trim().isEmpty) return ('', '');
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, Object?>) {
          return (
            decoded['headers_json'] as String? ?? '',
            decoded['body_json'] as String? ?? '',
          );
        }
        return ('', '');
      }, ('', ''));

  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) => guardVoid(() async {
    // Rust validates both fields and binds the headers to the provider's origin.
    await gateway.saveProviderOverrides(
      providerId: providerId,
      headersJson: headersJson,
      bodyJson: bodyJson,
    );
    showToast(L10nKey.toastSettingsSaved);
    notify(StoreMask.catalog);
  });

  // --- Memory, Progressive Skills & Scheduled Automations ---

  List<EngineMemoryEntry> get memoryEntries => catalog.memoryEntries;

  List<EngineSkillIndex> get discoveredSkills => catalog.discoveredSkills;

  List<EngineCronJob> get cronJobs => catalog.cronJobs;

  Future<void> refreshMemorySkillsAndCron() => runNonFatal<void>(
    'memory_cron_skills_refresh',
    () async {
      final workspaceRoot = threadStore.workspaceRootPath;
      final (memories, jobs, skills) = await (
        gateway.listMemoryEntries(),
        gateway.listCronJobs(),
        workspaceRoot.isNotEmpty
            ? gateway.discoverWorkspaceSkills(workspaceRoot)
            : Future<List<EngineSkillIndex>>.value(const <EngineSkillIndex>[]),
      ).wait;
      if (session.disposed) return;
      catalog.memoryEntries = catalog.pendingDeletes.filterMemory(memories);
      catalog.cronJobs = catalog.pendingDeletes.filterCron(jobs);
      catalog.discoveredSkills = skills;
      notify(StoreMask.catalog);
    },
    null,
  );

  Future<void> _mutateMemory(
    Future<void> Function() action, {
    L10nKey? toast,
  }) => guardVoid(() async {
    await action();
    catalog.memoryEntries = catalog.pendingDeletes.filterMemory(
      await gateway.listMemoryEntries(),
    );
    if (toast != null) showToast(toast);
    notify(StoreMask.catalog);
  });

  Future<void> addMemoryEntry({
    required String content,
    String scope = 'global',
  }) async {
    final clean = content.trim();
    if (clean.isEmpty) return;
    await _mutateMemory(
      () => gateway.upsertMemoryEntry(
        scope: scope,
        scopeId: 'default',
        key: 'note_${DateTime.now().millisecondsSinceEpoch}',
        content: clean,
      ),
      toast: L10nKey.toastSettingsSaved,
    );
  }

  Future<void> toggleMemoryPinned(EngineMemoryEntry entry) => _mutateMemory(
    () => gateway.upsertMemoryEntry(
      id: entry.id,
      scope: entry.scope,
      scopeId: entry.scopeId,
      key: entry.key,
      content: entry.content,
      pinned: !entry.pinned,
    ),
  );

  Future<void> deleteMemoryEntry(String entryId) async =>
      catalog.pendingDeletes.deleteMemoryEntry(this, entryId);

  Future<String> loadSkillBody(String skillPath) =>
      threadStore.workspaceRootPath.isEmpty
      ? Future<String>.value('')
      : runNonFatal(
          'skill_body',
          () => gateway.loadSkillBody(threadStore.workspaceRootPath, skillPath),
          '',
        );

  Future<void> _mutateCron(Future<void> Function() action, {L10nKey? toast}) =>
      guardVoid(() async {
        await action();
        catalog.cronJobs = catalog.pendingDeletes.filterCron(
          await gateway.listCronJobs(),
        );
        if (toast != null) showToast(toast);
        notify(StoreMask.catalog);
      });

  Future<void> createCronJob({
    required String name,
    required String scheduleExpr,
    required String prompt,
  }) => _mutateCron(
    () => gateway.upsertCronJob(
      EngineCronJob(
        name: name.trim(),
        scheduleExpr: scheduleExpr.trim(),
        prompt: prompt.trim(),
        assistantId: activeAssistantId,
        unattendedPolicy: prefs.settings.unattendedPolicy,
        // Sandbox auto approves only inside the run's own worktree, so its jobs get one.
        useWorktree: prefs.settings.unattendedPolicy == 'sandbox_worktree_auto',
      ),
    ),
    toast: L10nKey.toastSettingsSaved,
  );

  Future<void> toggleCronJobEnabled(EngineCronJob job, bool enabled) =>
      _mutateCron(
        () => gateway.upsertCronJob(
          EngineCronJob(
            id: job.id,
            name: job.name,
            workspaceId: job.workspaceId,
            assistantId: job.assistantId,
            scheduleExpr: job.scheduleExpr,
            prompt: job.prompt,
            mode: job.mode,
            unattendedPolicy: job.unattendedPolicy,
            useWorktree: job.useWorktree,
            enabled: enabled,
            nextRunMs: job.nextRunMs,
            lastRunId: job.lastRunId,
            lastStatus: job.lastStatus,
          ),
        ),
      );

  Future<void> deleteCronJob(String jobId) async =>
      catalog.pendingDeletes.deleteCronJob(this, jobId);

  void recordToolActivity(ToolActivityEntry entry) =>
      recordToolActivityFor(entry);

  static const Duration _kApprovalTimeout = Duration(seconds: 15);

  /// Answers the paused call [callId] with `approve_once`, `approve_for_thread`, `deny`, or
  /// `stop`, addressed to the exact chat and run that asked (never the active chat).
  Future<void> respondToolApproval(
    String callId,
    String decision, {
    String? feedback,
    bool saveAllowlist = false,
  }) async {
    final idx = toolActivities.indexWhere((e) => e.id == callId);
    if (idx < 0) return;
    final entry = toolActivities[idx];
    if (entry.threadId.isEmpty || entry.runId.isEmpty) return;
    final fb = feedback?.trim() ?? '';
    try {
      await gateway
          .respondToolApproval(
            threadId: entry.threadId,
            runId: entry.runId,
            callId: callId,
            decision: decision,
            feedback: fb.isEmpty ? null : fb,
            saveAllowlist: saveAllowlist,
          )
          .timeout(_kApprovalTimeout);
      if (session.disposed) return;
      session.markApprovalResolved(entry.runId, callId);
      final refused = decision == 'deny' || decision == 'stop';
      recordToolActivity(entry.withStatus(refused ? 'failed' : 'running'));
      if (saveAllowlist) await reloadShellPrefixAllowlist(this);
    } on TimeoutException {
      fail(StateError('diag.daemon.unavailable'), threadId: entry.threadId);
    } catch (e) {
      fail(e, threadId: entry.threadId);
    }
  }

  // --- Next Request Inspector & Draft Reply ---

  EngineInspectedRequest? get inspectedRequest => threadStore.inspectedRequest;

  String? get inspectedRequestError => threadStore.inspectedRequestError;

  Future<void> _loadInspectedRequest(String threadId) async {
    try {
      final req = await gateway.inspectNextRequest(
        threadId: threadId,
        draft: '',
      );
      if (session.disposed || threadStore.activeThread?.id != threadId) return;
      threadStore.inspectedRequest = req;
      threadStore.inspectedRequestError = null;
    } catch (e) {
      if (session.disposed || threadStore.activeThread?.id != threadId) return;
      threadStore.inspectedRequest = null;
      threadStore.inspectedRequestError = FolioControllerBase.extractDiagKey(e);
    }
  }

  Future<void> refreshPromptInspector() async {
    final active = threadStore.activeThread;
    if (active == null) return;
    await guardVoid(() async {
      await _loadInspectedRequest(active.id);
      notify(StoreMask.thread);
    });
  }

  /// Text Draft my reply wrote for the composer to add; a new epoch per draft.
  ({int epoch, String text})? get draftInsert => threadStore.draftInsert;
}
