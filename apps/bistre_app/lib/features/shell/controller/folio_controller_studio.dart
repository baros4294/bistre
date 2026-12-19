import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';

mixin FolioStudioMixin on FolioControllerBase {
  // --- Session Tree, Multimodal Attachments & Provider QoL ---

  bool get sessionTreeOpen => prefs.sessionTreeOpen;

  bool get sessionTreePromptsOnly => prefs.sessionTreePromptsOnly;

  List<ComposerAttachment> get attachments =>
      media.attachmentsFor(threadStore.activeThread?.id);

  List<EngineNode> get allThreadNodes => threadStore.nodes;

  void openSessionTree({bool onlyUserPrompts = false}) {
    // Load lightweight tree outline (`A-076`) instead of paging full message bodies into RAM.
    unawaited(refreshTreeOutline());
    prefs.sessionTreeOpen = true;
    prefs.sessionTreePromptsOnly = onlyUserPrompts;
    prefs.commandPaletteOpen = false;
    notify();
  }

  void closeSessionTree() {
    if (!prefs.sessionTreeOpen) return;
    prefs.sessionTreeOpen = false;
    notify();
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
    notify();
  }

  /// Attaches a file to the target thread's composer, capping images at 4 (`A-095`).
  void addAttachment(ComposerAttachment item, {String? threadId}) {
    final tid = threadId ?? threadStore.activeThread?.id;
    media.addAttachmentFor(tid, item, maxAttachments: 12, maxImages: 4);
    notify();
  }

  void removeAttachment(String id, {String? threadId}) {
    final tid = threadId ?? threadStore.activeThread?.id;
    media.removeAttachmentFor(tid, id);
    notify();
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
      filterSpec:
          '*.png;*.jpg;*.jpeg;*.webp;*.gif;*.pdf;*.docx;*.doc;*.dotx;*.odt;'
          '*.xlsx;*.xls;*.ods;*.pptx;*.ppt;*.odp;*.mp3;*.wav;*.ogg;*.m4a;*.aac;'
          '*.flac;*.mp4;*.webm;*.mov;*.txt;*.md;*.csv;*.tsv;*.json;*.xml;*.yaml;'
          '*.yml;*.rs;*.dart;*.py;*.js;*.ts',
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
  }) async {
    final targetThreadId = threadStore.activeThread?.id;
    try {
      // Copied files or a picture are read first; when that read fails (no `wl-paste`
      // or `xclip` on Linux, a host error), plain text still pastes.
      ({List<String> files, Uint8List? png})? copied;
      try {
        copied = await BistreDesktopHost.clipboardAttachments();
      } catch (e) {
        noteNonFatal('clipboard_attachments', e);
      }
      if (session.disposed) return null;
      if (copied != null && copied.files.isNotEmpty) {
        for (final f in copied.files) {
          attachLocalFile(f, threadId: targetThreadId);
        }
        return null;
      }
      final png = copied?.png;
      if (png != null) {
        final written = await _writePastedFile('$imageFileName.png', png);
        if (!session.disposed)
          attachLocalFile(written, threadId: targetThreadId);
        return null;
      }
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      if (session.disposed) return null;
      if (text.length <= kPasteAsFileChars) return text;
      final written = await _writePastedFile(
        '$textFileName.txt',
        utf8.encode(text),
      );
      if (!session.disposed) attachLocalFile(written, threadId: targetThreadId);
      return null;
    } catch (e) {
      fail(e, threadId: targetThreadId);
      return null;
    }
  }

  /// Attaches an image or GIF delivered by the Android IME (`InputConnection.commitContent`).
  /// Fails closed on empty, oversized, or unrecognised payloads without mutating composer text.
  Future<bool> attachInsertedImage({
    required String mimeType,
    required Uint8List? bytes,
    required String imageFileName,
  }) async {
    final targetThreadId = threadStore.activeThread?.id;
    if (bytes == null || bytes.isEmpty) {
      noteNonFatal('keyboard_insert_empty', mimeType);
      return false;
    }
    if (bytes.length > kMaxPastedImageBytes) {
      noteNonFatal('keyboard_insert_too_large', bytes.length);
      return false;
    }
    final ext = kImageMimeExt[mimeType.trim().toLowerCase()];
    if (ext == null) {
      noteNonFatal('keyboard_insert_unsupported_mime', mimeType);
      return false;
    }
    try {
      final written = await _writePastedFile('$imageFileName.$ext', bytes);
      if (session.disposed) return false;
      attachLocalFile(written, threadId: targetThreadId);
      return true;
    } catch (e) {
      fail(e, threadId: targetThreadId);
      return false;
    }
  }

  /// Writes pasted bytes to a new folder in the system temp folder; the file is read and
  /// stored with the message when it is sent.
  Future<String> _writePastedFile(String name, List<int> bytes) async {
    final dir = await Directory.systemTemp.createTemp('bistre-paste-');
    final file = File('${dir.path}${Platform.pathSeparator}$name');
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  /// Adds a local file to the message being written (picked, dropped, or pasted), its kind
  /// taken from the extension.
  void attachLocalFile(String path, {String? threadId}) {
    final clean = path.trim();
    if (clean.isEmpty) return;
    final targetThreadId = threadId ?? threadStore.activeThread?.id;
    final name = clean.split(RegExp(r'[/\\]')).last;
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    final isImg =
        ext == 'png' ||
        ext == 'jpg' ||
        ext == 'jpeg' ||
        ext == 'webp' ||
        ext == 'gif';
    final mime = switch (ext) {
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      'pdf' => 'application/pdf',
      'docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'dotx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.template',
      'doc' => 'application/msword',
      'xlsx' =>
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'xls' => 'application/vnd.ms-excel',
      'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      'ppt' => 'application/vnd.ms-powerpoint',
      'odt' => 'application/vnd.oasis.opendocument.text',
      'ods' => 'application/vnd.oasis.opendocument.spreadsheet',
      'odp' => 'application/vnd.oasis.opendocument.presentation',
      'mp3' => 'audio/mpeg',
      'wav' => 'audio/wav',
      'ogg' => 'audio/ogg',
      'm4a' => 'audio/mp4',
      'aac' => 'audio/aac',
      'flac' => 'audio/flac',
      'mp4' => 'video/mp4',
      'webm' => 'video/webm',
      'mov' => 'video/quicktime',
      'csv' => 'text/csv',
      'tsv' => 'text/tab-separated-values',
      'json' => 'application/json',
      'xml' => 'application/xml',
      _ => 'text/plain',
    };
    final id =
        'att_${DateTime.now().millisecondsSinceEpoch}_${++media.attachmentSeq}';
    addAttachment(
      ComposerAttachment(
        id: id,
        name: name,
        mimeType: mime,
        path: clean,
        isImage: isImg,
      ),
      threadId: targetThreadId,
    );
    unawaited(_populateAttachmentSize(id, clean, threadId: targetThreadId));
  }

  Future<void> _populateAttachmentSize(
    String id,
    String path, {
    String? threadId,
  }) async {
    try {
      final size = await File(path).length();
      if (session.disposed) return;
      if (media.updateAttachmentSizeFor(threadId, id, size)) notify();
    } catch (e) {
      noteNonFatal('attachment_size', e);
    }
  }

  Future<(String, String)> loadProviderOverrides(String providerId) async {
    try {
      final raw = await gateway.getKvMeta('provider.overrides:$providerId');
      if (raw == null || raw.trim().isEmpty) return ('', '');
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) {
        return (
          decoded['headers_json'] as String? ?? '',
          decoded['body_json'] as String? ?? '',
        );
      }
    } catch (e) {
      noteNonFatal('provider_overrides_load', e);
    }
    return ('', '');
  }

  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) async {
    try {
      // Rust validates both fields and binds the headers to the provider's origin.
      await gateway.saveProviderOverrides(
        providerId: providerId,
        headersJson: headersJson,
        bodyJson: bodyJson,
      );
      showToast(L10nKey.toastSettingsSaved);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  // --- Memory, Progressive Skills & Scheduled Automations ---

  List<EngineMemoryEntry> get memoryEntries => catalog.memoryEntries;

  List<EngineSkillIndex> get discoveredSkills => catalog.discoveredSkills;

  List<EngineCronJob> get cronJobs => catalog.cronJobs;

  Future<void> refreshMemorySkillsAndCron() async {
    try {
      catalog.memoryEntries = await gateway.listMemoryEntries();
      catalog.cronJobs = await gateway.listCronJobs();
      if (threadStore.workspaceRootPath.isNotEmpty) {
        catalog.discoveredSkills = await gateway.discoverWorkspaceSkills(
          threadStore.workspaceRootPath,
        );
      } else {
        catalog.discoveredSkills = const <EngineSkillIndex>[];
      }
      notify();
    } catch (e) {
      noteNonFatal('memory_cron_skills_refresh', e);
    }
  }

  Future<void> addMemoryEntry({
    required String content,
    String scope = 'global',
  }) async {
    final clean = content.trim();
    if (clean.isEmpty) return;
    try {
      await gateway.upsertMemoryEntry(
        scope: scope,
        scopeId: 'default',
        key: 'note_${DateTime.now().millisecondsSinceEpoch}',
        content: clean,
      );
      catalog.memoryEntries = await gateway.listMemoryEntries();
      showToast(L10nKey.toastSettingsSaved);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> toggleMemoryPinned(EngineMemoryEntry entry) async {
    try {
      await gateway.upsertMemoryEntry(
        id: entry.id,
        scope: entry.scope,
        scopeId: entry.scopeId,
        key: entry.key,
        content: entry.content,
        pinned: !entry.pinned,
      );
      catalog.memoryEntries = await gateway.listMemoryEntries();
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> deleteMemoryEntry(String entryId) async {
    try {
      await gateway.deleteMemoryEntry(entryId);
      catalog.memoryEntries = await gateway.listMemoryEntries();
      showToast(L10nKey.toastDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<String> loadSkillBody(String skillPath) async {
    if (threadStore.workspaceRootPath.isEmpty) return '';
    try {
      return await gateway.loadSkillBody(
        threadStore.workspaceRootPath,
        skillPath,
      );
    } catch (e) {
      noteNonFatal('skill_body', e);
      return '';
    }
  }

  Future<void> createCronJob({
    required String name,
    required String scheduleExpr,
    required String prompt,
  }) async {
    try {
      await gateway.upsertCronJob(
        EngineCronJob(
          name: name.trim(),
          scheduleExpr: scheduleExpr.trim(),
          prompt: prompt.trim(),
          assistantId: activeAssistantId,
          unattendedPolicy: prefs.settings.unattendedPolicy,
          // Sandbox auto approves only inside the run's own worktree, so its jobs get one.
          useWorktree:
              prefs.settings.unattendedPolicy == 'sandbox_worktree_auto',
        ),
      );
      catalog.cronJobs = await gateway.listCronJobs();
      showToast(L10nKey.toastSettingsSaved);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> toggleCronJobEnabled(EngineCronJob job, bool enabled) async {
    try {
      await gateway.upsertCronJob(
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
      );
      catalog.cronJobs = await gateway.listCronJobs();
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> deleteCronJob(String jobId) async {
    try {
      await gateway.deleteCronJob(jobId);
      catalog.cronJobs = await gateway.listCronJobs();
      showToast(L10nKey.toastDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  void recordToolActivity(ToolActivityEntry entry) =>
      recordToolActivityFor(entry);

  /// Answers the paused call [callId] with `approve_once`, `approve_for_thread`, `deny`, or
  /// `stop`, addressed to the exact chat and run that asked (never the active chat).
  Future<void> respondToolApproval(String callId, String decision) async {
    final rows = toolActivities;
    final idx = rows.indexWhere((e) => e.id == callId);
    if (idx < 0) return;
    final entry = rows[idx];
    if (entry.threadId.isEmpty || entry.runId.isEmpty) return;
    try {
      await gateway.respondToolApproval(
        threadId: entry.threadId,
        runId: entry.runId,
        callId: callId,
        decision: decision,
      );
      if (session.disposed) return;
      session.markApprovalResolved(entry.runId, callId);
      final refused = decision == 'deny' || decision == 'stop';
      recordToolActivity(entry.withStatus(refused ? 'failed' : 'running'));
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
    try {
      await _loadInspectedRequest(active.id);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// Text Draft my reply wrote for the composer to add; a new epoch per draft.
  ({int epoch, String text})? get draftInsert => threadStore.draftInsert;
}
