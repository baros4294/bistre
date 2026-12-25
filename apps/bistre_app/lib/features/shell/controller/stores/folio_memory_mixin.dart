import 'dart:async';
import 'dart:convert';

import '../../../../bridge/bistre_engine.dart';
import '../../../../l10n/l10n_keys.g.dart';
import '../../../../platform/desktop_host.dart';
import '../folio_controller_base.dart';
import '../kv_persistence_helper.dart';
import '../ui_display_prefs.dart';

/// Memory entry CRUD and schema-driven settings projection operations for [FolioController].
mixin FolioMemoryMixin on FolioControllerBase {
  /// Latest Rust-projected settings schema and live values.
  EngineSettingsProjection get settingsProjection => prefs.settingsProjection;

  /// Fetches the authoritative Rust settings projection and notifies listeners.
  Future<void> refreshSettingsProjection() =>
      nonFatalVoid('settings_projection', () async {
        final proj = await gateway.getSettingsProjection();
        if (session.disposed) return;
        prefs.settingsProjection = proj;
        notify(StoreMask.prefs);
      });

  /// Applies one typed setting mutation through Rust and syncs local stores.
  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
  }) => _runSettingsMutation(
    () => gateway.applySettingMutation(mutation),
    quiet: quiet,
  );

  /// Applies a `/` settings verb through Rust.
  Future<bool> applySlashSetting(String input) =>
      _runSettingsMutation(() => gateway.applySlashSetting(input));

  Future<bool> _runSettingsMutation(
    Future<EngineSettingMutationResult> Function() call, {
    bool quiet = false,
  }) async {
    try {
      final prevSettings = prefs.settings, prevUi = prefs.uiPrefs;
      final result = await call();
      if (session.disposed) return false;
      prefs.settings = result.settings;
      prefs.sidebarOpen = sidebarOpenNotifier.value =
          result.settings.sidebarOpen;
      prefs.settingsProjection = result.projection;
      final decoded = jsonDecode(result.uiPrefsJson);
      if (decoded is Map<Object?, Object?>) {
        prefs.uiPrefs = UiDisplayPrefs.fromJson(
          decoded.cast<String, Object?>(),
        );
      }
      if (result.settings.locale != prevSettings.locale) {
        await onLocaleSynced?.call(result.settings.locale);
      }
      if (prefs.uiPrefs.runOnStartup != prevUi.runOnStartup) {
        unawaited(BistreDesktopHost.setAutoStart(prefs.uiPrefs.runOnStartup));
      }
      if (prefs.uiPrefs.systemTrayEnabled != prevUi.systemTrayEnabled) {
        unawaited(
          BistreDesktopHost.setTrayEnabled(prefs.uiPrefs.systemTrayEnabled),
        );
      }
      if (prefs.settingsOpen) clearSettingsDiagnostic();
      if (!quiet) showToast(L10nKey.toastSettingsSaved);
      notify(StoreMask.prefsAppearance);
      return true;
    } catch (e) {
      failControllerWithToast(this, e);
      return false;
    }
  }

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
