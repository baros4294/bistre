import 'dart:async';
import 'dart:ui' show AppExitType;

import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Manages OTA update checks, staging, installation, update banner visibility,
/// and storage file inspection and cleanup.
class OtaStorageController {
  OtaStorageController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  SessionStore get _ses => _folio.session;
  UiPrefsStore get _prefs => _folio.prefs;

  String? get lastOtaDiagnostic => _cat.lastOtaDiagnostic;
  String? get lastOtaDetail => _cat.lastOtaDetail;
  List<EngineStorageFileEntry> get storageFiles => _cat.storageFiles;

  bool get showUpdateBanner =>
      ((_cat.updateCheck?.updateAvailable ?? false) ||
          _cat.stagingUpdate ||
          _cat.installingUpdate ||
          _cat.pendingUpdateVersion != null) &&
      !_cat.updateBannerDismissed;

  void dismissUpdateBanner() {
    if (_cat.updateBannerDismissed) return;
    _cat.updateBannerDismissed = true;
    _folio.notify(StoreMask.catalog);
  }

  void _clearOtaError() => _cat.lastOtaDiagnostic = _cat.lastOtaDetail = null;

  void _recordOtaError(Object e) {
    _cat.lastOtaDiagnostic = FolioControllerBase.extractDiagKey(e);
    _cat.lastOtaDetail = FolioControllerBase.extractDiagDetail(e);
  }

  Future<void> _runOtaOp(
    Future<void> Function() body, {
    bool silent = false,
  }) async {
    try {
      await body();
    } catch (e) {
      if (!silent) _recordOtaError(e);
    }
  }

  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) async {
    if (_cat.checkingUpdates) return;
    _cat.checkingUpdates = true;
    if (!background) _clearOtaError();
    _folio.notify(StoreMask.catalog);
    await _runOtaOp(
      () async => _cat.updateCheck = await _gw.checkForUpdates(
        feedUrlOverride: feedUrlOverride,
      ),
      silent: background,
    );
    _cat.checkingUpdates = false;
    _folio.notify(StoreMask.catalog);
  }

  Future<void> stageAvailableUpdate() => _stageUpdateImpl(reinstall: false);
  Future<void> reinstallCurrentVersion() => _stageUpdateImpl(reinstall: true);

  Future<void> _stageUpdateImpl({required bool reinstall}) async {
    final check = _cat.updateCheck;
    if (check == null || _cat.stagingUpdate) return;
    final ver = reinstall ? check.currentVersion : check.latestVersion;
    _cat
      ..stagingUpdate = true
      ..updateBannerDismissed = false;
    _clearOtaError();
    _folio.updateDownloadProgress.value = UpdateDownloadProgress(
      version: ver,
      downloadedBytes: 0,
      totalBytes: check.downloadSizeBytes,
      phase: 'downloading',
    );
    _folio.notify(StoreMask.catalog);
    try {
      await (reinstall ? _gw.reinstallUpdate : _gw.stageUpdate)(ver);
      if (_ses.disposed) return;
      _cat
        ..pendingUpdateVersion = ver
        ..updateBannerDismissed = false;
    } catch (e) {
      if (_ses.disposed) return;
      _recordOtaError(e);
      _folio.showToast(
        L10nKey.toastUpdateStageFailed,
        tone: ToastTone.error,
        actionKey: L10nKey.settingsOtaOpenUpdates,
        onAction: () =>
            _folio.openSettingsAt(SettingsTab.data, sectionKey: 'updates'),
        duration: const Duration(seconds: 6),
      );
    } finally {
      if (!_ses.disposed) {
        _cat.stagingUpdate = false;
        _folio.updateDownloadProgress.value = null;
        _folio.notify(StoreMask.catalog);
      }
    }
  }

  Future<void> loadPendingUpdate() async {
    await _runOtaOp(
      () async => _cat.pendingUpdateVersion = await _gw.pendingUpdateVersion(),
    );
    _folio.notify(StoreMask.catalog);
  }

  Future<void> installUpdate() async {
    if (_cat.installingUpdate || _cat.pendingUpdateVersion == null) return;
    _cat.installingUpdate = true;
    _clearOtaError();
    _folio.notify(StoreMask.catalog);
    await _runOtaOp(() async {
      final apk = await _gw.installStagedUpdate();
      if (apk.isEmpty) {
        _cat.pendingUpdateVersion = null;
        await ServicesBinding.instance.exitApplication(AppExitType.cancelable);
      } else if (!await BistreDesktopHost.installUpdate(apk)) {
        throw Exception('diag.ota.install_failed');
      }
    });
    _cat.installingUpdate = false;
    _folio.notify(StoreMask.catalog);
  }

  Future<void> refreshStorageFiles() =>
      _folio.nonFatalVoid('list_storage_files', () async {
        _cat.storageFiles = await _gw.listStorageFiles();
        _cat.storageStats = await _gw.getStorageStats();
        _folio.notify(StoreMask.catalog);
      });

  Future<void> deleteStorageFile(String relPath) => _folio.guardVoid(() async {
    await _gw.deleteStorageFile(relPath);
    await refreshStorageFiles();
  });

  Future<int> cleanUnusedStorageFiles() => _folio.guardOr(0, () async {
    final freed = await _gw.cleanUnusedStorageFiles();
    await refreshStorageFiles();
    if (_prefs.settingsOpen) _folio.clearSettingsDiagnostic();
    _folio.showToast(L10nKey.toastStorageCleaned);
    return freed;
  });
}
