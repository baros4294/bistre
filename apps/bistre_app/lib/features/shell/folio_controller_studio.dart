part of 'folio_controller.dart';

/// Pasted text longer than this many characters joins the message as a text file.
const int kPasteAsFileChars = 8000;

/// Image MIME types accepted from Android soft keyboards (`InputConnection.commitContent`).
const List<String> kComposerInsertedImageMimeTypes = <String>[
  'image/png',
  'image/jpeg',
  'image/jpg',
  'image/webp',
  'image/gif',
];

String? _imageExtensionForMimeOrBytes(String mimeType, Uint8List bytes) {
  switch (mimeType.trim().toLowerCase()) {
    case 'image/png':
      return 'png';
    case 'image/jpeg':
    case 'image/jpg':
      return 'jpg';
    case 'image/webp':
      return 'webp';
    case 'image/gif':
      return 'gif';
  }
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return 'png';
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38 &&
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61) {
    return 'gif';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'jpg';
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'webp';
  }
  return null;
}

/// Studio, memory, skills, and automation actions of [FolioController].
extension FolioStudioActions on FolioController {
  // --- Session Tree, Multimodal Attachments & Provider QoL ---

  bool get sessionTreeOpen => _sessionTreeOpen;

  bool get sessionTreePromptsOnly => _sessionTreePromptsOnly;

  List<ComposerAttachment> get attachments => _attachments;

  List<EngineNode> get allThreadNodes => _nodes;

  void openSessionTree({bool onlyUserPrompts = false}) {
    // The tree shows the whole chat.
    unawaited(loadAllEarlierNodes());
    _sessionTreeOpen = true;
    _sessionTreePromptsOnly = onlyUserPrompts;
    _commandPaletteOpen = false;
    _notify();
  }

  void closeSessionTree() {
    if (!_sessionTreeOpen) return;
    _sessionTreeOpen = false;
    _notify();
  }

  /// Selects every ancestor branch index needed so `targetNodeId` appears on the active visible branch.
  void focusBranchNode(String targetNodeId) {
    final byId = <String, EngineNode>{for (final n in _nodes) n.id: n};
    final grouped = _childrenByParent;
    var cursor = byId[targetNodeId];
    var guard = 0;
    while (cursor != null && guard < _nodes.length + 1) {
      guard++;
      final parentKey = _parentKeyOf(cursor);
      final siblings = grouped[parentKey];
      if (siblings != null) {
        final idx = siblings.indexWhere((s) => s.id == cursor!.id);
        if (idx >= 0) {
          _selectedChildIndex[parentKey] = idx;
          _branchSelectionVersion++;
        }
      }
      cursor = cursor.parentId != null ? byId[cursor.parentId!] : null;
    }
    _notify();
  }

  /// Attaches a file to the composer, enforcing a max of 4 image attachments per recall window.
  void addAttachment(ComposerAttachment item) {
    final currentImages = _attachments.where((a) => a.isImage).length;
    if (item.isImage && currentImages >= 4) {
      final oldestImageIdx = _attachments.indexWhere((a) => a.isImage);
      final trimmed = List<ComposerAttachment>.of(_attachments);
      if (oldestImageIdx >= 0) trimmed.removeAt(oldestImageIdx);
      trimmed.add(item);
      _attachments = trimmed;
    } else {
      _attachments = <ComposerAttachment>[..._attachments, item];
    }
    _notify();
  }

  void removeAttachment(String id) {
    _attachments = _attachments
        .where((a) => a.id != id)
        .toList(growable: false);
    _notify();
  }

  void attachInlineFileComment(String filePath, String lineRange) {
    final ref = '@$filePath:$lineRange';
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
    final path = await BistreDesktopHost.pickLocalFile(
      title: title,
      filterLabel: filterLabel,
      filterSpec:
          '*.png;*.jpg;*.jpeg;*.webp;*.gif;*.pdf;*.docx;*.doc;*.dotx;*.odt;'
          '*.xlsx;*.xls;*.ods;*.pptx;*.ppt;*.odp;*.mp3;*.wav;*.ogg;*.m4a;*.aac;'
          '*.flac;*.mp4;*.webm;*.mov;*.txt;*.md;*.csv;*.tsv;*.json;*.xml;*.yaml;'
          '*.yml;*.rs;*.dart;*.py;*.js;*.ts',
    );
    if (path == null || path.trim().isEmpty) return;
    attachLocalFile(path);
  }

  /// Ctrl+V in the composer. Returns the text to type, or null when the clipboard became
  /// attachments: copied files or a picture (Windows), or text longer than
  /// [kPasteAsFileChars] as a `.txt` file named [textFileName].
  Future<String?> takeComposerPaste({
    required String textFileName,
    required String imageFileName,
  }) async {
    try {
      // Copied files or a picture are read first; when that read fails (no `wl-paste`
      // or `xclip` on Linux, a host error), plain text still pastes.
      ({List<String> files, Uint8List? png})? copied;
      try {
        copied = await BistreDesktopHost.clipboardAttachments();
      } catch (e) {
        _noteNonFatal('clipboard_attachments', e);
      }
      if (copied != null && copied.files.isNotEmpty) {
        copied.files.forEach(attachLocalFile);
        return null;
      }
      final png = copied?.png;
      if (png != null) {
        attachLocalFile(await _writePastedFile('$imageFileName.png', png));
        return null;
      }
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      if (text.length <= kPasteAsFileChars) return text;
      attachLocalFile(
        await _writePastedFile('$textFileName.txt', utf8.encode(text)),
      );
      return null;
    } catch (e) {
      _fail(e);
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
    if (bytes == null || bytes.isEmpty) {
      _noteNonFatal('keyboard_insert_empty', mimeType);
      return false;
    }
    if (bytes.length > kMaxPastedImageBytes) {
      _noteNonFatal('keyboard_insert_too_large', bytes.length);
      return false;
    }
    final ext = _imageExtensionForMimeOrBytes(mimeType, bytes);
    if (ext == null) {
      _noteNonFatal('keyboard_insert_unsupported_mime', mimeType);
      return false;
    }
    try {
      attachLocalFile(await _writePastedFile('$imageFileName.$ext', bytes));
      return true;
    } catch (e) {
      _fail(e);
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
  void attachLocalFile(String path) {
    final clean = path.trim();
    if (clean.isEmpty) return;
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
    int size = 0;
    try {
      size = File(clean).lengthSync();
    } catch (e) {
      _noteNonFatal('attachment_size', e);
    }
    addAttachment(
      ComposerAttachment(
        id: 'att_${DateTime.now().millisecondsSinceEpoch}_${++_attachmentSeq}',
        name: name,
        mimeType: mime,
        path: clean,
        sizeBytes: size,
        isImage: isImg,
      ),
    );
  }

  Future<(String, String)> loadProviderOverrides(String providerId) async {
    try {
      final raw = await _gateway.getKvMeta('provider.overrides:$providerId');
      if (raw == null || raw.trim().isEmpty) return ('', '');
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) {
        return (
          decoded['headers_json'] as String? ?? '',
          decoded['body_json'] as String? ?? '',
        );
      }
    } catch (e) {
      _noteNonFatal('provider_overrides_load', e);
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
      await _gateway.saveProviderOverrides(
        providerId: providerId,
        headersJson: headersJson,
        bodyJson: bodyJson,
      );
      showToast(L10nKey.toastSettingsSaved);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  // --- Memory, Progressive Skills & Scheduled Automations ---

  List<EngineMemoryEntry> get memoryEntries => _memoryEntries;

  List<EngineSkillIndex> get discoveredSkills => _discoveredSkills;

  List<EngineCronJob> get cronJobs => _cronJobs;

  Future<void> refreshMemorySkillsAndCron() async {
    try {
      _memoryEntries = await _gateway.listMemoryEntries();
      _cronJobs = await _gateway.listCronJobs();
      if (_workspaceRootPath.isNotEmpty) {
        _discoveredSkills = await _gateway.discoverWorkspaceSkills(
          _workspaceRootPath,
        );
      } else {
        _discoveredSkills = const <EngineSkillIndex>[];
      }
      _notify();
    } catch (e) {
      _noteNonFatal('memory_cron_skills_refresh', e);
    }
  }

  Future<void> addMemoryEntry({
    required String content,
    String scope = 'global',
  }) async {
    final clean = content.trim();
    if (clean.isEmpty) return;
    try {
      await _gateway.upsertMemoryEntry(
        scope: scope,
        scopeId: 'default',
        key: 'note_${DateTime.now().millisecondsSinceEpoch}',
        content: clean,
      );
      _memoryEntries = await _gateway.listMemoryEntries();
      showToast(L10nKey.toastSettingsSaved);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> toggleMemoryPinned(EngineMemoryEntry entry) async {
    try {
      await _gateway.upsertMemoryEntry(
        id: entry.id,
        scope: entry.scope,
        scopeId: entry.scopeId,
        key: entry.key,
        content: entry.content,
        pinned: !entry.pinned,
      );
      _memoryEntries = await _gateway.listMemoryEntries();
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> deleteMemoryEntry(String entryId) async {
    try {
      await _gateway.deleteMemoryEntry(entryId);
      _memoryEntries = await _gateway.listMemoryEntries();
      showToast(L10nKey.toastDeleted);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  Future<String> loadSkillBody(String skillPath) async {
    if (_workspaceRootPath.isEmpty) return '';
    try {
      return await _gateway.loadSkillBody(_workspaceRootPath, skillPath);
    } catch (e) {
      _noteNonFatal('skill_body', e);
      return '';
    }
  }

  Future<void> createCronJob({
    required String name,
    required String scheduleExpr,
    required String prompt,
  }) async {
    try {
      await _gateway.upsertCronJob(
        EngineCronJob(
          name: name.trim(),
          scheduleExpr: scheduleExpr.trim(),
          prompt: prompt.trim(),
          assistantId: activeAssistantId,
          unattendedPolicy: _settings.unattendedPolicy,
          // Sandbox auto approves only inside the run's own worktree, so its jobs get one.
          useWorktree: _settings.unattendedPolicy == 'sandbox_worktree_auto',
        ),
      );
      _cronJobs = await _gateway.listCronJobs();
      showToast(L10nKey.toastSettingsSaved);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> toggleCronJobEnabled(EngineCronJob job, bool enabled) async {
    try {
      await _gateway.upsertCronJob(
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
      _cronJobs = await _gateway.listCronJobs();
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  Future<void> deleteCronJob(String jobId) async {
    try {
      await _gateway.deleteCronJob(jobId);
      _cronJobs = await _gateway.listCronJobs();
      showToast(L10nKey.toastDeleted);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  void recordToolActivity(ToolActivityEntry entry) =>
      _recordToolActivityFor(entry);

  /// Answers the paused call [callId] with `approve_once`, `approve_for_thread`, `deny`, or
  /// `stop`, addressed to the exact chat and run that asked (never the active chat).
  Future<void> respondToolApproval(String callId, String decision) async {
    final rows = toolActivities;
    final idx = rows.indexWhere((e) => e.id == callId);
    if (idx < 0) return;
    final entry = rows[idx];
    if (entry.threadId.isEmpty || entry.runId.isEmpty) return;
    try {
      await _gateway.respondToolApproval(
        threadId: entry.threadId,
        runId: entry.runId,
        callId: callId,
        decision: decision,
      );
      final refused = decision == 'deny' || decision == 'stop';
      recordToolActivity(entry.withStatus(refused ? 'failed' : 'running'));
    } catch (e) {
      _fail(e);
    }
  }

  // --- Next Request Inspector & Draft Reply ---

  EngineInspectedRequest? get inspectedRequest => _inspectedRequest;

  String? get inspectedRequestError => _inspectedRequestError;

  Future<void> _loadInspectedRequest(String threadId) async {
    try {
      final req = await _gateway.inspectNextRequest(
        threadId: threadId,
        draft: '',
      );
      if (_disposed || _activeThread?.id != threadId) return;
      _inspectedRequest = req;
      _inspectedRequestError = null;
    } catch (e) {
      if (_disposed || _activeThread?.id != threadId) return;
      _inspectedRequest = null;
      _inspectedRequestError = FolioController.extractDiagnosticKey(e);
    }
  }

  Future<void> refreshPromptInspector() async {
    final active = _activeThread;
    if (active == null) return;
    try {
      await _loadInspectedRequest(active.id);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  /// Text Draft my reply wrote for the composer to add; a new epoch per draft.
  ({int epoch, String text})? get draftInsert => _draftInsert;

  /// Drafts the user's next message and hands it to the composer.
  Future<void> draftReplyIntoComposer() async {
    final threadId = _activeThread?.id;
    final text = await draftNextMessage('');
    if (text == null || text.isEmpty || _activeThread?.id != threadId) return;
    _draftInsert = (epoch: (_draftInsert?.epoch ?? 0) + 1, text: text);
    _notify();
  }
}
