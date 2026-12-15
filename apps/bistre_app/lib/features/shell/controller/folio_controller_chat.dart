part of 'folio_controller.dart';

/// The open chat's left-out messages and goal, and the side question shown beside it.
class _ChatActionState {
  static const int maxUiLogEntries = 128;

  Set<String> excluded = const <String>{};
  EngineThreadGoal? goal;
  bool? threadPersistentOverride;

  /// The side question asked last, its answer (null while it is answered), and whether it
  /// is still being answered.
  String sideQuestion = '';
  String? sideAnswer;
  bool sideBusy = false;

  /// Thread ids whose title is currently being generated.
  final Set<String> generatingTitleThreads = <String>{};

  /// Bounded in-memory UI diagnostic log lines (redacted, oldest first).
  final List<String> uiLogEntries = <String>[];

  /// Raw `detail_code` from the last `DiagnosticRaisedEvent` (e.g. `heal_drop_reasoning`).
  String? lastDiagnosticDetail;

  /// Active and recent background shell tasks for the open chat / workspace.
  List<EngineBackgroundTask> backgroundTasks = const <EngineBackgroundTask>[];

  /// Whether floating dictation is paused between utterances.
  bool dictationPaused = false;

  /// Monotonic generation token so a late cancelled dictation never clobbers a newer one.
  int dictationSeq = 0;

  /// Active Windows `waveIn` fallback capture completer (`true` = transcribe, `false` = discard).
  Completer<bool>? dictationFallbackCompleter;

  /// True when Live Voice falls back to hands-free turn loop on non-realtime dialects.
  bool liveVoiceHandsFree = false;

  /// Opt-in Android quiet foreground service keeping the app ready in background (zero wake locks).
  bool androidKeepReadyInBackground = false;

  /// Live universal AOSP power/restriction state reported by `MainActivity`.
  AndroidPowerState androidPowerState = const AndroidPowerState();

  /// Live Android Termux availability and `RUN_COMMAND` permission status.
  AndroidTermuxStatus androidTermuxStatus = const AndroidTermuxStatus();

  /// Live Android AccessibilityService status for Phone use.
  AndroidAccessibilityStatus androidAccessibilityStatus =
      const AndroidAccessibilityStatus();
}

/// Chat actions beside the runs: leaving messages out of the context, a reply edited as a
/// new version, side questions, summary and resume, the chat goal, and raw requests.
extension FolioChatActions on FolioController {
  /// Whether [nodeId] is left out of the chat's context.
  bool isExcluded(String nodeId) => _chatState.excluded.contains(nodeId);

  /// The open chat's goal, or null.
  EngineThreadGoal? get threadGoal => _chatState.goal;

  String? get lastDiagnosticDetail => _chatState.lastDiagnosticDetail;
  List<EngineBackgroundTask> get backgroundTasks => _chatState.backgroundTasks;
  bool get dictationPaused => _chatState.dictationPaused;
  bool get liveVoiceHandsFree => _chatState.liveVoiceHandsFree;
  bool get androidKeepReadyInBackground =>
      _chatState.androidKeepReadyInBackground;
  AndroidPowerState get androidPowerState => _chatState.androidPowerState;
  AndroidTermuxStatus get androidTermuxStatus => _chatState.androidTermuxStatus;
  AndroidAccessibilityStatus get androidAccessibilityStatus =>
      _chatState.androidAccessibilityStatus;

  /// Effective Persistent Mode for the active chat (per-chat override or global setting).
  bool get isPersistentMode =>
      _chatState.threadPersistentOverride ?? _settings.persistentMode;

  /// Toggles Persistent Mode for the open chat (`kv_meta['thread_persistent:<id>']`).
  Future<void> setThreadPersistentMode(bool enabled) async {
    final threadId = _activeThread?.id;
    if (threadId == null) return;
    _chatState.threadPersistentOverride = enabled;
    _notify();
    try {
      await _gateway.setKvMeta(
        'thread_persistent:$threadId',
        enabled ? '1' : '0',
      );
    } catch (e) {
      _fail(e);
    }
  }

  /// Saves the global default Persistent Mode setting for new chats.
  Future<void> setDefaultPersistentMode(bool enabled) async {
    await updateSettings(_settings.copyWith(persistentMode: enabled));
  }

  static const String _kAndroidKeepReadyKvKey =
      'android.keep_ready_in_background';

  Future<void> setAndroidKeepReadyInBackground(bool enabled) async {
    _chatState.androidKeepReadyInBackground = enabled;
    try {
      await _gateway.setKvMeta(_kAndroidKeepReadyKvKey, enabled ? '1' : '0');
    } catch (e) {
      _noteNonFatal('android_keep_ready_save', e);
    }
    if (enabled &&
        BistrePowerGuardHost.isAndroid &&
        !_chatState.androidPowerState.notificationsEnabled) {
      await requestAndroidNotificationPermission();
    }
    await _syncAndroidService();
    _notify();
  }

  Future<void> refreshAndroidHostStates() async {
    if (!BistrePowerGuardHost.isAndroid) return;
    final (power, termux, a11y) = await (
      BistrePowerGuardHost.getAndroidPowerState(),
      BistrePowerGuardHost.getTermuxStatus(),
      BistrePowerGuardHost.getAccessibilityStatus(),
    ).wait;
    if (_disposed) return;
    _chatState
      ..androidPowerState = power
      ..androidTermuxStatus = termux
      ..androidAccessibilityStatus = a11y;
    try {
      _powerStatus = await _gateway.setAndroidPowerState(
        fgsActive: power.fgsActive,
        batteryUnrestricted: power.batteryUnrestricted,
      );
    } catch (e) {
      _noteNonFatal('android_power_sync', e);
    }
    _notify();
  }

  Future<void> requestAndroidNotificationPermission() async {
    final state = await BistrePowerGuardHost.requestNotificationPermission();
    if (_disposed) return;
    _chatState.androidPowerState = state;
    try {
      _powerStatus = await _gateway.setAndroidPowerState(
        fgsActive: state.fgsActive,
        batteryUnrestricted: state.batteryUnrestricted,
      );
    } catch (e) {
      _noteNonFatal('android_notif_perm', e);
    }
    _notify();
  }

  Future<AndroidTermuxPermissionResult> requestAndroidTermuxPermission() async {
    final res = await BistrePowerGuardHost.requestTermuxPermission();
    if (!_disposed) {
      _chatState.androidTermuxStatus = res.termuxStatus;
      _notify();
    }
    return res;
  }

  void insertDraftText(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final nextEpoch = (_draftInsert?.epoch ?? 0) + 1;
    _draftInsert = (epoch: nextEpoch, text: clean);
    _notify();
  }

  Future<void> refreshBackgroundTasks() async {
    try {
      final tasks = await _gateway.listBackgroundTasks(
        threadId: _activeThread?.id,
      );
      if (_disposed) return;
      _chatState.backgroundTasks = tasks;
      _notify();
    } catch (e) {
      _noteNonFatal('background_tasks', e);
    }
  }

  Future<void> killBackgroundTask(String taskId) async {
    try {
      await _gateway.killBackgroundTask(taskId);
      await refreshBackgroundTasks();
    } catch (e) {
      _fail(e);
    }
  }

  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String taskId) async {
    try {
      return await _gateway.getBackgroundTaskOutput(taskId);
    } catch (e) {
      _noteNonFatal('background_task_output', e);
      return null;
    }
  }

  String get sideQuestion => _chatState.sideQuestion;
  String? get sideAnswer => _chatState.sideAnswer;

  /// Reloads the open chat's left-out messages and goal.
  Future<void> refreshChatActionState() async {
    final threadId = _activeThread?.id;
    if (threadId == null) return;
    try {
      final (excluded, goal, persistentRaw) = await (
        _gateway.listExcludedNodes(threadId),
        _gateway.getThreadGoal(threadId),
        _gateway.getKvMeta('thread_persistent:$threadId'),
      ).wait;
      if (_disposed || _activeThread?.id != threadId) return;
      final trimmed = persistentRaw?.trim();
      final persistentOverride = switch (trimmed) {
        '1' || 'true' => true,
        '0' || 'false' => false,
        _ => null,
      };
      _chatState
        ..excluded = excluded.toSet()
        ..goal = goal
        ..threadPersistentOverride = persistentOverride;
      _notify();
    } catch (e) {
      _noteNonFatal('chat_action_state', e);
    }
  }

  /// Leaves [nodeId] out of the chat's context, or brings it back.
  Future<void> toggleNodeExcluded(String nodeId) async {
    final threadId = _activeThread?.id;
    if (threadId == null) return;
    final leaveOut = !isExcluded(nodeId);
    try {
      final ids = await _gateway.setNodeExcluded(
        threadId: threadId,
        nodeId: nodeId,
        excluded: leaveOut,
      );
      if (_activeThread?.id != threadId) return;
      _chatState.excluded = ids.toSet();
      showToast(leaveOut ? L10nKey.toastLeftOut : L10nKey.toastBroughtBack);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  /// Saves [content] as a new version of the reply [nodeId] and shows it. Returns whether it
  /// was saved.
  Future<bool> editReplyAsNewVersion(String nodeId, String content) async {
    final active = _activeThread;
    if (active == null || content.trim().isEmpty) return false;
    try {
      final node = await _gateway.editReply(
        threadId: active.id,
        nodeId: nodeId,
        content: content,
      );
      await _reloadActiveNodes(active.id);
      final loaded = _nodes.where((n) => n.id == node.id).firstOrNull;
      if (loaded != null) {
        selectSiblingNodeById(_parentKeyOf(loaded), loaded.id);
      }
      showToast(L10nKey.toastVersionSaved);
      _notify();
      return true;
    } catch (e) {
      _fail(e);
      return false;
    }
  }

  /// `/btw`: answers [question] about the open chat beside it; nothing joins the chat.
  Future<void> askSideQuestion(String question) async {
    final threadId = _activeThread?.id;
    final q = question.trim();
    if (threadId == null || q.isEmpty || _chatState.sideBusy) return;
    _chatState
      ..sideQuestion = q
      ..sideAnswer = null
      ..sideBusy = true;
    _notify();
    try {
      final answer = await _gateway.askSideQuestion(
        threadId: threadId,
        question: q,
      );
      if (_activeThread?.id == threadId) _chatState.sideAnswer = answer;
    } catch (e) {
      _lastDiagnosticKey = FolioController.extractDiagnosticKey(e);
      _chatState.sideQuestion = '';
    } finally {
      _chatState.sideBusy = false;
      _notify();
    }
  }

  /// Closes the side question.
  void dismissSideQuestion() {
    _chatState
      ..sideQuestion = ''
      ..sideAnswer = null;
    _notify();
  }

  /// `/summarize`: opens a new chat that starts from a summary of this one.
  Future<void> summarizeIntoNewChat() async {
    final active = _activeThread;
    if (active == null || visibleBranchNodes.isEmpty) return;
    showToast(L10nKey.toastSummarizing);
    try {
      final fresh = await _gateway.summarizeIntoNewChat(active.id);
      _threads = _withoutPendingDeletes(await _gateway.listThreads());
      await _activateThread(fresh);
      showToast(L10nKey.toastResumedFromSummary, tone: ToastTone.ok);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  /// `/goal`: sets a new goal for the open chat; blank [objective] clears it.
  /// When [maxChecks] is supplied, prefixes `--checks N ` so Rust stores the check cap cleanly.
  Future<void> setThreadGoal(String objective, {int? maxChecks}) async {
    final threadId = _activeThread?.id;
    if (threadId == null) return;
    final clean = objective.trim();
    final encoded = (clean.isNotEmpty && maxChecks != null)
        ? '--checks ${maxChecks.clamp(1, 10)} $clean'
        : clean;
    try {
      final goal = await _gateway.setThreadGoal(
        threadId: threadId,
        objective: encoded,
      );
      if (_activeThread?.id != threadId) return;
      _chatState.goal = goal;
      showToast(goal == null ? L10nKey.toastGoalCleared : L10nKey.toastGoalSet);
      _notify();
    } catch (e) {
      _fail(e);
    }
  }

  /// The raw request and response of [node] while core keeps them, else null.
  Future<EngineRawExchange?> rawExchangeFor(EngineNode node) async {
    final requestId = node.usageMeta?.requestId ?? '';
    if (requestId.isEmpty) return null;
    try {
      return await _gateway.rawExchange(requestId);
    } catch (e) {
      _noteNonFatal('raw_exchange', e);
      return null;
    }
  }

  /// Whether a title regeneration request is currently running for [threadId].
  bool isGeneratingTitle(String threadId) =>
      _chatState.generatingTitleThreads.contains(threadId);

  /// Appends one secret-redacted UI diagnostic line to the in-memory ring buffer.
  void _recordUiLog(String level, String category, String message) {
    final now = _clock().toUtc();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final ms = now.millisecond.toString().padLeft(3, '0');
    final clean = CrashRecorder.redactSecrets(message)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (clean.isEmpty) return;
    final capped = clean.length > 512 ? '${clean.substring(0, 512)}...' : clean;
    final entries = _chatState.uiLogEntries;
    if (entries.length >= _ChatActionState.maxUiLogEntries) {
      entries.removeAt(0);
    }
    entries.add('$hh:$mm:$ss.$ms [ui] [$level] $category: $capped');
  }

  /// Builds a redacted, copyable plain-text debug report combining environment info, core
  /// operational logs, and UI diagnostic logs (never API keys or chat prose).
  Future<String> buildDebugLogReport() async {
    String coreLog = '';
    try {
      coreLog = await _gateway.getDiagnosticLog();
    } catch (e) {
      coreLog =
          '[core log unavailable: ${FolioController.extractDiagnosticKey(e)}]';
    }
    final prov = activeProvider;
    final buf = StringBuffer()
      ..writeln('Bistre app log (secrets and chat messages omitted)')
      ..writeln(
        'version=${_health?.coreVersion ?? 'unknown'} '
        'os=${Platform.operatingSystem} '
        'schema=${_storageStats?.schemaVersion ?? 0} '
        'wal=${_storageStats?.walModeActive ?? false} '
        'daemon=${_powerStatus.daemonConnected}',
      )
      ..writeln(
        'provider_dialect=${prov?.dialect ?? 'none'} '
        'model=${activeModelId.isEmpty ? 'none' : activeModelId} '
        'trust=${_settings.trustPreset} '
        'mode=${activeThread?.mode ?? 'none'}',
      );
    if (coreLog.trim().isNotEmpty) {
      buf
        ..writeln()
        ..writeln('--- core ---')
        ..writeln(coreLog.trim());
    }
    if (_chatState.uiLogEntries.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('--- ui ---')
        ..writeln(_chatState.uiLogEntries.join('\n'));
    }
    return CrashRecorder.redactSecrets(buf.toString().trim());
  }

  /// Copies the redacted debug log report to the system clipboard.
  Future<void> copyDebugLog() async {
    final report = await buildDebugLogReport();
    await copyText(report);
  }

  /// Clears both the core and UI in-memory diagnostic logs.
  Future<void> clearDebugLog() async {
    _chatState.uiLogEntries.clear();
    try {
      await _gateway.clearDiagnosticLog();
    } catch (e) {
      _noteNonFatal('clear_debug_log', e);
    }
    _notify();
  }
}
