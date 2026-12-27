import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show immutable, listEquals;

import 'api.dart'
    show
        shellReducerCreateOrNull,
        shellReducerDestroyIfAvailable,
        shellReducerDispatchBinOrNull,
        shellReducerSnapshotBinOrNull;
import 'bin_reader.dart';

export 'shell_command_bin.dart';

const int _kShellStateBinVersion = 1;

String _readSidebarTab(BinReader r) => switch (r.readU8()) {
  1 => 'assistant',
  _ => 'chat',
};

String _readBootState(BinReader r) => switch (r.readU8()) {
  1 => 'ready',
  2 => 'failed',
  _ => 'loading',
};

ShellDiagnostic? _readOptDiagnostic(BinReader r) => switch (r.readU8()) {
  0 => null,
  1 => ShellDiagnostic.fromBin(r),
  _ => throw const FormatException('binary_opt_diag_tag'),
};

ShellBackoff? _readOptBackoff(BinReader r) => switch (r.readU8()) {
  0 => null,
  1 => ShellBackoff.fromBin(r),
  _ => throw const FormatException('binary_opt_backoff_tag'),
};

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

  factory ShellDiagnostic.fromBin(BinReader r) => ShellDiagnostic(
    key: r.readString(),
    detail: r.readOptString(),
    reason: r.readOptString(),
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

  factory ShellBackoff.fromBin(BinReader r) => ShellBackoff(
    retryAtMs: r.readOptI64(),
    attempt: r.readOptU32(),
    reasonDetail: r.readOptString(),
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

  factory ShellComposerReadiness.fromBin(BinReader r) => ShellComposerReadiness(
    hasConfiguredProvider: r.readBool(),
    canSubmit: r.readBool(),
    isStreaming: r.readBool(),
    isSwitchingThread: r.readBool(),
    activeThreadMode: r.readString(),
    pendingSteeringCount: r.readU32(),
    hasActiveDiagnostic: r.readBool(),
    hasActiveBackoff: r.readBool(),
    supportsVision: r.readBool(),
    supportsTools: r.readBool(),
    supportsThinking: r.readBool(),
    activeContextLimit: r.readOptU32(),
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

  factory ShellSidebarView.fromBin(BinReader r) => ShellSidebarView(
    sidebarOpen: r.readBool(),
    sidebarTab: _readSidebarTab(r),
    filterQuery: r.readString(),
    orderedThreadIds: r.readStrings(),
    filteredThreadIds: r.readStrings(),
    pinnedThreadIds: r.readStrings(),
    filteredPinnedNodeIds: r.readStrings(),
    filteredAssistantIds: r.readStrings(),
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

  factory ShellBannerState.fromBin(BinReader r) => ShellBannerState(
    bootState: _readBootState(r),
    safeMode: r.readBool(),
    lowMemoryMode: r.readBool(),
    eventStreamDisconnected: r.readBool(),
    isActiveThreadStreaming: r.readBool(),
    backgroundStreamingCount: r.readU32(),
    hasAnyActiveRun: r.readBool(),
    activeRunCount: r.readU32(),
    streamingThreadIds: r.readStrings(),
    unreadDoneThreadIds: r.readStrings(),
    activeDiagnostic: _readOptDiagnostic(r),
    settingsDiagnostic: _readOptDiagnostic(r),
    activeBackoff: _readOptBackoff(r),
    pendingCrashReport: r.readOptString(),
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

  factory ShellChromeState.fromBin(BinReader r) => ShellChromeState(
    settingsOpen: r.readBool(),
    settingsOpenedExplicitly: r.readBool(),
    settingsTab: r.readString(),
    workbenchOpen: r.readBool(),
    workbenchTab: r.readString(),
    searchPanelOpen: r.readBool(),
    globalSearchOpen: r.readBool(),
    commandPaletteOpen: r.readBool(),
    pinnedPanelOpen: r.readBool(),
    rewindMenuOpen: r.readBool(),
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

  factory ShellStateSnapshot.fromBin(BinReader r) {
    r.readU32(); // schema_version
    return ShellStateSnapshot(
      revision: r.readU64(),
      activeThreadId: r.readOptString(),
      activeAssistantId: r.readString(),
      activeProviderId: r.readOptString(),
      activeModelId: r.readString(),
      readyProviderCount: r.readU32(),
      hasConfiguredProvider: r.readBool(),
      activeThreadMode: r.readString(),
      activeThreadSpendMicros: r.readI64(),
      maskWindowTitle: r.readBool(),
      reduceMotion: r.readBool(),
      sidebar: ShellSidebarView.fromBin(r),
      composer: ShellComposerReadiness.fromBin(r),
      banner: ShellBannerState.fromBin(r),
      chrome: ShellChromeState.fromBin(r),
    );
  }

  static ShellStateSnapshot decodeBytes(Uint8List bytes) {
    final r = BinReader(bytes)..expectVersion(_kShellStateBinVersion);
    final snap = ShellStateSnapshot.fromBin(r);
    r.finish();
    return snap;
  }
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

  static ShellStateDelta decodeBytes(Uint8List bytes) {
    final r = BinReader(bytes)..expectVersion(_kShellStateBinVersion);
    r.readU32(); // schema_version
    final revision = r.readU64();
    final changedSlices = r.readU32();
    final snapshot = ShellStateSnapshot.fromBin(r);
    r.finish();
    return ShellStateDelta(
      revision: revision,
      changedSlices: changedSlices,
      snapshot: snapshot,
    );
  }
}

/// Thin FFI handle wrapper around `bistre_protocol::ShellReducer`.
final class RustShellReducer {
  RustShellReducer() : _handle = shellReducerCreateOrNull() ?? 0;

  int _handle;
  bool get isNativeAttached => _handle != 0;

  ShellStateSnapshot snapshot() {
    if (_handle == 0) return ShellStateSnapshot.empty;
    final bytes = shellReducerSnapshotBinOrNull(_handle);
    if (bytes == null || bytes.isEmpty) return ShellStateSnapshot.empty;
    return ShellStateSnapshot.decodeBytes(bytes);
  }

  ShellStateDelta dispatch(Uint8List commandBytes) {
    if (_handle == 0) {
      return const ShellStateDelta(
        revision: 0,
        changedSlices: 0,
        snapshot: ShellStateSnapshot.empty,
      );
    }
    final bytes = shellReducerDispatchBinOrNull(_handle, commandBytes);
    if (bytes == null || bytes.isEmpty) {
      final opcode = commandBytes.length >= 2 ? commandBytes[1] : -1;
      throw StateError(
        'Rust ShellReducer dispatch failed for command opcode $opcode',
      );
    }
    return ShellStateDelta.decodeBytes(bytes);
  }

  void dispose() {
    final h = _handle;
    _handle = 0;
    if (h != 0) shellReducerDestroyIfAvailable(h);
  }
}
