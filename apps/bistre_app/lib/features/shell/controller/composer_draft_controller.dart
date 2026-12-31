import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/plain_preview.dart';
import '../../chat/composer/composer_context_mentions.dart';
import 'folio_controller.dart';
import 'stores/thread_workspace_helpers.dart';

typedef _PackagedDraft = ({
  String fullPrompt,
  List<EngineAttachmentInput> fileAttachments,
  List<EngineResolvedContextItem> resolvedContextItems,
  List<EngineResolvedContextItem> failedMentions,
});

/// Manages composer drafts, quotes, context mention packaging, passage
/// submission, stream cancellation, and AI-assisted next-message drafting.
class ComposerDraftController {
  ComposerDraftController(this._folio);

  final FolioController _folio;
  final ValueNotifier<bool> _submitting = ValueNotifier<bool>(false);
  bool _disposed = false;

  ValueListenable<bool> get submittingListenable => _submitting;
  bool get isSubmitting => _submitting.value;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _submitting.dispose();
  }

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  MediaVoiceStore get _med => _folio.media;

  void scheduleDraftSave(String text) {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    _folio.draftSavedState.value = false;
    _ts.draftDebounce?.cancel();
    if (text.isEmpty) {
      _ts.pendingDraft = null;
      unawaited(_persistDraftNow(tid, ''));
      return;
    }
    _ts.pendingDraft = (threadId: tid, text: text);
    _folio.wakeContextUsage();
    _ts.draftDebounce = Timer(
      const Duration(milliseconds: 220),
      () => unawaited(flushPendingDraft()),
    );
  }

  Future<void> flushPendingDraft() async {
    _ts.draftDebounce?.cancel();
    final pending = _ts.pendingDraft;
    _ts.pendingDraft = null;
    if (pending == null) return;
    await _persistDraftNow(pending.threadId, pending.text);
  }

  Future<void> _persistDraftNow(String threadId, String text) =>
      _ts.transitions.trackDraftSave(
        threadId,
        () => _folio.guardVoid(() async {
          await _gw.saveDraft(threadId, text);
          if (!_ses.disposed && _ts.activeThread?.id == threadId) {
            _folio.draftSavedState.value = text.isNotEmpty;
          }
        }),
      );

  void restoreSteeringAttachments(List<EngineNodeAttachment> items) {
    final tid = _ts.activeThread?.id;
    if (tid == null || items.isEmpty) return;
    for (final att in items) {
      _folio.attachmentController.addAttachment(
        buildSentAttachmentPreview(_folio, att),
        threadId: tid,
      );
    }
  }

  Future<_PackagedDraft?> _packageDraft(
    String threadId,
    int generation,
    String body,
    List<ComposerAttachment> threadAttachments,
  ) async {
    if (!_folio.threadActivationController.isStillOn(threadId, generation)) {
      return null;
    }
    final inlineRefs = [
      for (final a in threadAttachments)
        if (a.inlineReference.isNotEmpty) a.inlineReference,
    ];
    final fileAttachments = [
      for (final a in threadAttachments)
        if (a.inlineReference.isEmpty && a.path.isNotEmpty)
          EngineAttachmentInput(
            name: a.name,
            mimeType: a.mimeType,
            localPath: a.path,
          ),
    ];
    final mentions = parseComposerContextMentions(body);
    var resolvedContextItems = const <EngineResolvedContextItem>[];
    var failedMentions = const <EngineResolvedContextItem>[];
    if (mentions.isNotEmpty) {
      final resolved = await _folio.runNonFatal(
        'resolve_context_mentions',
        () => _gw.resolveContextMentions(threadId, mentions),
        const EngineResolveContextResponse(),
      );
      if (!_folio.threadActivationController.isStillOn(threadId, generation)) {
        return null;
      }
      final partitioned = partitionResolvedContextItems(resolved.items);
      resolvedContextItems = partitioned.attached;
      failedMentions = partitioned.failed;
    }
    final refPrefix = inlineRefs.isEmpty ? '' : '${inlineRefs.join('\n')}\n\n';
    final fullPrompt = _ts.quotedExcerpt == null
        ? '$refPrefix$body'
        : '$refPrefix${_ts.quotedExcerpt!.split('\n').map((l) => '> $l').join('\n')}\n\n$body';
    return (
      fullPrompt: fullPrompt,
      fileAttachments: fileAttachments,
      resolvedContextItems: resolvedContextItems,
      failedMentions: failedMentions,
    );
  }

  Future<bool> submitPassage(String rawText, {String lane = 'steer'}) async {
    if (_submitting.value || _disposed || _ses.disposed) return false;
    final body = rawText.trim();
    final active = _ts.activeThread;
    if (active == null) return false;
    _folio.wakeContextUsage();
    final threadAttachments = List<ComposerAttachment>.of(
      _med.attachmentsFor(active.id),
    );
    if (body.isEmpty && threadAttachments.isEmpty) return false;
    if (_folio.isSwitchingThread) return false;
    final sentAttachmentIds = <String>{for (final a in threadAttachments) a.id};
    final generation = _folio.threadEpoch;
    _submitting.value = true;
    try {
      final draft = await _packageDraft(
        active.id,
        generation,
        body,
        threadAttachments,
      );
      if (draft == null) return false;

      _ses.clearDiagnosticFor(active.id);
      if (draft.failedMentions.isNotEmpty) {
        _ses.setDiagnosticFor(
          active.id,
          'diag.context.mention_failed',
          reason: formatFailedContextMentionsNotice(draft.failedMentions),
        );
      }

      if (_folio.isThreadStreaming(active.id)) {
        return await _submitToActiveStream(
          active.id,
          generation,
          draft,
          sentAttachmentIds,
          lane: lane,
        );
      }
      return await _sendAndCommitPassage(
        active,
        generation,
        body,
        draft,
        sentAttachmentIds,
      );
    } finally {
      if (!_disposed && !_ses.disposed) {
        _submitting.value = false;
      }
    }
  }

  Future<bool> _submitToActiveStream(
    String threadId,
    int generation,
    _PackagedDraft draft,
    Set<String> sentAttachmentIds, {
    required String lane,
  }) async {
    final queued = await _folio.sessionOpsController.enqueueSteeringMessage(
      draft.fullPrompt,
      lane: lane,
      attachments: draft.fileAttachments,
      contextItems: draft.resolvedContextItems,
    );
    if (_ses.disposed) return false;
    if (queued) {
      _med.removeAttachmentsByIds(threadId, sentAttachmentIds);
      if (_folio.threadActivationController.isStillOn(threadId, generation)) {
        _ts.quotedExcerpt = null;
        _folio.draftSavedState.value = false;
      }
      _folio.notify(
        StoreMask.thread | StoreMask.media | StoreMask.sessionComposer,
      );
    } else if (draft.failedMentions.isNotEmpty) {
      _folio.notify(StoreMask.sessionComposer);
    }
    return queued;
  }

  Future<bool> _sendAndCommitPassage(
    EngineThread active,
    int generation,
    String body,
    _PackagedDraft draft,
    Set<String> sentAttachmentIds,
  ) async {
    final startGen = _ses.beginPendingRunStart(active.id, _folio.now());
    final visible = _folio.visibleBranchNodes;
    final willAutoTitle =
        visible.isEmpty &&
        (_folio.isDefaultThreadTitle(active.title) ||
            active.title.trim().isEmpty);
    if (willAutoTitle) _ts.manuallyRenamedThreads.remove(active.id);
    unawaited(_folio.hostHandoffController.syncAndroidService());
    _folio.notify(
      draft.failedMentions.isNotEmpty
          ? StoreMask.run | StoreMask.sessionComposer
          : StoreMask.run,
    );
    try {
      final parentId = visible.isEmpty ? null : visible.last.id;
      final committed = await _dispatchSend(active.id, parentId, draft);
      final renamed = willAutoTitle
          ? await _autoTitleFirstMessage(
              active.id,
              generation,
              body,
              draft.fileAttachments,
            )
          : null;
      if (_ses.disposed) return false;
      _med.removeAttachmentsByIds(active.id, sentAttachmentIds);
      _ts.bumpThreadRevision(active.id);
      if (_folio.threadActivationController.isStillOn(active.id, generation)) {
        _ts.appendOptimisticNode(committed);
        _ts.quotedExcerpt = null;
        _folio.draftSavedState.value = false;
      }
      final health = await _gw.getHealth();
      if (_ses.disposed) return false;
      final base = renamed ?? _ts.findThread(active.id) ?? active;
      final ts = committed.createdAtMs > 0
          ? committed.createdAtMs
          : _folio.now().millisecondsSinceEpoch;
      _ts.upsertThread(
        ts > base.updatedAtMs ? base.copyWith(updatedAtMs: ts) : base,
        reorder: true,
      );
      _ses.health = health;
      _folio.notify(StoreMask.thread | StoreMask.session | StoreMask.media);
      return true;
    } catch (e) {
      _ses.clearPendingRunStart(active.id, generation: startGen);
      unawaited(_folio.hostHandoffController.syncAndroidService());
      _folio.fail(e, threadId: active.id);
      return false;
    }
  }

  Future<EngineNode> _dispatchSend(
    String threadId,
    String? parentId,
    _PackagedDraft draft,
  ) {
    if (draft.resolvedContextItems.isNotEmpty) {
      return _gw.sendAndStreamReplyWithContext(
        threadId: threadId,
        parentId: parentId,
        userContent: draft.fullPrompt,
        attachments: draft.fileAttachments,
        contextItems: draft.resolvedContextItems,
      );
    }
    if (draft.fileAttachments.isNotEmpty) {
      return _gw.sendAndStreamReplyWithAttachments(
        threadId: threadId,
        parentId: parentId,
        userContent: draft.fullPrompt,
        attachments: draft.fileAttachments,
      );
    }
    return _gw.sendAndStreamReply(
      threadId: threadId,
      parentId: parentId,
      userContent: draft.fullPrompt,
    );
  }

  Future<EngineThread?> _autoTitleFirstMessage(
    String threadId,
    int generation,
    String body,
    List<EngineAttachmentInput> fileAttachments,
  ) async {
    EngineThread? renamed;
    final raw = body.isNotEmpty
        ? body
        : (fileAttachments.firstOrNull?.name ?? '');
    final shortTitle = clipText(
      raw.replaceAll(RegExp(r'\s+'), ' ').trim(),
      44,
    ).trim();
    if (shortTitle.isNotEmpty) {
      renamed = await _gw.updateThread(threadId: threadId, title: shortTitle);
      if (_folio.threadActivationController.isStillOn(threadId, generation)) {
        _ts.activeThread = renamed;
      }
    }
    if (body.isNotEmpty || fileAttachments.isNotEmpty) {
      unawaited(
        _folio.threadController.regenerateThreadTitle(
          threadId,
          quiet: true,
          respectManualRename: true,
        ),
      );
    }
    return renamed;
  }

  Future<void> cancelStreamingFor(String threadId) async {
    if (_ses.disposed) return;
    _ses.clearPendingRunStart(threadId);
    if (_ses.eventStreamDisconnected) {
      _ses.endLiveRun(threadId, now: _folio.now());
    }
    _folio.notify(StoreMask.run);
    try {
      await _gw.cancelActiveRun(threadId);
    } catch (e) {
      _ses.endLiveRun(threadId, now: _folio.now());
      _folio.fail(e, threadId: threadId);
    }
  }

  Future<void> cancelStreaming() async {
    final tid = _ts.activeThread?.id;
    if (tid != null) await cancelStreamingFor(tid);
  }

  Future<String?> draftNextMessage(String note) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return null;
    return _folio.guardNullable<String>(() async {
      final text = await _gw.draftNextMessage(
        threadId: threadId,
        note: note.trim(),
      );
      _folio.notify(StoreMask.thread);
      return text;
    });
  }

  void insertDraftText(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final nextEpoch = (_ts.draftInsert?.epoch ?? 0) + 1;
    _ts.draftInsert = (epoch: nextEpoch, text: clean);
    _folio.notify(StoreMask.thread);
  }

  ({int epoch, String text})? get draftInsert => _ts.draftInsert;

  void _setQuote(String? excerpt) {
    _ts.quotedExcerpt = excerpt;
    _folio.notify(StoreMask.thread);
  }

  void replyToPassage(String content) =>
      _setQuote(clipText(content.replaceAll(RegExp(r'\s+'), ' ').trim(), 96));

  void quoteSelectedText(String content) {
    final normalized = content.replaceAll(RegExp(r'\r\n?'), '\n').trim();
    if (normalized.isNotEmpty) _setQuote(clipText(normalized, 4000));
  }

  void clearQuote() => _setQuote(null);
}
