import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/file_transfer_host.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';

/// Provider, OTA/storage, and assistant actions of [FolioController].
mixin FolioCatalogMixin on FolioControllerBase {
  // --- Providers CRUD (all providers freely editable & deletable) ---

  Future<EngineProvider?> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    String customIconPath = '',
    String? apiKey,
  }) async {
    if (name.trim().isEmpty || baseUrl.trim().isEmpty) return null;
    final cleanKey = apiKey?.trim();
    return _guardOrNull(() async {
      final created = await gateway.createProvider(
        name: name.trim(),
        dialect: dialect,
        baseUrl: baseUrl.trim(),
        defaultModel: defaultModel.trim(),
        iconSlug: iconSlug.trim(),
        customIconPath: customIconPath.trim(),
        apiKey: (cleanKey?.isNotEmpty ?? false) ? cleanKey : null,
      );
      await _finishProvider(
        created.id,
        L10nKey.toastProviderAdded,
        true,
        created.hasApiKey,
      );
      return created;
    });
  }

  Future<void> _finishProvider(
    String providerId,
    L10nKey toast,
    bool reloadSettings,
    bool autoFetch,
  ) async {
    catalog.providers = await gateway.listProviders();
    if (reloadSettings) replaceSettings(await gateway.loadSettings());
    session.lastDiagnosticKey = null;
    showToast(toast);
    notify();
    if (autoFetch) unawaited(_maybeAutoFetchModels(providerId));
  }

  Future<T?> _guardOrNull<T>(Future<T?> Function() action) async {
    try {
      return await action();
    } catch (e) {
      fail(e);
      return null;
    }
  }

  Future<void> _finishProviderAdded(
    EngineProvider created, {
    bool reloadSettings = false,
  }) async {
    catalog.providers = await gateway.listProviders();
    if (reloadSettings) replaceSettings(await gateway.loadSettings());
    session.lastDiagnosticKey = null;
    showToast(L10nKey.toastProviderAdded);
    notify();
    if (created.hasCredentials) unawaited(_maybeAutoFetchModels(created.id));
  }

  Future<bool> _guardBool(Future<void> Function() action) async =>
      await _guardOrNull(() async {
        await action();
        return true;
      }) ??
      false;

  Future<void> _guardNonFatal(
    String tag,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (e) {
      noteNonFatal(tag, e);
    }
  }

  /// Copies [provider]'s share code; core leaves the key out unless [includeApiKey].
  Future<void> copyProviderShareCode(
    EngineProvider provider, {
    bool includeApiKey = false,
  }) => guardVoid(
    () async => copyText(
      await gateway.exportProviderShareCode(
        providerId: provider.id,
        includeApiKey: includeApiKey,
      ),
    ),
  );

  /// Adds a provider from a share code; `null` when core cannot read the code.
  Future<EngineProvider?> importProviderShareCode(String code) async {
    if (code.trim().isEmpty) return null;
    return _guardOrNull(() async {
      final created = await gateway.importProviderShareCode(code.trim());
      await _finishProvider(
        created.id,
        L10nKey.toastProviderAdded,
        false,
        created.hasApiKey,
      );
      return created;
    });
  }

  Future<EngineProvider?> createCustomProvider({
    required String name,
    required String baseUrl,
    required String defaultModel,
    String? apiKey,
  }) => createProvider(
    name: name,
    dialect: 'custom_openai',
    baseUrl: baseUrl,
    defaultModel: defaultModel,
    iconSlug: 'server',
    apiKey: apiKey,
  );

  Future<bool> saveProviderApiKey(String providerId, String rawKey) async {
    if (rawKey.trim().isEmpty) return false;
    return _guardBool(() async {
      await gateway.setProviderApiKey(
        providerId: providerId,
        apiKey: rawKey.trim(),
      );
      await _finishProvider(providerId, L10nKey.toastKeySaved, true, true);
    });
  }

  Future<void> clearProviderApiKey(String providerId) => guardVoid(() async {
    await gateway.clearProviderApiKey(providerId);
    catalog.providers = await gateway.listProviders();
    catalog.modelsByProvider.remove(providerId);
    showToast(L10nKey.toastKeyRemoved);
    notify();
  });

  Future<bool> saveProviderConfig({
    required String providerId,
    String? name,
    String? baseUrl,
    String? defaultModel,
    bool? isEnabled,
    bool? useServerStateCache,
    String? iconSlug,
    String? customIconPath,
    bool activate = false,
  }) => _guardBool(() async {
    final updated = await gateway.updateProvider(
      providerId: providerId,
      name: name,
      baseUrl: baseUrl,
      defaultModel: defaultModel,
      isEnabled: isEnabled,
      useServerStateCache: useServerStateCache,
      iconSlug: iconSlug,
      customIconPath: customIconPath,
    );
    catalog.providers = await gateway.listProviders();
    if (activate || prefs.settings.activeProviderId == providerId) {
      final nextModel = updated.defaultModel.isNotEmpty
          ? updated.defaultModel
          : prefs.settings.activeModelId;
      await applySettingsPatch(
        (s) =>
            s.copyWith(activeProviderId: providerId, activeModelId: nextModel),
        showSavedToast: false,
        notifyUi: false,
      );
    }
    session.lastDiagnosticKey = null;
    showToast(L10nKey.toastSettingsSaved);
    notify();
  });

  void _replaceThread(EngineThread updated) {
    if (threadStore.activeThread?.id == updated.id) {
      threadStore.activeThread = updated;
    }
    threadStore.threads = threadStore.threads
        .map((t) => t.id == updated.id ? updated : t)
        .toList(growable: false);
  }

  /// [forOpenChat]: picked in the chat's model picker, so it becomes that chat's own model
  /// without mutating the global default model (Settings > Default models).
  Future<bool> setActiveProviderAndModel(
    String providerId,
    String modelId, {
    bool forOpenChat = false,
  }) async =>
      await _guardOrNull(() async {
        final cleanModel = modelId.trim();
        final active = threadStore.activeThread;
        Future<EngineThread> updateThread() => gateway.updateThread(
          threadId: active!.id,
          providerIdOverride: providerId,
          modelIdOverride: cleanModel,
        );
        if (forOpenChat) {
          if (active == null) return false;
          final updated = await updateThread();
          if (session.disposed) return false;
          _replaceThread(updated);
          session.clearDiagnosticFor(active.id);
        } else {
          if (cleanModel.isNotEmpty) {
            await gateway.updateProvider(
              providerId: providerId,
              defaultModel: cleanModel,
            );
            catalog.providers = await gateway.listProviders();
          }
          await applySettingsPatch(
            (s) => s.copyWith(
              activeProviderId: providerId,
              activeModelId: cleanModel,
            ),
            showSavedToast: false,
            notifyUi: false,
          );
          final a = activeAssistant;
          final overrides = [
            active?.providerIdOverride,
            active?.modelIdOverride,
            a?.defaultProviderId,
            a?.defaultModelId,
          ];
          if (active != null &&
              overrides.any((v) => v?.trim().isNotEmpty ?? false)) {
            _replaceThread(await updateThread());
          }
          session.lastDiagnosticKey = null;
        }
        showToast(L10nKey.toastSettingsSaved);
        notify();
        return true;
      }) ??
      false;

  Future<void> deleteProvider(String providerId) => guardVoid(() async {
    await gateway.deleteProvider(providerId);
    catalog.providers = await gateway.listProviders();
    replaceSettings(await gateway.loadSettings());
    catalog.modelsByProvider.remove(providerId);
    await _guardNonFatal(
      'cached_models_clear',
      () => gateway.setKvMeta('provider.cached_models:$providerId', ''),
    );
    showToast(L10nKey.toastProviderDeleted);
    notify();
  });

  Future<void> _maybeAutoFetchModels(String providerId) =>
      _guardNonFatal('auto_fetch_models', () async {
        final adv = await loadProviderAdvanced(providerId);
        if (!adv.autoFetchModels || session.disposed) return;
        await fetchModelsForProvider(providerId);
      });

  Future<int?> fetchModelsForProvider(
    String providerId, {
    bool showErrorToast = false,
  }) async {
    catalog.loadingModelsProviderId = providerId;
    session.lastDiagnosticKey = null;
    notify();
    try {
      final list = await gateway.fetchProviderModels(providerId);
      catalog.modelsByProvider[providerId] = list;
      catalog.loadingModelsProviderId = null;
      unawaited(saveCachedModels(providerId, list));
      await _autoSelectFetchedModelIfUnset(providerId, list);
      notify();
      return list.length;
    } catch (e) {
      catalog.loadingModelsProviderId = null;
      fail(e);
      if (showErrorToast) {
        final p = _providerById(providerId);
        final url = p == null
            ? ''
            : gateway.resolveProviderEndpoint(p.dialect, p.baseUrl).modelsUrl;
        showToast(
          L10nKey.toastProviderConnectionFailed,
          args: <String, Object?>{'url': url},
          tone: ToastTone.error,
          duration: const Duration(seconds: 6),
        );
      }
      return null;
    }
  }

  EngineProvider? _providerById(String id) =>
      catalog.providers.where((p) => p.id == id).firstOrNull;

  Future<void> _autoSelectFetchedModelIfUnset(
    String providerId,
    List<EngineProviderModel> list,
  ) async {
    final picked =
        (_providerById(providerId)?.defaultModel.trim().isEmpty ?? false)
        ? pickDefaultTextModel(list)
        : null;
    if (session.disposed || picked == null) return;
    await _guardNonFatal('auto_select_model', () async {
      await gateway.updateProvider(
        providerId: providerId,
        defaultModel: picked,
      );
      if (session.disposed) return;
      catalog.providers = await gateway.listProviders();
      final cur = prefs.settings.activeProviderId.trim();
      final noModel = prefs.settings.activeModelId.trim().isEmpty;
      if (cur.isNotEmpty && (cur != providerId || !noModel)) return;
      await applySettingsPatch(
        (s) {
          final ap = s.activeProviderId.trim();
          final am = s.activeModelId.trim();
          return s.copyWith(
            activeProviderId: ap.isEmpty ? providerId : s.activeProviderId,
            activeModelId: am.isEmpty && (ap.isEmpty || ap == providerId)
                ? picked
                : s.activeModelId,
          );
        },
        showSavedToast: false,
        notifyUi: false,
      );
    });
  }

  // --- OTA Updates & Storage Management ---

  bool get showUpdateBanner =>
      ((catalog.updateCheck?.updateAvailable ?? false) ||
          catalog.stagingUpdate ||
          catalog.installingUpdate ||
          catalog.pendingUpdateVersion != null) &&
      !catalog.updateBannerDismissed;

  void dismissUpdateBanner() {
    if (catalog.updateBannerDismissed) return;
    catalog.updateBannerDismissed = true;
    notify();
  }

  void _recordOtaError(Object e) {
    catalog.lastOtaDiagnostic = FolioControllerBase.extractDiagKey(e);
    catalog.lastOtaDetail = FolioControllerBase.extractDiagDetail(e);
  }

  void _clearOtaError() {
    catalog.lastOtaDiagnostic = null;
    catalog.lastOtaDetail = null;
  }

  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) async {
    if (catalog.checkingUpdates) return;
    catalog.checkingUpdates = true;
    if (!background) _clearOtaError();
    notify();
    try {
      catalog.updateCheck = await gateway.checkForUpdates(
        feedUrlOverride: feedUrlOverride,
      );
    } catch (e) {
      if (!background) _recordOtaError(e);
    }
    catalog.checkingUpdates = false;
    notify();
  }

  Future<void> stageAvailableUpdate() => _stageUpdateImpl(reinstall: false);

  Future<void> reinstallCurrentVersion() => _stageUpdateImpl(reinstall: true);

  Future<void> _stageUpdateImpl({required bool reinstall}) async {
    final check = catalog.updateCheck;
    if (check == null || catalog.stagingUpdate) return;
    final targetVersion = reinstall
        ? check.currentVersion
        : check.latestVersion;
    catalog.stagingUpdate = true;
    catalog.updateBannerDismissed = false;
    _clearOtaError();
    updateDownloadProgress.value = UpdateDownloadProgress(
      version: targetVersion,
      downloadedBytes: 0,
      totalBytes: check.downloadSizeBytes,
      phase: 'downloading',
    );
    notify();
    try {
      await (reinstall
          ? gateway.reinstallUpdate(check.currentVersion)
          : gateway.stageUpdate(check.latestVersion));
      if (session.disposed) return;
      catalog.pendingUpdateVersion = targetVersion;
      catalog.updateBannerDismissed = false;
    } catch (e) {
      if (session.disposed) return;
      // The reason goes to Updates; the banner's download gets a way there.
      _recordOtaError(e);
      showToast(
        L10nKey.toastUpdateStageFailed,
        tone: ToastTone.error,
        actionKey: L10nKey.settingsOtaOpenUpdates,
        onAction: () => openSettings(SettingsTab.updates),
        duration: const Duration(seconds: 6),
      );
    }
    if (session.disposed) return;
    catalog.stagingUpdate = false;
    updateDownloadProgress.value = null;
    notify();
  }

  /// Loads the staged update left from an earlier session, so Install update survives a
  /// restart.
  Future<void> loadPendingUpdate() async {
    try {
      catalog.pendingUpdateVersion = await gateway.pendingUpdateVersion();
    } catch (e) {
      _recordOtaError(e);
    }
    notify();
  }

  /// Runs the staged update. Desktop: core started the installer, so Bistre quits through
  /// the normal close path and the installer reopens it. Android: the system installer
  /// opens and asks the user to confirm.
  Future<void> installUpdate() async {
    if (catalog.installingUpdate || catalog.pendingUpdateVersion == null)
      return;
    catalog.installingUpdate = true;
    _clearOtaError();
    notify();
    try {
      final apk = await gateway.installStagedUpdate();
      if (apk.isEmpty) {
        catalog.pendingUpdateVersion = null;
        await ServicesBinding.instance.exitApplication(AppExitType.cancelable);
      } else if (!await BistreDesktopHost.installUpdate(apk)) {
        throw Exception('diag.ota.install_failed');
      }
    } catch (e) {
      _recordOtaError(e);
    }
    catalog.installingUpdate = false;
    notify();
  }

  /// Whether [attachment] is audio or video on a desktop, which the file manager opens.
  /// Desktop only: the system file manager shows where a stored file lives.
  bool canOpenFolderOf(ComposerAttachment attachment) =>
      attachment.path.isNotEmpty && (Platform.isWindows || Platform.isLinux);

  /// Opens the folder holding [attachment] in the system file manager.
  Future<void> openFolderOf(ComposerAttachment attachment) =>
      BistreDesktopHost.openFolder(File(attachment.path).parent.path);

  /// Whether [attachment] can go to its default app (never an executable or a script).
  bool canOpenInAppOf(ComposerAttachment attachment) =>
      BistreDesktopHost.canOpenFiles &&
      attachment.path.isNotEmpty &&
      !BistreDesktopHost.blockedOpenExtensions.contains(
        _extensionOf(attachment.name),
      );

  Future<void> openInAppOf(ComposerAttachment attachment) async {
    if (!await BistreDesktopHost.openFile(attachment.path)) {
      showToast(L10nKey.viewerOpenFailed, tone: ToastTone.error);
    }
  }

  bool canSaveCopyOf(ComposerAttachment attachment) =>
      BistreDesktopHost.canSaveFiles && attachment.path.isNotEmpty;

  /// A picture Flutter can decode (never SVG) on a platform with a picture clipboard.
  bool canCopyPictureOf(ComposerAttachment attachment) =>
      BistreDesktopHost.canCopyPictures &&
      attachment.path.isNotEmpty &&
      attachment.mimeType.startsWith('image/') &&
      attachment.mimeType != 'image/svg+xml';

  Future<void> copyPictureOf(ComposerAttachment attachment) async {
    var copied = false;
    try {
      copied = await BistreDesktopHost.copyPicture(attachment.path);
    } on Exception catch (e) {
      // A file that is unreadable or not a picture Flutter decodes.
      noteNonFatal('copy_picture', e);
    }
    showToast(
      copied ? L10nKey.toastCopied : L10nKey.viewerCopyFailed,
      tone: copied ? ToastTone.ok : ToastTone.error,
    );
  }

  Future<void> saveCopyOf(ComposerAttachment attachment, String title) async {
    final ext = _extensionOf(attachment.name);
    await _saveFileWithOutcome(
      title: title,
      defaultName: attachment.name,
      filterLabel: ext.isEmpty ? attachment.name : ext.toUpperCase(),
      filterSpec: ext.isEmpty ? '*.*' : '*.$ext',
      op: 'save_copy',
      write: (dest) => File(attachment.path).copy(dest),
      okKey: L10nKey.viewerSaved,
      okTone: ToastTone.ok,
    );
  }

  /// A sound or video plays in the app on Windows, Linux, and Android.
  bool canPlayOf(ComposerAttachment attachment) =>
      (Platform.isWindows || Platform.isAndroid || Platform.isLinux) &&
      attachment.path.isNotEmpty &&
      (attachment.mimeType.startsWith('audio/') ||
          attachment.mimeType.startsWith('video/'));

  /// Plays [attachment] in Bistre's player: a sound in the background, a video in its own
  /// window. A file the platform's player cannot take opens in its default app instead,
  /// also when it fails after starting ([onMediaPlaybackFailed]).
  Future<void> playOf(ComposerAttachment attachment) async {
    media.playingAttachment = attachment;
    final started = await BistreDesktopHost.playMediaFile(
      path: attachment.path,
      title: attachment.name,
      video: attachment.mimeType.startsWith('video/'),
    );
    if (!started) await openInAppOf(attachment);
  }

  /// The host could not decode the file it started: open it in its default app.
  void onMediaPlaybackFailed() {
    final attachment = media.playingAttachment;
    media.playingAttachment = null;
    if (attachment != null) unawaited(openInAppOf(attachment));
  }

  Future<void> stopPlayback() => BistreDesktopHost.stopAudioPlayback();

  Future<void> openDataFolder() async {
    final dir = catalog.storageStats?.dataDir ?? '';
    if (dir.isNotEmpty) await BistreDesktopHost.openFolder(dir);
  }

  Future<bool> backupDatabaseTo(
    String destPath, {
    bool notifySuccess = true,
  }) async {
    try {
      await gateway.backupDatabase(destPath);
      if (notifySuccess) showToast(L10nKey.toastBackupSaved);
      return true;
    } catch (e) {
      fail(e);
      showToast(
        L10nKey.byKey[FolioControllerBase.extractDiagKey(e)] ??
            L10nKey.diagStorageIoError,
        tone: ToastTone.error,
      );
      return false;
    }
  }

  Future<void> _saveFileWithOutcome({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
    required String op,
    required Future<Object?> Function(String path) write,
    required L10nKey okKey,
    ToastTone okTone = ToastTone.info,
    String? failDiag,
  }) async {
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: title,
      defaultName: defaultName,
      filterLabel: filterLabel,
      filterSpec: filterSpec,
      writeToPath: (path) async {
        try {
          await write(path);
          return true;
        } on FileSystemException catch (e) {
          noteNonFatal(op, e);
          return false;
        }
      },
    );
    switch (outcome) {
      case SaveFileResult.saved:
        showToast(okKey, tone: okTone);
      case SaveFileResult.writeFailed:
      case SaveFileResult.commitFailed:
        if (failDiag != null) session.lastDiagnosticKey = failDiag;
        showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
        if (failDiag != null) notify();
      case SaveFileResult.cancelled:
        break;
    }
  }

  /// Saves one code block to a file via the OS save dialog (or copies when unavailable).
  Future<void> saveCodeBlock(
    String code,
    String language, {
    required String saveTitle,
  }) async {
    final lang = language.trim().toLowerCase();
    final ext = RegExp(r'^[a-z0-9]{1,8}$').hasMatch(lang) ? lang : 'txt';
    if (!BistreDesktopHost.canSaveFiles) return copyText(code);
    await _saveFileWithOutcome(
      title: saveTitle,
      defaultName: 'snippet.$ext',
      filterLabel: saveTitle,
      filterSpec: '*.$ext',
      op: 'save_code_block',
      write: (path) => File(path).writeAsString(code, flush: true),
      okKey: L10nKey.toastSettingsSaved,
    );
  }

  Future<String?> exportActiveThread(String format) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return null;
    return _guardOrNull(() async {
      final raw = await gateway.exportThread(threadId: tid, format: format);
      return sanitizePortableExport(raw, format);
    });
  }

  /// Copies an exported thread payload to the clipboard after scrubbing private metadata (`A-070`).
  Future<void> copyExportedThreadToClipboard(
    String content,
    String format,
  ) async {
    await Clipboard.setData(
      ClipboardData(text: sanitizePortableExport(content, format)),
    );
    showToast(L10nKey.toastExported);
  }

  Future<void> exportActiveThreadToFileOrClipboard(
    String format, {
    required String saveTitle,
  }) async {
    final content = await exportActiveThread(format);
    if (content == null) return;
    final ext = format == 'json' ? 'json' : 'md';
    final defaultName = defaultExportFileName(
      threadStore.activeThread?.title,
      format,
    );
    if (!BistreDesktopHost.canSaveFiles) {
      return copyExportedThreadToClipboard(content, format);
    }
    await _saveFileWithOutcome(
      title: saveTitle,
      defaultName: defaultName,
      filterLabel: format == 'json' ? 'JSON' : 'Markdown',
      filterSpec: '*.$ext',
      op: 'export_active_thread',
      write: (chosen) => File(chosen).writeAsString(content),
      okKey: L10nKey.toastExported,
      failDiag: 'diag.export.failed',
    );
  }

  // --- Assistants CRUD (zero hardcoded mode presets) ---

  EngineAssistant? _assistantById(String id) =>
      catalog.assistants.where((a) => a.id == id).firstOrNull;

  Future<void> selectAssistant(String assistantId) async {
    catalog.activeAssistantId = assistantId;
    final assistant = _assistantById(assistantId);
    final active = threadStore.activeThread;
    if (prefs.uiPrefs.newChatOnAssistantSwitch &&
        assistant != null &&
        active != null &&
        active.assistantId != assistantId &&
        visibleBranchNodes.isNotEmpty) {
      return createNewFolio(assistantId: assistantId);
    }
    if (active != null && assistant != null) {
      try {
        final updated = await gateway.updateThread(
          threadId: active.id,
          assistantId: assistant.id,
        );
        threadStore.threads = withoutPendingDeletes(
          await gateway.listThreads(),
        );
        if (threadStore.activeThread?.id == updated.id)
          threadStore.activeThread = updated;
      } catch (e) {
        session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      }
    }
    notify();
  }

  Future<bool> createCustomAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String iconSlug = '',
    String defaultProviderId = '',
    String defaultModelId = '',
    int? temperatureMilli,
    int? maxOutputTokens,
    int? topPMilli,
  }) async {
    if (name.trim().isEmpty) return false;
    return _guardBool(() async {
      final created = await gateway.createAssistant(
        name: name.trim(),
        roleSubtitle: roleSubtitle.trim(),
        systemPrompt: systemPrompt.trim(),
        defaultMode: 'act',
        badgeCode: '',
      );
      if (iconSlug.isNotEmpty ||
          defaultProviderId.isNotEmpty ||
          defaultModelId.isNotEmpty ||
          temperatureMilli != null ||
          maxOutputTokens != null ||
          topPMilli != null) {
        await gateway.updateAssistant(
          assistantId: created.id,
          iconSlug: iconSlug,
          defaultProviderId: defaultProviderId,
          defaultModelId: defaultModelId,
          temperatureMilli: temperatureMilli,
          maxOutputTokens: maxOutputTokens,
          topPMilli: topPMilli,
        );
      }
      catalog.assistants = await gateway.listAssistants();
      await selectAssistant(created.id);
      showToast(L10nKey.toastAssistantCreated);
    });
  }

  Future<bool> updateAssistant({
    required String assistantId,
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String? iconSlug,
    String? defaultProviderId,
    String? defaultModelId,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  }) async {
    if (name.trim().isEmpty) return false;
    return _guardBool(() async {
      await gateway.updateAssistant(
        assistantId: assistantId,
        name: name.trim(),
        roleSubtitle: roleSubtitle.trim(),
        systemPrompt: systemPrompt.trim(),
        iconSlug: iconSlug,
        defaultProviderId: defaultProviderId,
        defaultModelId: defaultModelId,
        temperatureMilli: temperatureMilli,
        clearTemperature: clearTemperature,
        maxOutputTokens: maxOutputTokens,
        clearMaxOutputTokens: clearMaxOutputTokens,
        topPMilli: topPMilli,
        clearTopP: clearTopP,
      );
      catalog.assistants = await gateway.listAssistants();
      showToast(L10nKey.toastAssistantUpdated);
      notify();
    });
  }

  /// Copies the assistant [assistantId] under [name] with its prompt and defaults.
  Future<bool> duplicateAssistant(String assistantId, String name) async {
    final source = _assistantById(assistantId);
    if (source == null) return false;
    return createCustomAssistant(
      name: name,
      roleSubtitle: source.roleSubtitle,
      systemPrompt: source.systemPrompt,
      iconSlug: source.iconSlug,
      defaultProviderId: source.defaultProviderId,
      defaultModelId: source.defaultModelId,
      temperatureMilli: source.temperatureMilli,
      maxOutputTokens: source.maxOutputTokens,
      topPMilli: source.topPMilli,
    );
  }

  Future<bool> deleteAssistant(String assistantId) async {
    if (catalog.assistants.length <= 1) return false;
    return _guardBool(() async {
      await gateway.deleteAssistant(assistantId);
      catalog.assistants = await gateway.listAssistants();
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (catalog.activeAssistantId == assistantId &&
          catalog.assistants.isNotEmpty) {
        catalog.activeAssistantId = catalog.assistants.first.id;
      }
      threadStore.activeThread =
          threadStore.threads
              .where((t) => t.id == threadStore.activeThread?.id)
              .firstOrNull ??
          threadStore.activeThread;
      showToast(L10nKey.toastAssistantDeleted);
      notify();
    });
  }

  /// Deletes a chat after an 8 s Undo window (`docs/DESIGN.md` §1.1: Undo instead of asking).
  Future<void> deleteThread(String threadId) async {
    threadStore.pendingThreadDeletes.remove(threadId)?.cancel();
    final deleteToken = ++threadStore.deleteTokenSeq;
    threadStore.pendingDeleteTokens[threadId] = deleteToken;
    // Register pending delete and close its tab BEFORE awaiting `createNewFolio()` so
    // `listThreads()` never resurrects the deleted thread into `threadStore.threads` or `openTabs`.
    threadStore.pendingThreadDeletes[threadId] = Timer(
      const Duration(seconds: 8),
      () => unawaited(_commitThreadDelete(threadId, deleteToken)),
    );
    // A deleted chat stops spending now, not when the Undo window ends; Undo restores the
    // chat and its messages, not the stopped reply.
    unawaited(_cancelRunOf(threadId));
    cleanupThreadState(threadId);
    threadStore.openTabIds.remove(threadId);
    threadStore.branchGeneration++;
    final remaining = threadStore.threads
        .where((t) => t.id != threadId)
        .toList();
    threadStore.threads = remaining;
    if (threadStore.activeThread?.id == threadId) {
      if (remaining.isNotEmpty && !prefs.uiPrefs.newChatAfterDelete) {
        await activateThread(remaining.first);
      } else {
        // Deleting the last chat must not leave it on screen.
        await createNewFolio();
      }
    }
    if (session.disposed) return;
    showToast(
      L10nKey.toastDeleted,
      actionKey: L10nKey.toastUndo,
      onAction: () => unawaited(undoDeleteThread(threadId)),
      duration: const Duration(seconds: 8),
    );
    notify();
  }

  Future<void> _cancelRunOf(String threadId) => _guardNonFatal(
    'delete_cancel_run',
    () => gateway.cancelActiveRun(threadId),
  );

  List<EngineThread> withoutPendingDeletes(List<EngineThread> threads) =>
      threadStore.pendingThreadDeletes.isEmpty
      ? threads
      : threads
            .where((t) => !threadStore.pendingThreadDeletes.containsKey(t.id))
            .toList();

  Future<void> _commitThreadDelete(String threadId, int deleteToken) async {
    if (session.disposed ||
        threadStore.pendingDeleteTokens[threadId] != deleteToken) {
      return;
    }
    threadStore.pendingThreadDeletes.remove(threadId);
    threadStore.pendingDeleteTokens.remove(threadId);
    cleanupThreadState(threadId);
    try {
      await gateway.deleteThread(threadId);
      if (session.disposed) return;
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (session.disposed) return;
      if (threadStore.threads.isEmpty) {
        await createNewFolio();
      } else if (threadStore.activeThread?.id == threadId) {
        await activateThread(threadStore.threads.first);
      }
      if (session.disposed) return;
      session.health = await gateway.getHealth();
      catalog.storageStats = await gateway.getStorageStats();
      if (!session.disposed) notify();
    } catch (e) {
      fail(e);
    }
  }
}

/// Lowercase extension of a file name, without the dot ('' when there is none).
String _extensionOf(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
}
