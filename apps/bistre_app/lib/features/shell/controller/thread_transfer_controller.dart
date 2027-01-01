import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host_helpers.dart' show invokeChannelBool;
import '../../../platform/host_bridge.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../../platform/target_platform.dart';
import '../../chat/audio/audio_playback_session.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart';

/// Outcome of a cross-platform save-file flow ([BistreFileTransferHost.saveFileWith]).
enum SaveFileResult { cancelled, saved, writeFailed, commitFailed }

/// Coordinates local file exports across Windows, Linux, and Android SAF.
class BistreFileTransferHost {
  static const MethodChannel _channel = MethodChannel('bistre/desktop_host');

  @visibleForTesting
  static bool? requireSafCommitOverride;

  static bool get _requiresSafCommit =>
      !kExcludeAndroidHost && (requireSafCommitOverride ?? kTargetIsAndroid);

  static Future<bool> commitSavedFile(String path) async =>
      !_requiresSafCommit ||
      await invokeChannelBool(_channel, 'commitSavedFile', <String, Object?>{
        'path': path,
      });

  static Future<void> discardSavedFile(String path) async {
    if (_requiresSafCommit) {
      await invokeChannelBool(_channel, 'discardSavedFile', <String, Object?>{
        'path': path,
      });
    }
  }

  static Future<SaveFileResult> saveFileWith({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
    required Future<bool> Function(String destPath) writeToPath,
  }) async {
    final chosen = await BistreHostBridge.saveLocalFile(
      title: title,
      defaultName: defaultName,
      filterLabel: filterLabel,
      filterSpec: filterSpec,
    );
    if (chosen == null || chosen.isEmpty) return SaveFileResult.cancelled;
    var wrote = false;
    try {
      wrote = await writeToPath(chosen);
    } on Object catch (e) {
      debugPrint('[bistre] non-fatal save_file_write: $e');
    }
    if (!wrote) {
      await discardSavedFile(chosen);
      return SaveFileResult.writeFailed;
    }
    return await commitSavedFile(chosen)
        ? SaveFileResult.saved
        : SaveFileResult.commitFailed;
  }
}

/// Manages thread export, import, backup, file transfer, attachment/media
/// viewer actions, and turn details inspection.
class ThreadTransferController {
  ThreadTransferController(this._folio);

  final FolioController _folio;
  final AudioPlaybackSession audioSession = AudioPlaybackSession();

  void dispose() => audioSession.dispose();

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  CatalogStore get _cat => _folio.catalog;
  MediaVoiceStore get _med => _folio.media;

  String sentAttachmentPath(EngineNodeAttachment attachment) =>
      resolveSentAttachmentPath(_folio, attachment);

  void openSentAttachment(
    EngineNodeAttachment attachment, {
    List<EngineNodeAttachment>? siblings,
  }) {
    final resolvedSiblings = siblings ?? _siblingsForSentAttachment(attachment);
    if (resolvedSiblings.length <= 1) {
      openAttachmentPreview(buildSentAttachmentPreview(_folio, attachment));
      return;
    }
    final items = <ComposerAttachment>[
      for (final item in resolvedSiblings)
        buildSentAttachmentPreview(_folio, item),
    ];
    final idx = resolvedSiblings.indexWhere(
      (item) =>
          item.blobRelPath == attachment.blobRelPath &&
          item.name == attachment.name,
    );
    final selected = idx >= 0 ? items[idx] : items.first;
    openAttachmentPreview(selected, siblings: items);
  }

  List<EngineNodeAttachment> _siblingsForSentAttachment(
    EngineNodeAttachment attachment,
  ) {
    for (final node in _ts.visibleBranchNodes) {
      if (node.attachments.length > 1 &&
          node.attachments.any(
            (EngineNodeAttachment item) =>
                item.blobRelPath == attachment.blobRelPath &&
                item.name == attachment.name,
          )) {
        return node.attachments;
      }
    }
    return <EngineNodeAttachment>[attachment];
  }

  void _setMedia(void Function() fn) {
    fn();
    _folio.notify(StoreMask.media);
  }

  void openAttachmentPreview(
    ComposerAttachment a, {
    List<ComposerAttachment>? siblings,
  }) => _setMedia(() {
    final list = siblings != null && siblings.isNotEmpty
        ? List<ComposerAttachment>.unmodifiable(siblings)
        : <ComposerAttachment>[a];
    final idx = list.indexWhere((item) => item.id == a.id);
    _med.previewingAttachments = list;
    _med.previewingAttachmentIndex = idx >= 0 ? idx : 0;
    _med.previewingAttachment = list[_med.previewingAttachmentIndex];
  });

  void selectPreviewAttachment(int index) {
    final list = _med.previewingAttachments;
    if (index < 0 || index >= list.length) return;
    if (_med.previewingAttachmentIndex == index &&
        _med.previewingAttachment?.id == list[index].id) {
      return;
    }
    _setMedia(() {
      _med.previewingAttachmentIndex = index;
      _med.previewingAttachment = list[index];
    });
  }

  void closeAttachmentPreview() => _med.previewingAttachment != null
      ? _setMedia(() {
          _med.previewingAttachment = null;
          _med.previewingAttachments = const [];
          _med.previewingAttachmentIndex = 0;
        })
      : null;

  void openTurnDetails(EngineNode node) =>
      _setMedia(() => _med.inspectingTurnNode = node);

  void closeTurnDetails() => _med.inspectingTurnNode != null
      ? _setMedia(() => _med.inspectingTurnNode = null)
      : null;

  bool canOpenFolderOf(ComposerAttachment attachment) =>
      attachment.path.isNotEmpty && (Platform.isWindows || Platform.isLinux);

  Future<void> openFolderOf(ComposerAttachment attachment) =>
      BistreHostBridge.openFolder(File(attachment.path).parent.path);

  bool canOpenInAppOf(ComposerAttachment attachment) =>
      BistreHostBridge.canOpenFiles &&
      attachment.path.isNotEmpty &&
      !BistreHostBridge.blockedOpenExtensions.contains(
        _extensionOf(attachment.name),
      );

  Future<void> openInAppOf(ComposerAttachment attachment) async {
    if (!await BistreHostBridge.openFile(attachment.path)) {
      _folio.showToast(L10nKey.viewerOpenFailed, tone: ToastTone.error);
    }
  }

  bool canSaveCopyOf(ComposerAttachment attachment) =>
      BistreHostBridge.canSaveFiles && attachment.path.isNotEmpty;

  bool canCopyPictureOf(ComposerAttachment attachment) =>
      BistreHostBridge.canCopyPictures &&
      attachment.path.isNotEmpty &&
      attachment.mimeType.startsWith('image/') &&
      attachment.mimeType != 'image/svg+xml';

  Future<void> saveCopyOf(ComposerAttachment attachment, String title) async {
    final ext = _extensionOf(attachment.name);
    await saveFileWithOutcome(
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

  Future<void> copyPictureOf(ComposerAttachment attachment) async {
    final ok = await _folio.runNonFatal(
      'copy_picture',
      () => BistreHostBridge.copyPicture(attachment.path),
      false,
    );
    _folio.showToast(
      ok ? L10nKey.toastCopied : L10nKey.viewerCopyFailed,
      tone: ok ? ToastTone.ok : ToastTone.error,
    );
  }

  bool canPlayOf(ComposerAttachment attachment) =>
      (Platform.isWindows || Platform.isAndroid || Platform.isLinux) &&
      attachment.path.isNotEmpty &&
      (attachment.mimeType.startsWith('audio/') ||
          attachment.mimeType.startsWith('video/'));

  Future<void> playOf(ComposerAttachment attachment) async {
    _med.playingAttachment = attachment;
    final started = await BistreHostBridge.playMediaFile(
      path: attachment.path,
      title: attachment.name,
      video: attachment.mimeType.startsWith('video/'),
    );
    if (!started) await openInAppOf(attachment);
  }

  void onMediaPlaybackProgress(HostMediaPlaybackProgress progress) =>
      audioSession.handleHostProgress(progress);

  void onMediaPlaybackCompleted([int durationMs = 0]) =>
      audioSession.handleHostCompleted(durationMs);

  void onMediaPlaybackFailed([String? detail]) {
    if (audioSession.activeTrackId != null) {
      audioSession.handleHostFailed(detail);
      return;
    }
    final attachment = _med.playingAttachment;
    _med.playingAttachment = null;
    if (attachment != null && attachment.mimeType.startsWith('video/')) {
      unawaited(openInAppOf(attachment));
    }
  }

  Future<void> stopPlayback() async {
    if (audioSession.activeTrackId != null) {
      await audioSession.stopAll();
      return;
    }
    await BistreHostBridge.stopAudioPlayback();
  }

  Future<void> saveFileWithOutcome({
    required String title,
    required String defaultName,
    required String filterLabel,
    required String filterSpec,
    String? op,
    Future<void> Function(String path)? write,
    Future<bool> Function(String path)? writeToPath,
    required L10nKey okKey,
    ToastTone okTone = ToastTone.info,
    String? failDiag,
  }) async {
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: title,
      defaultName: defaultName,
      filterLabel: filterLabel,
      filterSpec: filterSpec,
      writeToPath:
          writeToPath ??
          (path) => _folio.runNonFatal(op!, () async {
            await write!(path);
            return true;
          }, false),
    );
    switch (outcome) {
      case SaveFileResult.saved:
        _folio.showToast(okKey, tone: okTone);
      case SaveFileResult.cancelled:
        break;
      case SaveFileResult.writeFailed when writeToPath != null:
        break;
      case SaveFileResult.writeFailed:
      case SaveFileResult.commitFailed:
        if (failDiag != null) _ses.lastDiagnosticKey = failDiag;
        _folio.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
        if (failDiag != null) _folio.notify(StoreMask.session);
    }
  }

  Future<void> saveCodeBlock(
    String code,
    String language, {
    required String saveTitle,
  }) async {
    final lang = language.trim().toLowerCase();
    final ext = RegExp(r'^[a-z0-9]{1,8}$').hasMatch(lang) ? lang : 'txt';
    if (!BistreHostBridge.canSaveFiles) return _folio.copyText(code);
    await saveFileWithOutcome(
      title: saveTitle,
      defaultName: 'snippet.$ext',
      filterLabel: saveTitle,
      filterSpec: '*.$ext',
      op: 'save_code_block',
      write: (path) => File(path).writeAsString(code, flush: true),
      okKey: L10nKey.toastSettingsSaved,
    );
  }

  Future<String?> exportActiveThread(
    String format, {
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) async {
    final tid = _ts.activeThread?.id;
    return tid == null
        ? null
        : _folio.guardNullable(
            () => _gw.exportThread(
              threadId: tid,
              format: format,
              branchScope: branchScope,
              includeThinking: includeThinking,
              includeTools: includeTools,
            ),
          );
  }

  Future<void> copyExportedThreadToClipboard(String content) async {
    await Clipboard.setData(ClipboardData(text: content));
    _folio.showToast(L10nKey.toastExported);
  }

  Future<void> exportActiveThreadToFileOrClipboard(
    String format, {
    required String saveTitle,
    String? filterLabel,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  }) async {
    final content = await exportActiveThread(
      format,
      branchScope: branchScope,
      includeThinking: includeThinking,
      includeTools: includeTools,
    );
    if (content == null) return;
    final ext = exportFileExtension(format);
    if (!BistreHostBridge.canSaveFiles) {
      return copyExportedThreadToClipboard(content);
    }
    await saveFileWithOutcome(
      title: saveTitle,
      defaultName: defaultExportFileName(_ts.activeThread?.title, format),
      filterLabel: filterLabel ?? ext.toUpperCase(),
      filterSpec: '*.$ext',
      op: 'export_active_thread',
      write: (chosen) => File(chosen).writeAsString(content),
      okKey: L10nKey.toastExported,
      failDiag: 'diag.export.failed',
    );
  }

  Future<bool> exportChatsZip(String destPath, {bool notifySuccess = true}) =>
      guardControllerBoolToast(
        _folio,
        () => _gw.exportChatsZip(destPath),
        notifySuccess ? L10nKey.toastExported : null,
      );

  Future<void> importChatsZip(String srcPath) =>
      guardControllerBoolToast(_folio, () async {
        await _gw.importChatsZip(srcPath);
        _ts.threads = await _gw.listThreads();
        _cat.storageStats = await _gw.getStorageStats();
        _folio.notify(StoreMask.thread | StoreMask.catalog);
      }, L10nKey.toastImported);

  Future<int> importThreadsFromFile(String filePath) =>
      guardControllerToastOr<int>(_folio, 0, () async {
        final raw = await readFileStringCapped(
          File(filePath),
          kMaxImportJsonBytes,
        );
        final count = await _gw.importThreadsJson(raw);
        _ts.threads = await _gw.listThreads();
        await refreshStorageHealth(_folio);
        _folio.showToast(L10nKey.toastImported);
        _folio.notify(StoreMask.thread | StoreMask.session | StoreMask.catalog);
        return count;
      });

  Future<void> openDataFolder() async {
    final dir = _cat.storageStats?.dataDir ?? '';
    if (dir.isNotEmpty) await BistreHostBridge.openFolder(dir);
  }

  Future<bool> backupDatabaseTo(String destPath, {bool notifySuccess = true}) =>
      guardControllerBoolToast(
        _folio,
        () => _gw.backupDatabase(destPath),
        notifySuccess ? L10nKey.toastBackupSaved : null,
      );
}

String _extensionOf(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
}
