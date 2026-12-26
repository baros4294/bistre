import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/async_panel_state.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart' show BistreDesktopHost;
import '../../../platform/power_guard_host.dart';
import 'folio_controller_base.dart';
import 'thread_store.dart' show ThreadStore;

export 'folio_provider_configs.dart';

enum SidebarTab {
  assistant,
  chat,
  pinned;

  static SidebarTab fromStorage(Object? raw) => switch (raw) {
    'assistant' => SidebarTab.assistant,
    'pinned' => SidebarTab.pinned,
    _ => SidebarTab.chat,
  };
}

/// Active tab inside the unified right-side Workbench dock.
enum WorkbenchTab { work, files }

/// Active file diff shown full-height inside `SplitSecondaryPane`.
@immutable
class SplitDiffTarget {
  const SplitDiffTarget({
    required this.filePath,
    required this.diffText,
    this.callId = '',
    this.checkpointId,
    this.addedLines = 0,
    this.removedLines = 0,
  });

  final String filePath, diffText, callId;
  final String? checkpointId;
  final int addedLines, removedLines;

  @override
  bool operator ==(Object other) =>
      other is SplitDiffTarget &&
      other.filePath == filePath &&
      other.diffText == diffText &&
      other.callId == callId &&
      other.checkpointId == checkpointId &&
      other.addedLines == addedLines &&
      other.removedLines == removedLines;

  @override
  int get hashCode => Object.hash(
    filePath,
    diffText,
    callId,
    checkpointId,
    addedLines,
    removedLines,
  );
}

enum SettingsTab {
  general,
  appearance,
  providers,
  defaultModels,
  trust,
  agent,
  data,
}

/// First-load progress of the shell.
enum BootState { loading, ready, failed }

/// Structured failure captured during manual MCP discovery in Settings > Agent.
typedef McpDiscoveryFailure = ({
  String diagnosticKey,
  String? detail,
  String? reason,
});

/// Result of a manual MCP server discovery attempt (report or scoped failure).
typedef McpDiscoveryOutcome = ({
  EngineMcpDiscoveryReport? report,
  McpDiscoveryFailure? failure,
});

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

  final String id, name, mimeType, path, inlineReference;
  final int sizeBytes;
  final bool isImage;
}

/// Sibling branch coordinates for a DAG node (e.g. `1 / 2`).
class BranchSlotInfo {
  const BranchSlotInfo({
    required this.parentKey,
    required this.index,
    required this.total,
  });

  final String parentKey;
  final int index, total;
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

/// Most workspace entries the `@` menu indexes across mounted roots and subdirectories.
const int kMaxWorkspaceEntries = 200;

/// Longest tool output a timeline row keeps; the full output stays in the chat history.
const int kMaxToolActivityOutputChars = 16 * 1024;

/// Longest tool arguments JSON kept per timeline row.
const int kMaxToolActivityArgsChars = 8 * 1024;

/// Longest unified diff kept per timeline row.
const int kMaxToolActivityDiffChars = 32 * 1024;

/// Most tool rows kept per chat.
const int kMaxToolActivitiesPerThread = 200;

/// Most completed non-active chats whose tool timelines stay cached in memory.
const int kMaxRetainedToolActivityThreads = 4;

/// A saved system prompt, named by its first line.
class PromptPreset {
  const PromptPreset({required this.name, required this.text, this.id = ''});

  final String id, name, text;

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
  String? sideAnswer, lastDiagnosticDetail;
  bool sideBusy = false, dictationPaused = false, liveVoiceHandsFree = false;
  bool androidKeepReadyInBackground = false;
  final Set<String> generatingTitleThreads = <String>{};
  final List<String> uiLogEntries = <String>[];
  List<EngineBackgroundTask> backgroundTasks = const <EngineBackgroundTask>[];
  int dictationSeq = 0;
  Completer<bool>? dictationFallbackCompleter;
  AndroidPowerState androidPowerState = const AndroidPowerState();
  AndroidTermuxStatus androidTermuxStatus = const AndroidTermuxStatus();
  var androidAccessibilityStatus = const AndroidAccessibilityStatus();
}

/// The open chat's files, Bistre's own skills, the saved prompts, and a pending erase.
class FolioLibraryState {
  final chatFilesSlot = AsyncLoadSlot(), checkpointsSlot = AsyncLoadSlot();
  List<EngineChatFile> chatFiles = const <EngineChatFile>[];
  List<EngineSkillIndex> appSkills = const <EngineSkillIndex>[];
  List<EnginePromptTemplate> promptTemplates = const <EnginePromptTemplate>[];
  List<PromptPreset> presets = const <PromptPreset>[];
  String? presetsSourceJson;
  bool loaded = false, promptsLoaded = false, wipePending = false;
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
    this.needsMic = false,
    this.needsMediaPlayback = false,
  });

  final bool run, holdLocks, keepReady, needsMic, needsMediaPlayback;
  final int activeCount;

  Object get _key =>
      (run, activeCount, holdLocks, keepReady, needsMic, needsMediaPlayback);

  @override
  bool operator ==(Object other) =>
      other is AndroidServicePlan && other._key == _key;

  @override
  int get hashCode => _key.hashCode;
}

/// The service follows active runs, starting runs, active voice/TTS media, and running background
/// tasks, plus optional quiet keep-ready mode (zero wake locks); while every active run waits for
/// approval it keeps no wake lock.
AndroidServicePlan androidServicePlan({
  required int liveRuns,
  required int waitingForApproval,
  required bool keepAwake,
  int startingRuns = 0,
  int activeBackgroundTasks = 0,
  bool keepReadyInBackground = false,
  bool dictatingActive = false,
  bool liveVoiceActive = false,
  bool liveVoiceConnecting = false,
  bool speakingActive = false,
}) {
  final needsMic = dictatingActive || liveVoiceActive || liveVoiceConnecting;
  final needsMediaPlayback =
      speakingActive || liveVoiceActive || liveVoiceConnecting;
  final activeMedia = needsMic || needsMediaPlayback;
  final activeWork = liveRuns + startingRuns + activeBackgroundTasks;
  final activeRunMode = (keepAwake && activeWork > 0) || activeMedia;
  final quietKeepReady = !activeRunMode && keepReadyInBackground;
  return AndroidServicePlan(
    run: activeRunMode || quietKeepReady,
    activeCount: activeWork > 0 ? activeWork : (activeMedia ? 1 : 0),
    holdLocks: (keepAwake && activeWork > waitingForApproval) || activeMedia,
    keepReady: quietKeepReady,
    needsMic: needsMic,
    needsMediaPlayback: needsMediaPlayback,
  );
}

/// Volatile provider-opaque metadata keys stripped on portable export (mirrors Rust
/// `bistre_storage::sanitize_portable_meta`).
final Set<String> kVolatilePortableMetaKeys =
    'server_state reasoning_blocks signature encrypted_content '
            'thought_signature redacted_thinking response_id interaction_id'
        .split(' ')
        .toSet();

/// Strips volatile/provider-opaque keys from a serialized `provider_meta_json` string while
/// keeping portable thinking text, attachments, and usage.
String? sanitizePortableMetaJson(String? raw) {
  final decoded = tryDecodeJson(raw);
  final scrubbed = decoded == null ? null : _scrubPortableMetaValue(decoded);
  return scrubbed == null ? null : jsonEncode(scrubbed);
}

Object? tryDecodeJson(String? raw, [void Function(Object error)? onError]) {
  if (raw == null || raw.trim().isEmpty) return null;
  try {
    return jsonDecode(raw);
  } on FormatException catch (e) {
    onError?.call(e);
    return null;
  }
}

Map<String, Object?>? tryDecodeJsonMap(
  String? raw, [
  void Function(Object error)? onError,
]) => switch (tryDecodeJson(raw, onError)) {
  final Map<String, Object?> m => m,
  _ => null,
};

Object? _scrubPortableMetaValue(Object? value) {
  if (value is! Map<String, dynamic>) return value;
  final copy = Map<String, Object?>.of(value)
    ..removeWhere((k, _) => kVolatilePortableMetaKeys.contains(k));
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
/// clipboard copy. Non-JSON exports (Markdown) pass through unchanged.
String sanitizePortableExport(String content, String format) {
  if (format.toLowerCase() != 'json') return content;
  final decoded = tryDecodeJson(content);
  if (decoded is! Map<String, dynamic>) return content;
  final copy = _scrubNodeListInMap(Map<String, Object?>.of(decoded));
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
  final s = (title ?? 'bistre-chat')
      .replaceAll(RegExp(r'[^a-zA-Z0-9_\- ]'), '')
      .trim()
      .replaceAll(' ', '-');
  return '${s.isEmpty ? 'bistre-chat' : s}.${exportFileExtension(format)}';
}

/// Shared async error-handling helpers for `FolioController` mixins.
extension FolioControllerGuardExt on FolioControllerBase {
  void notifyDesktopAlert(
    String kind,
    String threadId, {
    String? key,
    String? detail,
  }) {
    if (kind == 'failure' &&
        !BistreDesktopHost.claimFailureAlert(threadId, key ?? ''))
      return;
    final title =
        threadStore.findThread(threadId)?.title ??
        threadStore.defaultThreadTitle;
    unawaited(
      BistreDesktopHost.notifyIfUnfocused(
        body: BistreDesktopHost.formatDesktopAlertBody(
          kind: kind,
          threadTitle: title,
          masked: prefs.settings.maskWindowTitleAndNotifications,
          detail: detail,
        ),
        playSound: prefs.uiPrefs.desktopNotifySound,
        urgency: kind == 'complete' ? 'normal' : 'critical',
        threadId: threadId,
        shouldSkip: () => session.disposed,
      ),
    );
  }

  Future<bool> guardBool(Future<void> Function() action, {String? threadId}) =>
      guardOr<bool>(false, () async {
        await action();
        if (!session.disposed &&
            prefs.settingsOpen &&
            (threadId?.isEmpty ?? true)) {
          clearSettingsDiagnostic();
        }
        return true;
      }, threadId: threadId);

  Future<T> guardOr<T>(
    T fallback,
    Future<T> Function() action, {
    String? threadId,
  }) async {
    try {
      return await action();
    } catch (e) {
      fail(e, threadId: threadId);
      return fallback;
    }
  }
}
