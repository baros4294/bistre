import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller.dart';
import 'stores/thread_workspace_helpers.dart';

/// Manages memory entries, progressive skill discovery/toggles, and scheduled
/// cron jobs.
class MemoryCronController {
  MemoryCronController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  List<EngineMemoryEntry> get memoryEntries => _cat.memoryEntries;
  List<EngineSkillIndex> get discoveredSkills => _cat.discoveredSkills;
  List<EngineSkillStateEntry> get skillsState => _cat.skillsState;
  List<EngineCronJob> get cronJobs => _cat.cronJobs;

  Future<void> refreshMemorySkillsAndCron() => refreshAgentWorkspace(_folio);

  Future<void> refreshDiscoveredSkills() =>
      _folio.nonFatalVoid('skills_discover', () async {
        final tid = _ts.activeThread?.id;
        final skills = await _gw.discoverSkills(threadId: tid);
        if (_ses.disposed || _ts.activeThread?.id != tid) return;
        _cat.discoveredSkills = skills;
        _folio.notify(StoreMask.catalogComposer);
      });

  Future<void> setSkillEnabled({
    required String slug,
    required bool enabled,
    String? threadId,
  }) => runSetSkillEnabled(
    _folio,
    slug: slug,
    enabled: enabled,
    threadId: threadId,
  );

  Future<String> loadSkillBody(String skillPath, {String? threadId}) async {
    final clean = skillPath.trim();
    if (clean.isEmpty) return '';
    final tid = threadId ?? _ts.activeThread?.id;
    try {
      return await _gw.loadSkillBody(clean, threadId: tid);
    } catch (e) {
      _folio.fail(e, threadId: _prefs.settingsOpen ? null : tid);
      return '';
    }
  }

  Future<bool> _upsertMem(
    String scope,
    String scopeId,
    String key,
    String content, {
    String? id,
    bool pinned = false,
    L10nKey? toast,
  }) => _folio.guardBool(() async {
    await _gw.upsertMemoryEntry(
      id: id,
      scope: scope,
      scopeId: scopeId,
      key: key,
      content: content,
      pinned: pinned,
    );
    _cat.memoryEntries = await _gw.listMemoryEntries();
    if (toast != null) _folio.showToast(toast);
    _folio.invalidateContextUsage();
    _folio.notify(StoreMask.catalog);
  });

  Future<bool> addMemoryEntry({
    required String content,
    String scope = 'global',
    String scopeId = 'default',
  }) async {
    final c = content.trim();
    if (c.isEmpty) return false;
    return _upsertMem(
      scope,
      scopeId,
      'note_${DateTime.now().millisecondsSinceEpoch}',
      c,
      toast: L10nKey.toastSettingsSaved,
    );
  }

  Future<void> updateMemoryEntry(EngineMemoryEntry e, String content) async {
    final c = content.trim();
    if (c.isEmpty || c == e.content) return;
    await _upsertMem(
      e.scope,
      e.scopeId,
      e.key,
      c,
      id: e.id,
      pinned: e.pinned,
      toast: L10nKey.toastSettingsSaved,
    );
  }

  Future<void> toggleMemoryPinned(EngineMemoryEntry e) => _upsertMem(
    e.scope,
    e.scopeId,
    e.key,
    e.content,
    id: e.id,
    pinned: !e.pinned,
  );

  Future<void> deleteMemoryEntry(String id) => _folio.guardVoid(() async {
    await _gw.deleteMemoryEntry(id);
    _cat.memoryEntries = await _gw.listMemoryEntries();
    _folio.showToast(L10nKey.toastDeleted);
    _folio.invalidateContextUsage();
    _folio.notify(StoreMask.catalog);
  });

  Future<bool> _upsertCron(EngineCronJob job, {L10nKey? toast}) =>
      _folio.guardBool(() async {
        await _gw.upsertCronJob(job);
        _cat.cronJobs = await _gw.listCronJobs();
        if (toast != null) _folio.showToast(toast);
        _folio.invalidateContextUsage();
        _folio.notify(StoreMask.catalog);
      });

  Future<bool> createCronJob({
    required String name,
    required String scheduleExpr,
    required String prompt,
    String workspaceId = 'default',
  }) => _upsertCron(
    EngineCronJob(
      name: name.trim(),
      workspaceId: workspaceId,
      scheduleExpr: scheduleExpr.trim(),
      prompt: prompt.trim(),
      assistantId: _folio.activeAssistantId,
      unattendedPolicy: _prefs.settings.unattendedPolicy,
      useWorktree: _prefs.settings.unattendedPolicy == 'sandbox_worktree_auto',
    ),
    toast: L10nKey.toastSettingsSaved,
  );

  Future<bool> toggleCronJobEnabled(EngineCronJob job, bool enabled) =>
      _upsertCron(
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

  Future<bool> updateCronJob(
    EngineCronJob existing, {
    required String name,
    required String scheduleExpr,
    required String prompt,
  }) => _upsertCron(
    EngineCronJob(
      id: existing.id,
      name: name.trim(),
      workspaceId: existing.workspaceId,
      assistantId: existing.assistantId,
      scheduleExpr: scheduleExpr.trim(),
      prompt: prompt.trim(),
      mode: existing.mode,
      unattendedPolicy: existing.unattendedPolicy,
      useWorktree: existing.useWorktree,
      enabled: existing.enabled,
      nextRunMs: existing.nextRunMs,
      lastRunId: existing.lastRunId,
      lastStatus: existing.lastStatus,
    ),
    toast: L10nKey.toastSettingsSaved,
  );

  Future<bool> runCronJobNow(EngineCronJob job) => _folio.guardBool(() async {
    await _gw.startScheduledRun(job);
    _cat.cronJobs = await _gw.listCronJobs();
    _folio.notify(StoreMask.catalog);
  });

  Future<void> deleteCronJob(String jobId) => _folio.guardVoid(() async {
    await _gw.deleteCronJob(jobId);
    _cat.cronJobs = await _gw.listCronJobs();
    _folio.showToast(L10nKey.toastDeleted);
    _folio.invalidateContextUsage();
    _folio.notify(StoreMask.catalog);
  });
}
