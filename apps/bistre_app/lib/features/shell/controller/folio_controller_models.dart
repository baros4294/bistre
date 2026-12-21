import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import 'folio_controller_base.dart';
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
  String? presetsSourceJson;
  bool loaded = false;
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

/// Volatile provider-opaque metadata keys stripped on portable export (`A-070`, mirrors Rust
/// `bistre_storage::sanitize_portable_meta`).
const Set<String> kVolatilePortableMetaKeys = <String>{
  'server_state',
  'reasoning_blocks',
  'signature',
  'encrypted_content',
  'thought_signature',
  'redacted_thinking',
  'response_id',
  'interaction_id',
};

/// Strips volatile/provider-opaque keys from a serialized `provider_meta_json` string while
/// keeping portable thinking text, attachments, and usage (`A-070`).
String? sanitizePortableMetaJson(String? raw) {
  if (raw == null) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return null;
  }
  final scrubbed = _scrubPortableMetaValue(decoded);
  if (scrubbed == null) return null;
  return jsonEncode(scrubbed);
}

Object? _scrubPortableMetaValue(Object? value) {
  if (value is! Map<String, dynamic>) return value;
  final copy = Map<String, Object?>.of(value);
  for (final key in kVolatilePortableMetaKeys) {
    copy.remove(key);
  }
  final calls = copy['tool_calls'];
  if (calls is List<dynamic>) {
    copy['tool_calls'] = <Object?>[
      for (final item in calls)
        if (item is Map<String, dynamic>)
          (Map<String, Object?>.of(item)..remove('thought_signature'))
        else
          item,
    ];
  }
  return copy.isEmpty ? null : copy;
}

/// Scrubs volatile `provider_meta_json` fields from exported thread JSON payloads before mobile
/// clipboard copy (`A-070`). Non-JSON exports (Markdown) pass through unchanged.
String sanitizePortableExport(String content, String format) {
  if (format.toLowerCase() != 'json') return content;
  final Object? decoded;
  try {
    decoded = jsonDecode(content);
  } on FormatException {
    return content;
  }
  if (decoded is! Map<String, dynamic>) return content;
  final copy = Map<String, Object?>.of(decoded);
  _scrubNodeListInMap(copy);
  final threads = copy['threads'];
  if (threads is List<dynamic>) {
    copy['threads'] = <Object?>[
      for (final t in threads)
        if (t is Map<String, dynamic>)
          _scrubNodeListInMap(Map<String, Object?>.of(t))
        else
          t,
    ];
  }
  return const JsonEncoder.withIndent('  ').convert(copy);
}

Map<String, Object?> _scrubNodeListInMap(Map<String, Object?> container) {
  final nodes = container['nodes'];
  if (nodes is! List<dynamic>) return container;
  container['nodes'] = <Object?>[
    for (final node in nodes)
      if (node is Map<String, dynamic>) _scrubExportedNode(node) else node,
  ];
  return container;
}

Map<String, Object?> _scrubExportedNode(Map<String, dynamic> node) {
  final copy = Map<String, Object?>.of(node);
  if (!copy.containsKey('provider_meta_json')) return copy;
  final rawMeta = copy['provider_meta_json'];
  if (rawMeta is String) {
    copy['provider_meta_json'] = sanitizePortableMetaJson(rawMeta);
  } else if (rawMeta is Map<String, dynamic>) {
    copy['provider_meta_json'] = _scrubPortableMetaValue(rawMeta);
  }
  return copy;
}

/// File extension for a thread export [format] (`markdown`, `html`, or `json`).
String exportFileExtension(String format) => switch (format.toLowerCase()) {
  'json' => 'json',
  'html' => 'html',
  _ => 'md',
};

/// Localized file dialog filter label key for a thread export [format].
L10nKey exportFileFilterKey(String format) => switch (format.toLowerCase()) {
  'json' => L10nKey.fileFilterJson,
  'html' => L10nKey.fileFilterHtml,
  _ => L10nKey.fileFilterMarkdown,
};

/// Builds a safe default filename for a thread export in [format] (`markdown`, `html`, or `json`).
String defaultExportFileName(String? title, String format) {
  final ext = exportFileExtension(format);
  final safeTitle = (title ?? 'bistre-chat')
      .replaceAll(RegExp(r'[^a-zA-Z0-9_\- ]'), '')
      .trim()
      .replaceAll(' ', '-');
  return '${safeTitle.isEmpty ? 'bistre-chat' : safeTitle}.$ext';
}

/// Shared async error-handling helpers for `FolioController` mixins.
extension FolioControllerGuardExt on FolioControllerBase {
  Future<bool> guardBool(
    Future<void> Function() action, {
    String? threadId,
  }) async {
    try {
      await action();
      return true;
    } catch (e) {
      fail(e, threadId: threadId);
      return false;
    }
  }

  Future<T> guardOr<T>(T fallback, Future<T> Function() action) async {
    try {
      return await action();
    } catch (e) {
      fail(e);
      return fallback;
    }
  }

  Future<void> nonFatalVoid(
    String where,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (e) {
      noteNonFatal(where, e);
    }
  }

  Future<T> nonFatalOr<T>(
    String where,
    T fallback,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } catch (e) {
      noteNonFatal(where, e);
      return fallback;
    }
  }
}
