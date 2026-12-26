import 'dart:convert' show jsonDecode, jsonEncode;

import 'package:flutter/foundation.dart' show immutable, listEquals;

import 'api.dart'
    show
        shellReducerCreateOrNull,
        shellReducerDestroyIfAvailable,
        shellReducerDispatchJsonOrNull,
        shellReducerSnapshotJsonOrNull;

typedef _J = Map<String, Object?>;

/// Slice bitmask constants mirrored from `bistre_protocol::shell_state`.
abstract final class ShellSliceMask {
  static const int header = 1 << 0;
  static const int sidebar = 1 << 1;
  static const int sidebarList = 1 << 2;
  static const int feed = 1 << 3;
  static const int composer = 1 << 4;
  static const int workspace = 1 << 5;
  static const int panes = 1 << 6;
  static const int modal = 1 << 7;
  static const int settings = 1 << 8;
  static const int windowTitle = 1 << 9;
  static const int modelPicker = 1 << 10;
  static const int appearance = 1 << 11;
  static const int contextUsage = 1 << 12;
  static const int all = (1 << 13) - 1;
}

/// Rust-parsed diagnostic banner payload.
@immutable
final class ShellDiagnostic {
  const ShellDiagnostic({required this.key, this.detail, this.reason});

  final String key;
  final String? detail, reason;

  factory ShellDiagnostic.fromJson(_J j) => ShellDiagnostic(
    key: j['diagnostic_key'] as String? ?? 'diag.internal.error',
    detail: j['detail'] as String?,
    reason: j['reason'] as String?,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellDiagnostic &&
          key == other.key &&
          detail == other.detail &&
          reason == other.reason;

  @override
  int get hashCode => Object.hash(key, detail, reason);
}

/// Rust-projected retry backoff state for the active thread.
@immutable
final class ShellBackoff {
  const ShellBackoff({this.retryAtMs, this.attempt, this.reasonDetail});

  final int? retryAtMs, attempt;
  final String? reasonDetail;

  DateTime? get retryAt => retryAtMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(retryAtMs!);

  factory ShellBackoff.fromJson(_J j) => ShellBackoff(
    retryAtMs: (j['retry_at_ms'] as num?)?.toInt(),
    attempt: (j['attempt'] as num?)?.toInt(),
    reasonDetail: j['reason_detail'] as String?,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellBackoff &&
          retryAtMs == other.retryAtMs &&
          attempt == other.attempt &&
          reasonDetail == other.reasonDetail;

  @override
  int get hashCode => Object.hash(retryAtMs, attempt, reasonDetail);
}

/// Rust-projected composer readiness and active model capabilities.
@immutable
final class ShellComposerReadiness {
  const ShellComposerReadiness({
    this.hasConfiguredProvider = false,
    this.canSubmit = false,
    this.isStreaming = false,
    this.isSwitchingThread = false,
    this.activeThreadMode = 'act',
    this.pendingSteeringCount = 0,
    this.hasActiveDiagnostic = false,
    this.hasActiveBackoff = false,
    this.supportsVision = false,
    this.supportsTools = false,
    this.supportsThinking = false,
    this.activeContextLimit,
  });

  final bool hasConfiguredProvider, canSubmit, isStreaming, isSwitchingThread;
  final bool hasActiveDiagnostic, hasActiveBackoff;
  final bool supportsVision, supportsTools, supportsThinking;
  final String activeThreadMode;
  final int pendingSteeringCount;
  final int? activeContextLimit;

  factory ShellComposerReadiness.fromJson(_J j) => ShellComposerReadiness(
    hasConfiguredProvider: j['has_configured_provider'] as bool? ?? false,
    canSubmit: j['can_submit'] as bool? ?? false,
    isStreaming: j['is_streaming'] as bool? ?? false,
    isSwitchingThread: j['is_switching_thread'] as bool? ?? false,
    activeThreadMode: j['active_thread_mode'] as String? ?? 'act',
    pendingSteeringCount: (j['pending_steering_count'] as num?)?.toInt() ?? 0,
    hasActiveDiagnostic: j['has_active_diagnostic'] as bool? ?? false,
    hasActiveBackoff: j['has_active_backoff'] as bool? ?? false,
    supportsVision: j['supports_vision'] as bool? ?? false,
    supportsTools: j['supports_tools'] as bool? ?? false,
    supportsThinking: j['supports_thinking'] as bool? ?? false,
    activeContextLimit: (j['active_context_limit'] as num?)?.toInt(),
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellComposerReadiness &&
          hasConfiguredProvider == other.hasConfiguredProvider &&
          canSubmit == other.canSubmit &&
          isStreaming == other.isStreaming &&
          isSwitchingThread == other.isSwitchingThread &&
          activeThreadMode == other.activeThreadMode &&
          pendingSteeringCount == other.pendingSteeringCount &&
          hasActiveDiagnostic == other.hasActiveDiagnostic &&
          hasActiveBackoff == other.hasActiveBackoff &&
          supportsVision == other.supportsVision &&
          supportsTools == other.supportsTools &&
          supportsThinking == other.supportsThinking &&
          activeContextLimit == other.activeContextLimit;

  @override
  int get hashCode => Object.hash(
    hasConfiguredProvider,
    canSubmit,
    isStreaming,
    isSwitchingThread,
    activeThreadMode,
    pendingSteeringCount,
    hasActiveDiagnostic,
    hasActiveBackoff,
    supportsVision,
    supportsTools,
    supportsThinking,
    activeContextLimit,
  );
}

/// Rust-projected sidebar view state (canonical thread ordering and filters).
@immutable
final class ShellSidebarView {
  const ShellSidebarView({
    this.sidebarOpen = true,
    this.sidebarTab = 'chat',
    this.filterQuery = '',
    this.orderedThreadIds = const <String>[],
    this.filteredThreadIds = const <String>[],
    this.pinnedThreadIds = const <String>[],
    this.filteredPinnedNodeIds = const <String>[],
    this.filteredAssistantIds = const <String>[],
  });

  final bool sidebarOpen;
  final String sidebarTab, filterQuery;
  final List<String> orderedThreadIds, filteredThreadIds, pinnedThreadIds;
  final List<String> filteredPinnedNodeIds, filteredAssistantIds;

  factory ShellSidebarView.fromJson(_J j) => ShellSidebarView(
    sidebarOpen: j['sidebar_open'] as bool? ?? true,
    sidebarTab: j['sidebar_tab'] as String? ?? 'chat',
    filterQuery: j['filter_query'] as String? ?? '',
    orderedThreadIds: _strList(j['ordered_thread_ids']),
    filteredThreadIds: _strList(j['filtered_thread_ids']),
    pinnedThreadIds: _strList(j['pinned_thread_ids']),
    filteredPinnedNodeIds: _strList(j['filtered_pinned_node_ids']),
    filteredAssistantIds: _strList(j['filtered_assistant_ids']),
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellSidebarView &&
          sidebarOpen == other.sidebarOpen &&
          sidebarTab == other.sidebarTab &&
          filterQuery == other.filterQuery &&
          listEquals(orderedThreadIds, other.orderedThreadIds) &&
          listEquals(filteredThreadIds, other.filteredThreadIds) &&
          listEquals(pinnedThreadIds, other.pinnedThreadIds) &&
          listEquals(filteredPinnedNodeIds, other.filteredPinnedNodeIds) &&
          listEquals(filteredAssistantIds, other.filteredAssistantIds);

  @override
  int get hashCode => Object.hash(
    sidebarOpen,
    sidebarTab,
    filterQuery,
    Object.hashAll(orderedThreadIds),
    Object.hashAll(filteredThreadIds),
    Object.hashAll(pinnedThreadIds),
    Object.hashAll(filteredPinnedNodeIds),
    Object.hashAll(filteredAssistantIds),
  );
}

/// Rust-projected shell banner, run streaming, diagnostic, and crash state.
@immutable
final class ShellBannerState {
  const ShellBannerState({
    this.bootState = 'loading',
    this.safeMode = false,
    this.lowMemoryMode = false,
    this.eventStreamDisconnected = false,
    this.isActiveThreadStreaming = false,
    this.backgroundStreamingCount = 0,
    this.hasAnyActiveRun = false,
    this.activeRunCount = 0,
    this.streamingThreadIds = const <String>[],
    this.unreadDoneThreadIds = const <String>[],
    this.activeDiagnostic,
    this.settingsDiagnostic,
    this.activeBackoff,
    this.pendingCrashReport,
  });

  final String bootState;
  final bool safeMode, lowMemoryMode, eventStreamDisconnected;
  final bool isActiveThreadStreaming, hasAnyActiveRun;
  final int backgroundStreamingCount, activeRunCount;
  final List<String> streamingThreadIds, unreadDoneThreadIds;
  final ShellDiagnostic? activeDiagnostic, settingsDiagnostic;
  final ShellBackoff? activeBackoff;
  final String? pendingCrashReport;

  factory ShellBannerState.fromJson(_J j) => ShellBannerState(
    bootState: j['boot_state'] as String? ?? 'loading',
    safeMode: j['safe_mode'] as bool? ?? false,
    lowMemoryMode: j['low_memory_mode'] as bool? ?? false,
    eventStreamDisconnected: j['event_stream_disconnected'] as bool? ?? false,
    isActiveThreadStreaming: j['is_active_thread_streaming'] as bool? ?? false,
    backgroundStreamingCount:
        (j['background_streaming_count'] as num?)?.toInt() ?? 0,
    hasAnyActiveRun: j['has_any_active_run'] as bool? ?? false,
    activeRunCount: (j['active_run_count'] as num?)?.toInt() ?? 0,
    streamingThreadIds: _strList(j['streaming_thread_ids']),
    unreadDoneThreadIds: _strList(j['unread_done_thread_ids']),
    activeDiagnostic: j['active_diagnostic'] is _J
        ? ShellDiagnostic.fromJson(j['active_diagnostic']! as _J)
        : null,
    settingsDiagnostic: j['settings_diagnostic'] is _J
        ? ShellDiagnostic.fromJson(j['settings_diagnostic']! as _J)
        : null,
    activeBackoff: j['active_backoff'] is _J
        ? ShellBackoff.fromJson(j['active_backoff']! as _J)
        : null,
    pendingCrashReport: j['pending_crash_report'] as String?,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellBannerState &&
          bootState == other.bootState &&
          safeMode == other.safeMode &&
          lowMemoryMode == other.lowMemoryMode &&
          eventStreamDisconnected == other.eventStreamDisconnected &&
          isActiveThreadStreaming == other.isActiveThreadStreaming &&
          backgroundStreamingCount == other.backgroundStreamingCount &&
          hasAnyActiveRun == other.hasAnyActiveRun &&
          activeRunCount == other.activeRunCount &&
          listEquals(streamingThreadIds, other.streamingThreadIds) &&
          listEquals(unreadDoneThreadIds, other.unreadDoneThreadIds) &&
          activeDiagnostic == other.activeDiagnostic &&
          settingsDiagnostic == other.settingsDiagnostic &&
          activeBackoff == other.activeBackoff &&
          pendingCrashReport == other.pendingCrashReport;

  @override
  int get hashCode => Object.hash(
    bootState,
    safeMode,
    lowMemoryMode,
    eventStreamDisconnected,
    isActiveThreadStreaming,
    backgroundStreamingCount,
    hasAnyActiveRun,
    activeRunCount,
    Object.hashAll(streamingThreadIds),
    Object.hashAll(unreadDoneThreadIds),
    activeDiagnostic,
    settingsDiagnostic,
    activeBackoff,
    pendingCrashReport,
  );
}

/// Rust-projected chrome panel and modal visibility state.
@immutable
final class ShellChromeState {
  const ShellChromeState({
    this.settingsOpen = false,
    this.settingsOpenedExplicitly = false,
    this.settingsTab = 'providers',
    this.workbenchOpen = false,
    this.workbenchTab = 'work',
    this.searchPanelOpen = false,
    this.globalSearchOpen = false,
    this.commandPaletteOpen = false,
    this.pinnedPanelOpen = false,
    this.rewindMenuOpen = false,
  });

  final bool settingsOpen, settingsOpenedExplicitly, workbenchOpen;
  final bool searchPanelOpen, globalSearchOpen, commandPaletteOpen;
  final bool pinnedPanelOpen, rewindMenuOpen;
  final String settingsTab, workbenchTab;

  factory ShellChromeState.fromJson(_J j) => ShellChromeState(
    settingsOpen: j['settings_open'] as bool? ?? false,
    settingsOpenedExplicitly: j['settings_opened_explicitly'] as bool? ?? false,
    settingsTab: j['settings_tab'] as String? ?? 'providers',
    workbenchOpen: j['workbench_open'] as bool? ?? false,
    workbenchTab: j['workbench_tab'] as String? ?? 'work',
    searchPanelOpen: j['search_panel_open'] as bool? ?? false,
    globalSearchOpen: j['global_search_open'] as bool? ?? false,
    commandPaletteOpen: j['command_palette_open'] as bool? ?? false,
    pinnedPanelOpen: j['pinned_panel_open'] as bool? ?? false,
    rewindMenuOpen: j['rewind_menu_open'] as bool? ?? false,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellChromeState &&
          settingsOpen == other.settingsOpen &&
          settingsOpenedExplicitly == other.settingsOpenedExplicitly &&
          settingsTab == other.settingsTab &&
          workbenchOpen == other.workbenchOpen &&
          workbenchTab == other.workbenchTab &&
          searchPanelOpen == other.searchPanelOpen &&
          globalSearchOpen == other.globalSearchOpen &&
          commandPaletteOpen == other.commandPaletteOpen &&
          pinnedPanelOpen == other.pinnedPanelOpen &&
          rewindMenuOpen == other.rewindMenuOpen;

  @override
  int get hashCode => Object.hash(
    settingsOpen,
    settingsOpenedExplicitly,
    settingsTab,
    workbenchOpen,
    workbenchTab,
    searchPanelOpen,
    globalSearchOpen,
    commandPaletteOpen,
    pinnedPanelOpen,
    rewindMenuOpen,
  );
}

/// Complete atomic snapshot of Rust-owned shell state.
@immutable
final class ShellStateSnapshot {
  const ShellStateSnapshot({
    this.revision = 0,
    this.activeThreadId,
    this.activeAssistantId = 'default_assistant',
    this.activeProviderId,
    this.activeModelId = '',
    this.readyProviderCount = 0,
    this.hasConfiguredProvider = false,
    this.activeThreadMode = 'act',
    this.activeThreadSpendMicros = 0,
    this.maskWindowTitle = false,
    this.reduceMotion = false,
    this.sidebar = const ShellSidebarView(),
    this.composer = const ShellComposerReadiness(),
    this.banner = const ShellBannerState(),
    this.chrome = const ShellChromeState(),
  });

  static const ShellStateSnapshot empty = ShellStateSnapshot();

  final int revision, readyProviderCount, activeThreadSpendMicros;
  final String? activeThreadId, activeProviderId;
  final String activeAssistantId, activeModelId, activeThreadMode;
  final bool hasConfiguredProvider, maskWindowTitle, reduceMotion;
  final ShellSidebarView sidebar;
  final ShellComposerReadiness composer;
  final ShellBannerState banner;
  final ShellChromeState chrome;

  factory ShellStateSnapshot.fromJson(_J j) => ShellStateSnapshot(
    revision: (j['revision'] as num?)?.toInt() ?? 0,
    activeThreadId: j['active_thread_id'] as String?,
    activeAssistantId:
        j['active_assistant_id'] as String? ?? 'default_assistant',
    activeProviderId: j['active_provider_id'] as String?,
    activeModelId: j['active_model_id'] as String? ?? '',
    readyProviderCount: (j['ready_provider_count'] as num?)?.toInt() ?? 0,
    hasConfiguredProvider: j['has_configured_provider'] as bool? ?? false,
    activeThreadMode: j['active_thread_mode'] as String? ?? 'act',
    activeThreadSpendMicros:
        (j['active_thread_spend_micros'] as num?)?.toInt() ?? 0,
    maskWindowTitle: j['mask_window_title'] as bool? ?? false,
    reduceMotion: j['reduce_motion'] as bool? ?? false,
    sidebar: j['sidebar'] is _J
        ? ShellSidebarView.fromJson(j['sidebar']! as _J)
        : const ShellSidebarView(),
    composer: j['composer'] is _J
        ? ShellComposerReadiness.fromJson(j['composer']! as _J)
        : const ShellComposerReadiness(),
    banner: j['banner'] is _J
        ? ShellBannerState.fromJson(j['banner']! as _J)
        : const ShellBannerState(),
    chrome: j['chrome'] is _J
        ? ShellChromeState.fromJson(j['chrome']! as _J)
        : const ShellChromeState(),
  );
}

/// Deterministic delta returned by Rust on every command dispatch.
@immutable
final class ShellStateDelta {
  const ShellStateDelta({
    required this.revision,
    required this.changedSlices,
    required this.snapshot,
  });

  final int revision, changedSlices;
  final ShellStateSnapshot snapshot;

  factory ShellStateDelta.fromJson(_J j) => ShellStateDelta(
    revision: (j['revision'] as num?)?.toInt() ?? 0,
    changedSlices: (j['changed_slices'] as num?)?.toInt() ?? 0,
    snapshot: j['snapshot'] is _J
        ? ShellStateSnapshot.fromJson(j['snapshot']! as _J)
        : ShellStateSnapshot.empty,
  );
}

/// Thin FFI handle wrapper around `bistre_protocol::ShellReducer`.
final class RustShellReducer {
  RustShellReducer() : _handle = shellReducerCreateOrNull() ?? 0;

  int _handle;
  bool get isNativeAttached => _handle != 0;

  ShellStateSnapshot snapshot() {
    if (_handle == 0) return ShellStateSnapshot.empty;
    final raw = shellReducerSnapshotJsonOrNull(_handle);
    if (raw == null || raw.isEmpty) return ShellStateSnapshot.empty;
    final decoded = jsonDecode(raw);
    return decoded is _J
        ? ShellStateSnapshot.fromJson(decoded)
        : ShellStateSnapshot.empty;
  }

  ShellStateDelta dispatch(_J command) {
    if (_handle == 0) {
      return const ShellStateDelta(
        revision: 0,
        changedSlices: 0,
        snapshot: ShellStateSnapshot.empty,
      );
    }
    final raw = shellReducerDispatchJsonOrNull(_handle, jsonEncode(command));
    if (raw == null || raw.isEmpty) {
      throw StateError(
        'Rust ShellReducer dispatch failed for command ${command['cmd']}',
      );
    }
    final decoded = jsonDecode(raw);
    return decoded is _J
        ? ShellStateDelta.fromJson(decoded)
        : ShellStateDelta(revision: 0, changedSlices: 0, snapshot: snapshot());
  }

  void dispose() {
    final h = _handle;
    _handle = 0;
    if (h != 0) shellReducerDestroyIfAvailable(h);
  }
}

List<String> _strList(Object? raw) => raw is List<Object?>
    ? <String>[
        for (final e in raw)
          if (e is String) e,
      ]
    : const <String>[];
