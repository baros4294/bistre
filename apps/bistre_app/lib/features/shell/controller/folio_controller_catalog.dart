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
    try {
      final created = await gateway.createProvider(
        name: name.trim(),
        dialect: dialect,
        baseUrl: baseUrl.trim(),
        defaultModel: defaultModel.trim(),
        iconSlug: iconSlug.trim(),
        customIconPath: customIconPath.trim(),
        apiKey: apiKey != null && apiKey.trim().isNotEmpty
            ? apiKey.trim()
            : null,
      );
      catalog.providers = await gateway.listProviders();
      replaceSettings(await gateway.loadSettings());
      session.lastDiagnosticKey = null;
      showToast(L10nKey.toastProviderAdded);
      notify();
      if (created.hasApiKey) {
        unawaited(_maybeAutoFetchModels(created.id));
      }
      return created;
    } catch (e) {
      fail(e);
      return null;
    }
  }

  /// Copies [provider]'s share code; core leaves the key out unless [includeApiKey].
  Future<void> copyProviderShareCode(
    EngineProvider provider, {
    bool includeApiKey = false,
  }) async {
    try {
      await copyText(
        await gateway.exportProviderShareCode(
          providerId: provider.id,
          includeApiKey: includeApiKey,
        ),
      );
    } catch (e) {
      fail(e);
    }
  }

  /// Adds a provider from a share code; `null` when core cannot read the code.
  Future<EngineProvider?> importProviderShareCode(String code) async {
    if (code.trim().isEmpty) return null;
    try {
      final created = await gateway.importProviderShareCode(code.trim());
      catalog.providers = await gateway.listProviders();
      session.lastDiagnosticKey = null;
      showToast(L10nKey.toastProviderAdded);
      notify();
      if (created.hasApiKey) {
        unawaited(_maybeAutoFetchModels(created.id));
      }
      return created;
    } catch (e) {
      fail(e);
      return null;
    }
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
    try {
      await gateway.setProviderApiKey(
        providerId: providerId,
        apiKey: rawKey.trim(),
      );
      catalog.providers = await gateway.listProviders();
      replaceSettings(await gateway.loadSettings());
      session.lastDiagnosticKey = null;
      showToast(L10nKey.toastKeySaved);
      notify();
      unawaited(_maybeAutoFetchModels(providerId));
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  Future<void> clearProviderApiKey(String providerId) async {
    try {
      await gateway.clearProviderApiKey(providerId);
      catalog.providers = await gateway.listProviders();
      catalog.modelsByProvider.remove(providerId);
      showToast(L10nKey.toastKeyRemoved);
      notify();
    } catch (e) {
      fail(e);
    }
  }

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
  }) async {
    try {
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
        replaceSettings(
          await gateway.saveSettings(
            prefs.settings.copyWith(
              activeProviderId: providerId,
              activeModelId: nextModel,
            ),
          ),
        );
      }
      session.lastDiagnosticKey = null;
      showToast(L10nKey.toastSettingsSaved);
      notify();
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  /// [forOpenChat]: picked in the chat's model picker, so it becomes that chat's own model
  /// without mutating the global default model (Settings > Default models).
  Future<void> setActiveProviderAndModel(
    String providerId,
    String modelId, {
    bool forOpenChat = false,
  }) async {
    try {
      final cleanModel = modelId.trim();
      final active = threadStore.activeThread;
      if (forOpenChat && active != null) {
        final updated = await gateway.updateThread(
          threadId: active.id,
          providerIdOverride: providerId,
          modelIdOverride: cleanModel,
        );
        if (threadStore.activeThread?.id == updated.id)
          threadStore.activeThread = updated;
        threadStore.threads = threadStore.threads
            .map((t) => t.id == updated.id ? updated : t)
            .toList(growable: false);
        session.lastDiagnosticKey = null;
        showToast(L10nKey.toastSettingsSaved);
        notify();
        return;
      }
      if (cleanModel.isNotEmpty) {
        await gateway.updateProvider(
          providerId: providerId,
          defaultModel: cleanModel,
        );
        catalog.providers = await gateway.listProviders();
      }
      replaceSettings(
        await gateway.saveSettings(
          prefs.settings.copyWith(
            activeProviderId: providerId,
            activeModelId: cleanModel,
          ),
        ),
      );
      final assistant = activeAssistant;
      final hasOverride =
          active != null &&
          ((active.providerIdOverride?.trim().isNotEmpty ?? false) ||
              (active.modelIdOverride?.trim().isNotEmpty ?? false) ||
              (assistant?.defaultProviderId.trim().isNotEmpty ?? false) ||
              (assistant?.defaultModelId.trim().isNotEmpty ?? false));
      if (hasOverride) {
        final updated = await gateway.updateThread(
          threadId: active.id,
          providerIdOverride: providerId,
          modelIdOverride: cleanModel,
        );
        if (threadStore.activeThread?.id == updated.id)
          threadStore.activeThread = updated;
        threadStore.threads = threadStore.threads
            .map((t) => t.id == updated.id ? updated : t)
            .toList(growable: false);
      }
      session.lastDiagnosticKey = null;
      showToast(L10nKey.toastSettingsSaved);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> deleteProvider(String providerId) async {
    try {
      await gateway.deleteProvider(providerId);
      catalog.providers = await gateway.listProviders();
      replaceSettings(await gateway.loadSettings());
      catalog.modelsByProvider.remove(providerId);
      try {
        await gateway.setKvMeta('provider.cached_models:$providerId', '');
      } catch (e) {
        noteNonFatal('cached_models_clear', e);
      }
      showToast(L10nKey.toastProviderDeleted);
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> _maybeAutoFetchModels(String providerId) async {
    try {
      final adv = await loadProviderAdvanced(providerId);
      if (!adv.autoFetchModels || session.disposed) return;
      await fetchModelsForProvider(providerId);
    } catch (e) {
      noteNonFatal('auto_fetch_models', e);
    }
  }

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
      notify();
      return list.length;
    } catch (e) {
      catalog.loadingModelsProviderId = null;
      fail(e);
      if (showErrorToast) {
        final p = providers.where((x) => x.id == providerId).firstOrNull;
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

  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) async {
    if (catalog.checkingUpdates) return;
    catalog.checkingUpdates = true;
    if (!background) {
      catalog.lastOtaDiagnostic = null;
      catalog.lastOtaDetail = null;
    }
    notify();
    try {
      catalog.updateCheck = await gateway.checkForUpdates(
        feedUrlOverride: feedUrlOverride,
      );
      catalog.checkingUpdates = false;
      notify();
    } catch (e) {
      catalog.checkingUpdates = false;
      if (!background) {
        catalog.lastOtaDiagnostic = FolioControllerBase.extractDiagKey(e);
        catalog.lastOtaDetail = FolioControllerBase.extractDiagDetail(e);
      }
      notify();
    }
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
    catalog.lastOtaDiagnostic = null;
    catalog.lastOtaDetail = null;
    updateDownloadProgress.value = UpdateDownloadProgress(
      version: targetVersion,
      downloadedBytes: 0,
      totalBytes: check.downloadSizeBytes,
      phase: 'downloading',
    );
    notify();
    try {
      if (reinstall) {
        await gateway.reinstallUpdate(check.currentVersion);
      } else {
        await gateway.stageUpdate(check.latestVersion);
      }
      if (session.disposed) return;
      catalog.pendingUpdateVersion = targetVersion;
      catalog.stagingUpdate = false;
      catalog.updateBannerDismissed = false;
      updateDownloadProgress.value = null;
      notify();
    } catch (e) {
      if (session.disposed) return;
      // The reason goes to Updates; the banner's download gets a way there.
      catalog.stagingUpdate = false;
      updateDownloadProgress.value = null;
      catalog.lastOtaDiagnostic = FolioControllerBase.extractDiagKey(e);
      catalog.lastOtaDetail = FolioControllerBase.extractDiagDetail(e);
      showToast(
        L10nKey.toastUpdateStageFailed,
        tone: ToastTone.error,
        actionKey: L10nKey.settingsOtaOpenUpdates,
        onAction: () => openSettings(SettingsTab.updates),
        duration: const Duration(seconds: 6),
      );
      notify();
    }
  }

  /// Loads the staged update left from an earlier session, so Install update survives a
  /// restart.
  Future<void> loadPendingUpdate() async {
    try {
      catalog.pendingUpdateVersion = await gateway.pendingUpdateVersion();
    } catch (e) {
      catalog.lastOtaDiagnostic = FolioControllerBase.extractDiagKey(e);
      catalog.lastOtaDetail = FolioControllerBase.extractDiagDetail(e);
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
    catalog.lastOtaDiagnostic = null;
    catalog.lastOtaDetail = null;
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
      catalog.lastOtaDiagnostic = FolioControllerBase.extractDiagKey(e);
      catalog.lastOtaDetail = FolioControllerBase.extractDiagDetail(e);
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
    if (copied) {
      showToast(L10nKey.toastCopied, tone: ToastTone.ok);
    } else {
      showToast(L10nKey.viewerCopyFailed, tone: ToastTone.error);
    }
  }

  Future<void> saveCopyOf(ComposerAttachment attachment, String title) async {
    final ext = _extensionOf(attachment.name);
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: title,
      defaultName: attachment.name,
      filterLabel: ext.isEmpty ? attachment.name : ext.toUpperCase(),
      filterSpec: ext.isEmpty ? '*.*' : '*.$ext',
      writeToPath: (dest) async {
        try {
          await File(attachment.path).copy(dest);
          return true;
        } on FileSystemException catch (e) {
          noteNonFatal('save_copy', e);
          return false;
        }
      },
    );
    switch (outcome) {
      case SaveFileResult.saved:
        showToast(L10nKey.viewerSaved, tone: ToastTone.ok);
      case SaveFileResult.writeFailed:
      case SaveFileResult.commitFailed:
        showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
      case SaveFileResult.cancelled:
        break;
    }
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
    if (dir.isNotEmpty) {
      await BistreDesktopHost.openFolder(dir);
    }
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

  /// Saves one code block to a file via the OS save dialog (or copies when unavailable).
  Future<void> saveCodeBlock(
    String code,
    String language, {
    required String saveTitle,
  }) async {
    final lang = language.trim().toLowerCase();
    final ext = RegExp(r'^[a-z0-9]{1,8}$').hasMatch(lang) ? lang : 'txt';
    if (!BistreDesktopHost.canSaveFiles) {
      await copyText(code);
      return;
    }
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: saveTitle,
      defaultName: 'snippet.$ext',
      filterLabel: saveTitle,
      filterSpec: '*.$ext',
      writeToPath: (path) async {
        try {
          await File(path).writeAsString(code, flush: true);
          return true;
        } on FileSystemException catch (e) {
          noteNonFatal('save_code_block', e);
          return false;
        }
      },
    );
    switch (outcome) {
      case SaveFileResult.saved:
        showToast(L10nKey.toastSettingsSaved);
      case SaveFileResult.writeFailed:
      case SaveFileResult.commitFailed:
        showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
      case SaveFileResult.cancelled:
        break;
    }
  }

  Future<String?> exportActiveThread(String format) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return null;
    try {
      final raw = await gateway.exportThread(threadId: tid, format: format);
      return sanitizePortableExport(raw, format);
    } catch (e) {
      fail(e);
      return null;
    }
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
      await copyExportedThreadToClipboard(content, format);
      return;
    }
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: saveTitle,
      defaultName: defaultName,
      filterLabel: format == 'json' ? 'JSON' : 'Markdown',
      filterSpec: '*.$ext',
      writeToPath: (chosen) async {
        try {
          await File(chosen).writeAsString(content);
          return true;
        } on FileSystemException catch (e) {
          noteNonFatal('export_active_thread', e);
          return false;
        }
      },
    );
    switch (outcome) {
      case SaveFileResult.saved:
        showToast(L10nKey.toastExported);
      case SaveFileResult.writeFailed:
      case SaveFileResult.commitFailed:
        session.lastDiagnosticKey = 'diag.export.failed';
        showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
        notify();
      case SaveFileResult.cancelled:
        break;
    }
  }

  // --- Assistants CRUD (zero hardcoded mode presets) ---

  Future<void> selectAssistant(String assistantId) async {
    catalog.activeAssistantId = assistantId;
    final assistant = catalog.assistants
        .where((a) => a.id == assistantId)
        .firstOrNull;
    final active = threadStore.activeThread;
    if (prefs.uiPrefs.newChatOnAssistantSwitch &&
        assistant != null &&
        active != null &&
        active.assistantId != assistantId &&
        visibleBranchNodes.isNotEmpty) {
      await createNewFolio(assistantId: assistantId);
      return;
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
    try {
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
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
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
    try {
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
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  /// Copies the assistant [assistantId] under [name] with its prompt and defaults.
  Future<bool> duplicateAssistant(String assistantId, String name) async {
    final source = catalog.assistants
        .where((a) => a.id == assistantId)
        .firstOrNull;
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
    try {
      await gateway.deleteAssistant(assistantId);
      catalog.assistants = await gateway.listAssistants();
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (catalog.activeAssistantId == assistantId &&
          catalog.assistants.isNotEmpty) {
        catalog.activeAssistantId = catalog.assistants.first.id;
      }
      if (threadStore.activeThread != null) {
        final refreshed = threadStore.threads
            .where((t) => t.id == threadStore.activeThread!.id)
            .firstOrNull;
        if (refreshed != null) threadStore.activeThread = refreshed;
      }
      showToast(L10nKey.toastAssistantDeleted);
      notify();
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  /// Deletes a chat after an 8 s Undo window (`docs/design.md` §1.1: Undo instead of asking).
  Future<void> deleteThread(String threadId) async {
    threadStore.pendingThreadDeletes.remove(threadId)?.cancel();
    // Register pending delete and close its tab BEFORE awaiting `createNewFolio()` so
    // `listThreads()` never resurrects the deleted thread into `threadStore.threads` or `openTabs`.
    threadStore.pendingThreadDeletes[threadId] = Timer(
      const Duration(seconds: 8),
      () => unawaited(_commitThreadDelete(threadId)),
    );
    // A deleted chat stops spending now, not when the Undo window ends; Undo restores the
    // chat and its messages, not the stopped reply.
    unawaited(_cancelRunOf(threadId));
    threadStore.openTabIds.remove(threadId);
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
    showToast(
      L10nKey.toastDeleted,
      actionKey: L10nKey.toastUndo,
      onAction: () => unawaited(undoDeleteThread(threadId)),
      duration: const Duration(seconds: 8),
    );
    notify();
  }

  Future<void> _cancelRunOf(String threadId) async {
    try {
      await gateway.cancelActiveRun(threadId);
    } catch (e) {
      noteNonFatal('delete_cancel_run', e);
    }
  }

  /// Permanently deletes all chats and opens a fresh empty chat with 1 clean tab.
  Future<void> clearAllThreads() async {
    final ids = <String>{
      for (final t in threadStore.threads) t.id,
      ...threadStore.pendingThreadDeletes.keys,
    };
    for (final id in threadStore.pendingThreadDeletes.keys.toList()) {
      threadStore.pendingThreadDeletes.remove(id)?.cancel();
    }
    threadStore.openTabIds.clear();
    threadStore.threads = const <EngineThread>[];
    threadStore.activeThread = null;
    threadStore.nodes = const <EngineNode>[];
    liveTurn.clear();
    for (final id in ids) {
      try {
        await gateway.cancelActiveRun(id);
      } catch (e) {
        noteNonFatal('clear_all_cancel', e);
      }
      try {
        await gateway.deleteThread(id);
      } catch (e) {
        noteNonFatal('clear_all_delete', e);
      }
    }
    await createNewFolio();
    try {
      session.health = await gateway.getHealth();
      catalog.storageStats = await gateway.getStorageStats();
    } catch (e) {
      noteNonFatal('clear_all_stats', e);
    }
    showToast(L10nKey.toastChatsCleared);
    notify();
  }

  List<EngineThread> withoutPendingDeletes(List<EngineThread> threads) =>
      threadStore.pendingThreadDeletes.isEmpty
      ? threads
      : threads
            .where((t) => !threadStore.pendingThreadDeletes.containsKey(t.id))
            .toList();

  Future<void> _commitThreadDelete(String threadId) async {
    threadStore.pendingThreadDeletes.remove(threadId);
    try {
      await gateway.deleteThread(threadId);
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (threadStore.threads.isEmpty) {
        await createNewFolio();
      } else if (threadStore.activeThread?.id == threadId) {
        await activateThread(threadStore.threads.first);
      }
      session.health = await gateway.getHealth();
      catalog.storageStats = await gateway.getStorageStats();
      notify();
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
