import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../bridge/shell_state.dart';
import 'folio_controller_models.dart';

export '../../../bridge/shell_state.dart';

/// Scoped header slice projected from Rust `ShellStateSnapshot`.
@immutable
final class ShellHeaderSlice {
  const ShellHeaderSlice({
    this.activeThreadId,
    this.activeAssistantId = 'default_assistant',
    this.activeProviderId,
    this.activeModelId = '',
    this.activeThreadMode = 'act',
    this.hasConfiguredProvider = false,
    this.isStreaming = false,
    this.backgroundStreamingCount = 0,
    this.activeThreadSpendMicros = 0,
  });

  final String? activeThreadId, activeProviderId;
  final String activeAssistantId, activeModelId, activeThreadMode;
  final bool hasConfiguredProvider, isStreaming;
  final int backgroundStreamingCount, activeThreadSpendMicros;

  factory ShellHeaderSlice.fromSnapshot(ShellStateSnapshot s) =>
      ShellHeaderSlice(
        activeThreadId: s.activeThreadId,
        activeAssistantId: s.activeAssistantId,
        activeProviderId: s.activeProviderId,
        activeModelId: s.activeModelId,
        activeThreadMode: s.activeThreadMode,
        hasConfiguredProvider: s.hasConfiguredProvider,
        isStreaming: s.banner.isActiveThreadStreaming,
        backgroundStreamingCount: s.banner.backgroundStreamingCount,
        activeThreadSpendMicros: s.activeThreadSpendMicros,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ShellHeaderSlice &&
          activeThreadId == other.activeThreadId &&
          activeAssistantId == other.activeAssistantId &&
          activeProviderId == other.activeProviderId &&
          activeModelId == other.activeModelId &&
          activeThreadMode == other.activeThreadMode &&
          hasConfiguredProvider == other.hasConfiguredProvider &&
          isStreaming == other.isStreaming &&
          backgroundStreamingCount == other.backgroundStreamingCount &&
          activeThreadSpendMicros == other.activeThreadSpendMicros;

  @override
  int get hashCode => Object.hash(
    activeThreadId,
    activeAssistantId,
    activeProviderId,
    activeModelId,
    activeThreadMode,
    hasConfiguredProvider,
    isStreaming,
    backgroundStreamingCount,
    activeThreadSpendMicros,
  );
}

/// Thin-glass Dart adapter owning a Rust `ShellReducer` handle and exposing
/// scoped, granular `ValueListenable` slices driven by Rust `changed_slices`.
final class ShellStateAdapter {
  ShellStateAdapter() : _reducer = RustShellReducer() {
    final initial = _reducer.snapshot();
    _snapshot = ValueNotifier<ShellStateSnapshot>(initial);
    _header = ValueNotifier<ShellHeaderSlice>(
      ShellHeaderSlice.fromSnapshot(initial),
    );
    _sidebar = ValueNotifier<ShellSidebarView>(initial.sidebar);
    _composer = ValueNotifier<ShellComposerReadiness>(initial.composer);
    _banner = ValueNotifier<ShellBannerState>(initial.banner);
    _chrome = ValueNotifier<ShellChromeState>(initial.chrome);
  }

  final RustShellReducer _reducer;
  late final ValueNotifier<ShellStateSnapshot> _snapshot;
  late final ValueNotifier<ShellHeaderSlice> _header;
  late final ValueNotifier<ShellSidebarView> _sidebar;
  late final ValueNotifier<ShellComposerReadiness> _composer;
  late final ValueNotifier<ShellBannerState> _banner;
  late final ValueNotifier<ShellChromeState> _chrome;
  bool _disposed = false;

  bool get isNativeAttached => _reducer.isNativeAttached;
  ShellStateSnapshot get current => _snapshot.value;
  ValueListenable<ShellStateSnapshot> get snapshot => _snapshot;
  ValueListenable<ShellHeaderSlice> get headerSlice => _header;
  ValueListenable<ShellSidebarView> get sidebarSlice => _sidebar;
  ValueListenable<ShellComposerReadiness> get composerSlice => _composer;
  ValueListenable<ShellBannerState> get bannerSlice => _banner;
  ValueListenable<ShellChromeState> get chromeSlice => _chrome;

  ShellStateDelta dispatch(Map<String, Object?> command) {
    if (_disposed) {
      return ShellStateDelta(
        revision: current.revision,
        changedSlices: 0,
        snapshot: current,
      );
    }
    final delta = _reducer.dispatch(command);
    _applyDelta(delta);
    return delta;
  }

  void _applyDelta(ShellStateDelta delta) {
    final next = delta.snapshot;
    final slices = delta.changedSlices;
    if (slices == 0 && next.revision == _snapshot.value.revision) return;
    _snapshot.value = next;
    if ((slices & (ShellSliceMask.header | ShellSliceMask.modelPicker)) != 0) {
      _header.value = ShellHeaderSlice.fromSnapshot(next);
    }
    if ((slices & (ShellSliceMask.sidebar | ShellSliceMask.sidebarList)) != 0) {
      _sidebar.value = next.sidebar;
    }
    if ((slices & ShellSliceMask.composer) != 0) {
      _composer.value = next.composer;
    }
    if ((slices &
            (ShellSliceMask.header |
                ShellSliceMask.feed |
                ShellSliceMask.composer |
                ShellSliceMask.sidebar |
                ShellSliceMask.settings)) !=
        0) {
      _banner.value = next.banner;
    }
    if ((slices &
            (ShellSliceMask.panes |
                ShellSliceMask.modal |
                ShellSliceMask.settings)) !=
        0) {
      _chrome.value = next.chrome;
    }
  }

  ShellStateDelta syncCatalog({
    required List<EngineProvider> providers,
    required List<EngineAssistant> assistants,
    required DefaultModelsConfig defaultModels,
    String? fallbackAssistantId,
  }) => dispatch(<String, Object?>{
    'cmd': 'sync_catalog',
    'providers': <Map<String, Object?>>[
      for (final p in providers)
        <String, Object?>{
          'id': p.id,
          'default_model': p.defaultModel,
          'is_enabled': p.isEnabled,
          'is_ready': p.isReady,
        },
    ],
    'assistants': <Map<String, Object?>>[
      for (final a in assistants)
        <String, Object?>{
          'id': a.id,
          'name': a.name,
          'role_subtitle': a.roleSubtitle,
          'badge_code': a.badgeCode,
          'default_provider_id': a.defaultProviderId,
          'default_model_id': a.defaultModelId,
        },
    ],
    'default_models': <String, Object?>{
      'global_provider_id': defaultModels.globalProviderId,
      'global_model_id': defaultModels.globalModelId,
    },
    'fallback_assistant_id': fallbackAssistantId,
  });

  ShellStateDelta syncThreads({
    required List<EngineThread> threads,
    required String? activeThreadId,
    List<EngineNode> pinnedNodes = const <EngineNode>[],
    int? partialThreadSpendMicros,
    int loadedNodesSpendMicros = 0,
  }) => dispatch(<String, Object?>{
    'cmd': 'sync_threads',
    'threads': <Map<String, Object?>>[
      for (final t in threads) _threadPayload(t),
    ],
    'active_thread_id': activeThreadId,
    'pinned_nodes': <Map<String, Object?>>[
      for (final n in pinnedNodes)
        <String, Object?>{'id': n.id, 'content': n.content},
    ],
    'partial_thread_spend_micros': partialThreadSpendMicros,
    'loaded_nodes_spend_micros': loadedNodesSpendMicros,
  });

  ShellStateDelta syncSettings({
    required EngineSettings settings,
    required bool systemIsDark,
  }) => dispatch(<String, Object?>{
    'cmd': 'sync_settings',
    'settings': <String, Object?>{
      'active_provider_id': settings.activeProviderId,
      'active_model_id': settings.activeModelId,
      'theme': settings.theme,
      'accent_preset': settings.accentPreset,
      'custom_accent_hex': settings.customAccentHex,
      'reduce_motion_override': settings.reduceMotionOverride,
      'send_on_enter': settings.sendOnEnter,
      'show_token_metrics': settings.showTokenMetrics,
      'sidebar_open': settings.sidebarOpen,
      'mask_window_title': settings.maskWindowTitleAndNotifications,
    },
    'system_is_dark': systemIsDark,
  });

  ShellStateDelta syncRuns({
    required List<EngineAgentRun> runs,
    required Iterable<String> pendingStartThreadIds,
    required Iterable<String> unreadDoneThreadIds,
    required int pendingSteeringCount,
    required bool eventStreamDisconnected,
  }) => dispatch(<String, Object?>{
    'cmd': 'sync_runs',
    'runs': <Map<String, Object?>>[
      for (final r in runs)
        <String, Object?>{
          'thread_id': r.threadId,
          'is_active': r.isActive,
          'is_subagent': r.parentRunId != null && r.parentRunId!.isNotEmpty,
        },
    ],
    'pending_start_thread_ids': pendingStartThreadIds.toList(growable: false),
    'unread_done_thread_ids': unreadDoneThreadIds.toList(growable: false),
    'pending_steering_count': pendingSteeringCount,
    'event_stream_disconnected': eventStreamDisconnected,
  });

  ShellStateDelta setBootState(
    BootState bootState, {
    bool? safeMode,
    bool? lowMemoryMode,
  }) => dispatch(<String, Object?>{
    'cmd': 'set_boot_state',
    'boot_state': switch (bootState) {
      BootState.ready => 'ready',
      BootState.failed => 'failed',
      BootState.loading => 'loading',
    },
    'safe_mode': safeMode,
    'low_memory_mode': lowMemoryMode,
  });

  ShellStateDelta setCrashReport(String? report) =>
      dispatch(<String, Object?>{'cmd': 'set_crash_report', 'report': report});

  ShellStateDelta setSidebarFilter(String query) =>
      dispatch(<String, Object?>{'cmd': 'set_sidebar_filter', 'query': query});

  ShellStateDelta setSidebarTab(SidebarTab tab) => dispatch(<String, Object?>{
    'cmd': 'set_sidebar_tab',
    'tab': tab == SidebarTab.assistant ? 'assistant' : 'chat',
  });

  ShellStateDelta setSidebarOpen(bool open) =>
      dispatch(<String, Object?>{'cmd': 'set_sidebar_open', 'open': open});

  ShellStateDelta setActiveThread(String? threadId, {bool switching = false}) =>
      dispatch(<String, Object?>{
        'cmd': 'set_active_thread',
        'thread_id': threadId,
        'switching': switching,
      });

  ShellStateDelta setSwitchingThread(bool switching) => dispatch(
    <String, Object?>{'cmd': 'set_switching_thread', 'switching': switching},
  );

  ShellStateDelta setDiagnostic({
    required String scope,
    String? threadId,
    required String rawError,
    String? explicitDetail,
    String? explicitReason,
  }) => dispatch(<String, Object?>{
    'cmd': 'set_diagnostic',
    'scope': scope,
    'thread_id': threadId,
    'raw_error': rawError,
    'explicit_detail': explicitDetail,
    'explicit_reason': explicitReason,
  });

  ShellStateDelta clearDiagnostic({required String scope, String? threadId}) =>
      dispatch(<String, Object?>{
        'cmd': 'clear_diagnostic',
        'scope': scope,
        'thread_id': threadId,
      });

  ShellStateDelta setBackoff({
    required String threadId,
    int? retryAtMs,
    int? attempt,
    String? reasonDetail,
  }) => dispatch(<String, Object?>{
    'cmd': 'set_backoff',
    'thread_id': threadId,
    'retry_at_ms': retryAtMs,
    'attempt': attempt,
    'reason_detail': reasonDetail,
  });

  ShellStateDelta clearBackoff(String threadId) => dispatch(<String, Object?>{
    'cmd': 'clear_backoff',
    'thread_id': threadId,
  });

  ShellStateDelta setChromePanel({
    bool? settingsOpen,
    bool? settingsOpenedExplicitly,
    String? settingsTab,
    bool? workbenchOpen,
    String? workbenchTab,
    bool? searchPanelOpen,
    bool? globalSearchOpen,
    bool? commandPaletteOpen,
    bool? pinnedPanelOpen,
    bool? rewindMenuOpen,
  }) => dispatch(<String, Object?>{
    'cmd': 'set_chrome_panel',
    'settings_open': settingsOpen,
    'settings_opened_explicitly': settingsOpenedExplicitly,
    'settings_tab': settingsTab,
    'workbench_open': workbenchOpen,
    'workbench_tab': workbenchTab,
    'search_panel_open': searchPanelOpen,
    'global_search_open': globalSearchOpen,
    'command_palette_open': commandPaletteOpen,
    'pinned_panel_open': pinnedPanelOpen,
    'rewind_menu_open': rewindMenuOpen,
  });

  ShellStateDelta setModelCapabilities({
    required String providerId,
    required String modelId,
    int? contextLimit,
    bool supportsVision = false,
    bool supportsTools = false,
    bool supportsThinking = false,
  }) => dispatch(<String, Object?>{
    'cmd': 'set_model_capabilities',
    'capabilities': <String, Object?>{
      'provider_id': providerId,
      'model_id': modelId,
      'context_limit': contextLimit,
      'supports_vision': supportsVision,
      'supports_tools': supportsTools,
      'supports_thinking': supportsThinking,
    },
  });

  ShellStateDelta clearThreadData(String threadId) => dispatch(
    <String, Object?>{'cmd': 'clear_thread_data', 'thread_id': threadId},
  );

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _reducer.dispose();
    _snapshot.dispose();
    _header.dispose();
    _sidebar.dispose();
    _composer.dispose();
    _banner.dispose();
    _chrome.dispose();
  }

  static Map<String, Object?> _threadPayload(EngineThread t) =>
      <String, Object?>{
        'id': t.id,
        'title': t.title,
        'topic': t.topic,
        'mode': t.mode,
        'is_pinned': t.isPinned,
        'updated_at_ms': t.updatedAtMs,
        'assistant_id': t.assistantId,
        'provider_id_override': t.providerIdOverride ?? '',
        'model_id_override': t.modelIdOverride ?? '',
      };
}
