import 'dart:async';

import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../platform/power_guard_host.dart';
import 'thread_store.dart' show ThreadStore;

export 'folio_provider_configs.dart';

enum FolioLayoutMode { bubbles, openFolio }

enum SidebarTab { assistant, chat, pinned }

enum SettingsTab {
  providers,
  assistants,
  projects,
  appearance,
  trust,
  agent,
  updates,
}

/// First-load progress of the shell.
enum BootState { loading, ready, failed }

/// What a chat's run is doing, as the sidebar shows it.
enum ThreadRunState { idle, running, awaitingApproval, doneUnread, failed }

/// Attached file or inline file-range reference held in the composer prior to send.
class ComposerAttachment {
  const ComposerAttachment({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.path,
    this.sizeBytes = 0,
    this.isImage = false,
    this.inlineReference = '',
  });

  final String id;
  final String name;
  final String mimeType;
  final String path;
  final int sizeBytes;
  final bool isImage;
  final String inlineReference;
}

/// Sibling branch coordinates for a DAG node (e.g. `1 / 2`).
class BranchSlotInfo {
  const BranchSlotInfo({
    required this.parentKey,
    required this.index,
    required this.total,
  });

  final String parentKey;
  final int index;
  final int total;
}

/// How many messages a chat opens with; longer chats load older pages on request.
const int kFeedPage = ThreadStore.kFeedPage;

/// The `kv_meta` key prefix of an assistant's opening message (core `GREETING_KEY_PREFIX`).
const String kGreetingKvPrefix = 'assistant_greeting:';

/// Most system-prompt presets kept.
const int kMaxPromptPresets = 50;

/// Longest preset name, in characters (taken from the prompt's first line).
const int kPromptPresetNameChars = 40;

/// The `kv_meta` key core reads the history limit from (core `history_limit::KEY`).
const String kHistoryLimitKvKey = 'settings.history_message_limit';

/// The `kv_meta` key the display preferences live under (core `computer_use.rs` reads it).
const String kUiPrefsKvKey = 'settings.ui_prefs';

/// The history limits Settings offers, in messages; 0 sends every message.
const List<int> kHistoryLimits = <int>[0, 10, 20, 50, 100];

/// Pasted text longer than this many characters joins the message as a text file.
const int kPasteAsFileChars = 8000;

/// Image MIME types accepted from Android soft keyboards (`InputConnection.commitContent`).
const List<String> kComposerInsertedImageMimeTypes = <String>[
  'image/png',
  'image/jpeg',
  'image/jpg',
  'image/webp',
  'image/gif',
];

const Map<String, String> kImageMimeExt = <String, String>{
  'image/png': 'png',
  'image/jpeg': 'jpg',
  'image/jpg': 'jpg',
  'image/webp': 'webp',
  'image/gif': 'gif',
};

/// Most workspace entries the `@` menu lists.
const int kMaxWorkspaceEntries = 12;

/// Longest tool output a timeline row keeps; the full output stays in the chat history.
const int kMaxToolActivityOutputChars = 16 * 1024;

/// Most tool rows kept per chat.
const int kMaxToolActivitiesPerThread = 200;

/// A saved system prompt, named by its first line.
class PromptPreset {
  const PromptPreset({required this.name, required this.text});

  final String name;
  final String text;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'text': text,
  };
}

/// The open chat's left-out messages and goal, and the side question shown beside it.
class FolioChatActionState {
  static const int maxUiLogEntries = 128;

  Set<String> excluded = const <String>{};
  EngineThreadGoal? goal;
  bool? threadPersistentOverride;
  String sideQuestion = '';
  String? sideAnswer;
  bool sideBusy = false;
  final Set<String> generatingTitleThreads = <String>{};
  final List<String> uiLogEntries = <String>[];
  String? lastDiagnosticDetail;
  List<EngineBackgroundTask> backgroundTasks = const <EngineBackgroundTask>[];
  bool dictationPaused = false;
  int dictationSeq = 0;
  Completer<bool>? dictationFallbackCompleter;
  bool liveVoiceHandsFree = false;
  bool androidKeepReadyInBackground = false;
  AndroidPowerState androidPowerState = const AndroidPowerState();
  AndroidTermuxStatus androidTermuxStatus = const AndroidTermuxStatus();
  AndroidAccessibilityStatus androidAccessibilityStatus =
      const AndroidAccessibilityStatus();
}

/// The open chat's files, Bistre's own skills, the saved prompts, and a pending erase.
class FolioLibraryState {
  String filesThreadId = '';
  List<EngineChatFile> chatFiles = const <EngineChatFile>[];
  List<EngineSkillIndex> appSkills = const <EngineSkillIndex>[];
  List<PromptPreset> presets = const <PromptPreset>[];
  bool wipePending = false;
  bool installingSkill = false;
}

/// What the Android foreground service should do.
@immutable
class AndroidServicePlan {
  const AndroidServicePlan({
    required this.run,
    required this.activeCount,
    required this.holdLocks,
    this.keepReady = false,
  });

  final bool run;
  final int activeCount;
  final bool holdLocks;
  final bool keepReady;

  @override
  bool operator ==(Object other) =>
      other is AndroidServicePlan &&
      other.run == run &&
      other.activeCount == activeCount &&
      other.holdLocks == holdLocks &&
      other.keepReady == keepReady;

  @override
  int get hashCode => Object.hash(run, activeCount, holdLocks, keepReady);
}

/// The service follows active runs, starting runs, and running background tasks, plus optional
/// quiet keep-ready mode (zero wake locks); while every active run waits for approval it keeps
/// no wake lock.
AndroidServicePlan androidServicePlan({
  required int liveRuns,
  required int waitingForApproval,
  required bool keepAwake,
  int startingRuns = 0,
  int activeBackgroundTasks = 0,
  bool keepReadyInBackground = false,
}) {
  final activeWork = liveRuns + startingRuns + activeBackgroundTasks;
  final activeRunMode = keepAwake && activeWork > 0;
  final quietKeepReady = !activeRunMode && keepReadyInBackground;
  return AndroidServicePlan(
    run: activeRunMode || quietKeepReady,
    activeCount: activeWork,
    holdLocks: activeRunMode && activeWork > waitingForApproval,
    keepReady: quietKeepReady,
  );
}
