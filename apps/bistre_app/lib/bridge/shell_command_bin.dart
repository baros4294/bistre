import 'dart:typed_data' show Uint8List;

import 'bin_reader.dart';

const int _kShellCommandBinVersion = 1;

const int _kOpSetActiveThread = 1;
const int _kOpSetSwitchingThread = 2;
const int _kOpSetBootState = 3;
const int _kOpSetCrashReport = 4;
const int _kOpSetDiagnostic = 5;
const int _kOpClearDiagnostic = 6;
const int _kOpSetBackoff = 7;
const int _kOpClearBackoff = 8;
const int _kOpSetSidebarFilter = 9;
const int _kOpSetSidebarTab = 10;
const int _kOpSetSidebarOpen = 11;
const int _kOpSetChromePanel = 12;
const int _kOpSetModelCapabilities = 13;
const int _kOpClearThreadData = 14;

int _encodeBootState(String state) => switch (state) {
  'ready' => 1,
  'failed' => 2,
  _ => 0,
};

int _encodeDiagnosticScope(String scope) => switch (scope) {
  'global' => 1,
  'settings' => 2,
  _ => 0,
};

int _encodeSidebarTab(String tab) => tab == 'assistant' ? 1 : 0;

BinWriter _beginCommand(int opcode) => BinWriter()
  ..writeU8(_kShellCommandBinVersion)
  ..writeU8(opcode);

/// Compact little-endian binary encoder matching Rust `decode_shell_command`.
abstract final class ShellCommandBin {
  static Uint8List setActiveThread({
    required String? threadId,
    required bool switching,
  }) =>
      (_beginCommand(_kOpSetActiveThread)
            ..writeOptString(threadId)
            ..writeBool(switching))
          .takeBytes();

  static Uint8List setSwitchingThread(bool switching) =>
      (_beginCommand(_kOpSetSwitchingThread)..writeBool(switching)).takeBytes();

  static Uint8List setBootState({
    required String bootState,
    bool? safeMode,
    bool? lowMemoryMode,
  }) =>
      (_beginCommand(_kOpSetBootState)
            ..writeU8(_encodeBootState(bootState))
            ..writeOptBool(safeMode)
            ..writeOptBool(lowMemoryMode))
          .takeBytes();

  static Uint8List setCrashReport(String? report) =>
      (_beginCommand(_kOpSetCrashReport)..writeOptString(report)).takeBytes();

  static Uint8List setDiagnostic({
    required String scope,
    required String rawError,
    String? threadId,
    String? explicitDetail,
    String? explicitReason,
  }) =>
      (_beginCommand(_kOpSetDiagnostic)
            ..writeU8(_encodeDiagnosticScope(scope))
            ..writeOptString(threadId)
            ..writeString(rawError)
            ..writeOptString(explicitDetail)
            ..writeOptString(explicitReason))
          .takeBytes();

  static Uint8List clearDiagnostic({required String scope, String? threadId}) =>
      (_beginCommand(_kOpClearDiagnostic)
            ..writeU8(_encodeDiagnosticScope(scope))
            ..writeOptString(threadId))
          .takeBytes();

  static Uint8List setBackoff({
    required String threadId,
    int? retryAtMs,
    int? attempt,
    String? reasonDetail,
  }) =>
      (_beginCommand(_kOpSetBackoff)
            ..writeString(threadId)
            ..writeOptI64(retryAtMs)
            ..writeOptU32(attempt)
            ..writeOptString(reasonDetail))
          .takeBytes();

  static Uint8List clearBackoff(String threadId) =>
      (_beginCommand(_kOpClearBackoff)..writeString(threadId)).takeBytes();

  static Uint8List setSidebarFilter(String query) =>
      (_beginCommand(_kOpSetSidebarFilter)..writeString(query)).takeBytes();

  static Uint8List setSidebarTab(String tab) => (_beginCommand(
    _kOpSetSidebarTab,
  )..writeU8(_encodeSidebarTab(tab))).takeBytes();

  static Uint8List setSidebarOpen(bool open) =>
      (_beginCommand(_kOpSetSidebarOpen)..writeBool(open)).takeBytes();

  static Uint8List setChromePanel({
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
  }) =>
      (_beginCommand(_kOpSetChromePanel)
            ..writeOptBool(settingsOpen)
            ..writeOptBool(settingsOpenedExplicitly)
            ..writeOptString(settingsTab)
            ..writeOptBool(workbenchOpen)
            ..writeOptString(workbenchTab)
            ..writeOptBool(searchPanelOpen)
            ..writeOptBool(globalSearchOpen)
            ..writeOptBool(commandPaletteOpen)
            ..writeOptBool(pinnedPanelOpen)
            ..writeOptBool(rewindMenuOpen))
          .takeBytes();

  static Uint8List setModelCapabilities({
    required String providerId,
    required String modelId,
    int? contextLimit,
    required bool supportsVision,
    required bool supportsTools,
    required bool supportsThinking,
  }) =>
      (_beginCommand(_kOpSetModelCapabilities)
            ..writeString(providerId)
            ..writeString(modelId)
            ..writeOptU32(contextLimit)
            ..writeBool(supportsVision)
            ..writeBool(supportsTools)
            ..writeBool(supportsThinking))
          .takeBytes();

  static Uint8List clearThreadData(String threadId) =>
      (_beginCommand(_kOpClearThreadData)..writeString(threadId)).takeBytes();
}
