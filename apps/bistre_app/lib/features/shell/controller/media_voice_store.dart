import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import 'folio_controller_models.dart';

/// Standalone store for voice dictation, read-aloud TTS, Live Voice sessions,
/// composer attachments, and media preview/playback state.
class MediaVoiceStore extends ChangeNotifier {
  /// Leaf notifier for voice/dictation/read-aloud state so live transcripts never rebuild the shell.
  final ValueNotifier<int> voiceState = ValueNotifier<int>(0);

  String? speakingNodeId;
  bool dictatingActive = false;
  bool liveVoiceConnecting = false;
  String? liveVoiceSessionId;
  String liveVoiceState = 'idle';
  String? liveVoiceError;
  String liveVoiceTranscript = '';
  bool liveVoiceTranscriptIsUser = false;

  static const String _kFallbackThreadKey = '__none__';

  final Map<String, List<ComposerAttachment>> attachmentsByThread =
      <String, List<ComposerAttachment>>{};
  int attachmentSeq = 0;
  ComposerAttachment? playingAttachment;
  ComposerAttachment? previewingAttachment;
  EngineNode? inspectingTurnNode;

  static String _keyOf(String? threadId) =>
      (threadId == null || threadId.isEmpty) ? _kFallbackThreadKey : threadId;

  List<ComposerAttachment> attachmentsFor(String? threadId) =>
      attachmentsByThread[_keyOf(threadId)] ?? const <ComposerAttachment>[];

  void addAttachmentFor(
    String? threadId,
    ComposerAttachment item, {
    required int maxAttachments,
    required int maxImages,
  }) {
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key] ?? const <ComposerAttachment>[];
    if (current.length >= maxAttachments) return;
    if (item.isImage && current.where((a) => a.isImage).length >= maxImages) {
      final trimmed = List<ComposerAttachment>.of(current);
      final oldestImageIdx = trimmed.indexWhere((a) => a.isImage);
      if (oldestImageIdx >= 0) trimmed.removeAt(oldestImageIdx);
      trimmed.add(item);
      attachmentsByThread[key] = trimmed;
    } else {
      attachmentsByThread[key] = <ComposerAttachment>[...current, item];
    }
  }

  void removeAttachmentFor(String? threadId, String id) {
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key];
    if (current == null) return;
    final next = current.where((a) => a.id != id).toList(growable: false);
    if (next.isEmpty) {
      attachmentsByThread.remove(key);
    } else {
      attachmentsByThread[key] = next;
    }
  }

  void clearAttachmentsFor(String? threadId) {
    attachmentsByThread.remove(_keyOf(threadId));
  }

  bool updateAttachmentSizeFor(String? threadId, String id, int size) {
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key];
    if (current == null) return false;
    final idx = current.indexWhere((a) => a.id == id);
    if (idx < 0 || current[idx].sizeBytes == size) return false;
    final cur = current[idx];
    final next = List<ComposerAttachment>.of(current);
    next[idx] = ComposerAttachment(
      id: cur.id,
      name: cur.name,
      mimeType: cur.mimeType,
      path: cur.path,
      sizeBytes: size,
      isImage: cur.isImage,
    );
    attachmentsByThread[key] = next;
    return true;
  }

  bool _disposed = false;

  void notifyVoice() {
    if (_disposed) return;
    voiceState.value++;
  }

  void notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    voiceState.dispose();
    super.dispose();
  }
}
