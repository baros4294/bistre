import '../../../../bridge/bistre_engine.dart';
import '../../../../l10n/l10n_keys.g.dart';
import '../folio_controller_base.dart';

/// Persistent memory-entry CRUD operations for [FolioController].
mixin FolioMemoryMixin on FolioControllerBase {
  Future<void> _upsertMem(
    String scope,
    String scopeId,
    String key,
    String content, {
    String? id,
    bool pinned = false,
    L10nKey? toast,
  }) => guardVoid(() async {
    await gateway.upsertMemoryEntry(
      id: id,
      scope: scope,
      scopeId: scopeId,
      key: key,
      content: content,
      pinned: pinned,
    );
    catalog.memoryEntries = catalog.pendingDeletes.filterMemory(
      await gateway.listMemoryEntries(),
    );
    if (toast != null) showToast(toast);
    invalidateContextUsage();
    notify(StoreMask.catalog);
  });

  Future<void> addMemoryEntry({
    required String content,
    String scope = 'global',
    String scopeId = 'default',
  }) async {
    final c = content.trim();
    if (c.isEmpty) return;
    await _upsertMem(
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

  Future<void> deleteMemoryEntry(String id) async =>
      catalog.pendingDeletes.deleteMemoryEntry(this, id);
}
