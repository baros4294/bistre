import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, immutable;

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

  /// Pulls the latest Rust-hydrated snapshot into all changed slice notifiers.
  void refresh() {
    if (_disposed || !_reducer.isNativeAttached) return;
    final next = _reducer.snapshot();
    if (next.revision == _snapshot.value.revision) return;
    _snapshot.value = next;
    _header.value = ShellHeaderSlice.fromSnapshot(next);
    _sidebar.value = next.sidebar;
    _composer.value = next.composer;
    _banner.value = next.banner;
    _chrome.value = next.chrome;
  }

  ShellStateDelta dispatchBytes(Uint8List commandBytes) {
    if (_disposed) {
      return ShellStateDelta(
        revision: current.revision,
        changedSlices: 0,
        snapshot: current,
      );
    }
    final delta = _reducer.dispatch(commandBytes);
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

  ShellStateDelta setBootState(
    BootState bootState, {
    bool? safeMode,
    bool? lowMemoryMode,
  }) => dispatchBytes(
    ShellCommandBin.setBootState(
      bootState: switch (bootState) {
        BootState.ready => 'ready',
        BootState.failed => 'failed',
        BootState.loading => 'loading',
      },
      safeMode: safeMode,
      lowMemoryMode: lowMemoryMode,
    ),
  );

  ShellStateDelta setCrashReport(String? report) =>
      dispatchBytes(ShellCommandBin.setCrashReport(report));

  ShellStateDelta setSidebarFilter(String query) =>
      dispatchBytes(ShellCommandBin.setSidebarFilter(query));

  ShellStateDelta setSidebarTab(SidebarTab tab) => dispatchBytes(
    ShellCommandBin.setSidebarTab(
      tab == SidebarTab.assistant ? 'assistant' : 'chat',
    ),
  );

  ShellStateDelta setSidebarOpen(bool open) =>
      dispatchBytes(ShellCommandBin.setSidebarOpen(open));

  ShellStateDelta setActiveThread(String? threadId, {bool switching = false}) =>
      dispatchBytes(
        ShellCommandBin.setActiveThread(
          threadId: threadId,
          switching: switching,
        ),
      );

  ShellStateDelta setSwitchingThread(bool switching) =>
      dispatchBytes(ShellCommandBin.setSwitchingThread(switching));

  ShellStateDelta setDiagnostic({
    required String scope,
    String? threadId,
    required String rawError,
    String? explicitDetail,
    String? explicitReason,
  }) => dispatchBytes(
    ShellCommandBin.setDiagnostic(
      scope: scope,
      threadId: threadId,
      rawError: rawError,
      explicitDetail: explicitDetail,
      explicitReason: explicitReason,
    ),
  );

  ShellStateDelta clearDiagnostic({required String scope, String? threadId}) =>
      dispatchBytes(
        ShellCommandBin.clearDiagnostic(scope: scope, threadId: threadId),
      );

  ShellStateDelta setBackoff({
    required String threadId,
    int? retryAtMs,
    int? attempt,
    String? reasonDetail,
  }) => dispatchBytes(
    ShellCommandBin.setBackoff(
      threadId: threadId,
      retryAtMs: retryAtMs,
      attempt: attempt,
      reasonDetail: reasonDetail,
    ),
  );

  ShellStateDelta clearBackoff(String threadId) =>
      dispatchBytes(ShellCommandBin.clearBackoff(threadId));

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
  }) => dispatchBytes(
    ShellCommandBin.setChromePanel(
      settingsOpen: settingsOpen,
      settingsOpenedExplicitly: settingsOpenedExplicitly,
      settingsTab: settingsTab,
      workbenchOpen: workbenchOpen,
      workbenchTab: workbenchTab,
      searchPanelOpen: searchPanelOpen,
      globalSearchOpen: globalSearchOpen,
      commandPaletteOpen: commandPaletteOpen,
      pinnedPanelOpen: pinnedPanelOpen,
      rewindMenuOpen: rewindMenuOpen,
    ),
  );

  ShellStateDelta setModelCapabilities({
    required String providerId,
    required String modelId,
    int? contextLimit,
    bool supportsVision = false,
    bool supportsTools = false,
    bool supportsThinking = false,
  }) => dispatchBytes(
    ShellCommandBin.setModelCapabilities(
      providerId: providerId,
      modelId: modelId,
      contextLimit: contextLimit,
      supportsVision: supportsVision,
      supportsTools: supportsTools,
      supportsThinking: supportsThinking,
    ),
  );

  ShellStateDelta clearThreadData(String threadId) =>
      dispatchBytes(ShellCommandBin.clearThreadData(threadId));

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
}
