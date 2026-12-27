import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, ValueNotifier, VoidCallback;

import '../../../bridge/bistre_engine.dart';
import '../../../platform/desktop_host.dart';
import 'folio_controller_models.dart';

/// Standalone store for voice dictation, read-aloud TTS, Live Voice sessions,
/// composer attachments, and media preview/playback state.
class MediaVoiceStore extends ChangeNotifier {
  /// Leaf notifiers for read-aloud TTS, voice controls, and Live Voice captions.
  final speakingNodeIdNotifier = ValueNotifier<String?>(null);
  final voiceControlsState = ValueNotifier<int>(0);
  final liveVoiceTranscriptNotifier = ValueNotifier<int>(0);

  String? liveVoiceSessionId, liveVoiceError;
  bool dictatingActive = false, liveVoiceConnecting = false;
  String liveVoiceState = 'idle', liveVoiceTranscript = '';
  bool liveVoiceTranscriptIsUser = false;

  String? get speakingNodeId => speakingNodeIdNotifier.value;
  set speakingNodeId(String? value) {
    if (!_disposed) speakingNodeIdNotifier.value = value;
  }

  static const String _kFallbackThreadKey = '__none__';

  final Map<String, List<ComposerAttachment>> attachmentsByThread =
      <String, List<ComposerAttachment>>{};
  int attachmentSeq = 0;
  ComposerAttachment? playingAttachment, previewingAttachment;
  List<ComposerAttachment> previewingAttachments = const [];
  int previewingAttachmentIndex = 0;
  EngineNode? inspectingTurnNode;

  static String _keyOf(String? threadId) =>
      (threadId == null || threadId.isEmpty) ? _kFallbackThreadKey : threadId;

  List<ComposerAttachment> attachmentsFor(String? threadId) =>
      attachmentsByThread[_keyOf(threadId)] ?? const [];

  void addAttachmentFor(
    String? threadId,
    ComposerAttachment item, {
    required int maxAttachments,
    required int maxImages,
  }) {
    final key = _keyOf(threadId);
    final current = attachmentsByThread[key] ?? const [];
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

  void clearAttachmentsFor(String? threadId) =>
      attachmentsByThread.remove(_keyOf(threadId));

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

  void notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    speakingNodeIdNotifier.dispose();
    voiceControlsState.dispose();
    liveVoiceTranscriptNotifier.dispose();
    super.dispose();
  }
}

/// Captures 16 kHz 16-bit mono PCM chunks from the host microphone until [done]
/// completes or the 30-second cap is reached. Returns `null` if mic startup fails,
/// empty bytes if cancelled without transcription, or captured PCM bytes otherwise.
Future<Uint8List?> captureDictationMicPcm({
  required Completer<bool> done,
  required bool Function() isActive,
  required VoidCallback onCleared,
  int maxBytes = 16000 * 2 * 30,
}) async {
  final pcm = BytesBuilder(copy: false);
  BistreDesktopHost.attachMicPcmListener((pcmBase64) {
    if (!isActive() || done.isCompleted) return;
    try {
      final chunk = base64Decode(pcmBase64);
      final remaining = maxBytes - pcm.length;
      if (remaining > 0) {
        pcm.add(
          chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
        );
      }
      if (pcm.length >= maxBytes && !done.isCompleted) done.complete(true);
    } on FormatException {
      // Ignore malformed PCM chunk.
    }
  });
  void clear() {
    BistreDesktopHost.detachMicPcmListener();
    onCleared();
  }

  if (!await BistreDesktopHost.startMicCapture()) {
    clear();
    return null;
  }
  final timeout = Timer(const Duration(seconds: 30), () {
    if (!done.isCompleted) done.complete(true);
  });
  final shouldTranscribe = await done.future;
  timeout.cancel();
  clear();
  await BistreDesktopHost.stopMicCapture();
  return shouldTranscribe ? pcm.takeBytes() : Uint8List(0);
}
