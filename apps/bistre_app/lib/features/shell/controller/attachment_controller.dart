import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';

/// Manages composer attachments, staged clipboard/pasted files, inserted
/// images, and asynchronous file size metadata.
class AttachmentController {
  AttachmentController(this._folio);

  final FolioController _folio;

  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;
  MediaVoiceStore get _med => _folio.media;

  List<ComposerAttachment> get attachments =>
      _med.attachmentsFor(_ts.activeThread?.id);

  void addAttachment(ComposerAttachment item, {String? threadId}) {
    final tid = threadId ?? _ts.activeThread?.id;
    _med.addAttachmentFor(tid, item, maxAttachments: 12, maxImages: 4);
    PastedFileStaging.markAttachedFor(_folio, item.path);
    _folio.notify(StoreMask.media);
  }

  void removeAttachment(String id, {String? threadId}) {
    final tid = threadId ?? _ts.activeThread?.id;
    _med.removeAttachmentFor(tid, id);
    _folio.notify(StoreMask.media);
  }

  void reconcileStagedAttachments() {
    PastedFileStaging.reconcileOwner(
      _folio,
      () => _med.attachmentsByThread.values
          .expand((list) => list)
          .map((item) => item.path)
          .where((path) => path.isNotEmpty),
      wipeRequested: _cat.library.wipePending,
      dataDir: _ses.bootDataDir,
    );
  }

  void attachInlineFileComment(String p, String range) {
    final r = range.trim(), ref = r.isEmpty ? '@$p' : '@$p:$r';
    addAttachment(
      ComposerAttachment(
        id: 'ref_${DateTime.now().millisecondsSinceEpoch}',
        name: ref,
        mimeType: 'text/plain',
        path: p,
        inlineReference: ref,
      ),
    );
  }

  Future<void> pickComposerAttachment({
    required String title,
    required String filterLabel,
  }) async {
    final tid = _ts.activeThread?.id;
    final p = await BistreDesktopHost.pickLocalFile(
      title: title,
      filterLabel: filterLabel,
      filterSpec: kComposerAttachmentFilterSpec,
    );
    if (!_ses.disposed && p != null && p.trim().isNotEmpty) {
      attachLocalFile(p, threadId: tid);
    }
  }

  Future<String?> takeComposerPaste({
    required String textFileName,
    required String imageFileName,
  }) {
    final targetThreadId = _ts.activeThread?.id;
    return _folio.guardNullable<String>(() async {
      final copied = await _folio.runNonFatal(
        'clipboard_attachments',
        BistreDesktopHost.clipboardAttachments,
        null,
      );
      if (_ses.disposed) return null;
      if (copied != null && copied.files.isNotEmpty) {
        for (final f in copied.files) {
          attachLocalFile(f, threadId: targetThreadId);
        }
        return null;
      }
      final png = copied?.png;
      if (png != null) {
        await _stageAndAttachPasted('$imageFileName.png', png, targetThreadId);
        return null;
      }
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      if (_ses.disposed) return null;
      if (text.length <= kPasteAsFileChars) return text;
      await _stageAndAttachPasted(
        '$textFileName.txt',
        utf8.encode(text),
        targetThreadId,
      );
      return null;
    }, targetThreadId);
  }

  Future<bool> attachInsertedImage({
    required String mimeType,
    required Uint8List? bytes,
    required String imageFileName,
  }) async {
    final tid = _ts.activeThread?.id;
    final ext = validateInsertedImagePayload(
      _folio,
      mimeType: mimeType,
      bytes: bytes,
    );
    if (ext == null) return false;
    try {
      return await _stageAndAttachPasted('$imageFileName.$ext', bytes!, tid);
    } catch (e) {
      _folio.fail(e, threadId: tid);
      _folio.showToast(L10nKey.toastImageAttachFailed, tone: ToastTone.error);
      return false;
    }
  }

  Future<bool> _stageAndAttachPasted(
    String name,
    List<int> bytes,
    String? tid,
  ) async {
    final s = PastedFileStaging.forOwner(_folio, dataDir: _ses.bootDataDir);
    final w = await s.stageBytes(
      bytes,
      fileName: name,
      markPendingAttach: true,
    );
    if (_ses.disposed) {
      unawaited(s.unlink(w));
      return false;
    }
    attachLocalFile(w, threadId: tid, displayName: name);
    return true;
  }

  void attachLocalFile(String path, {String? threadId, String? displayName}) {
    final clean = path.trim();
    if (clean.isEmpty) return;
    final tid = threadId ?? _ts.activeThread?.id;
    final dn = displayName?.trim() ?? '';
    final name = dn.isNotEmpty ? dn : clean.split(RegExp(r'[/\\]')).last;
    final m = inferAttachmentFileMeta(name);
    final id =
        'att_${DateTime.now().millisecondsSinceEpoch}_${++_med.attachmentSeq}';
    addAttachment(
      ComposerAttachment(
        id: id,
        name: name,
        mimeType: m.mimeType,
        path: clean,
        isImage: m.isImage,
      ),
      threadId: tid,
    );
    unawaited(_populateAttachmentSize(id, clean, threadId: tid));
  }

  Future<void> _populateAttachmentSize(
    String id,
    String path, {
    String? threadId,
  }) => _folio.nonFatalVoid('attachment_size', () async {
    final size = await File(path).length();
    if (_ses.disposed) return;
    if (_med.updateAttachmentSizeFor(threadId, id, size)) {
      _folio.notify(StoreMask.media);
    }
  });
}
