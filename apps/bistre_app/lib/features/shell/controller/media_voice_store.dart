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

  List<ComposerAttachment> attachments = const <ComposerAttachment>[];
  int attachmentSeq = 0;
  ComposerAttachment? playingAttachment;
  ComposerAttachment? previewingAttachment;
  EngineNode? inspectingTurnNode;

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
