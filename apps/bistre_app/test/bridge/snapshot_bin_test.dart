import 'dart:typed_data';

import 'package:bistre_app/bridge/bin_reader.dart';
import 'package:bistre_app/bridge/engine_settings_projection.dart';
import 'package:bistre_app/bridge/snapshot_bin.dart';
import 'package:bistre_app/features/shell/controller/ui_display_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _minimalRenderProjectionBin(String threadId) {
  final w = BinWriter()
    ..writeU8(1)
    ..writeU32(1)
    ..writeString(threadId)
    ..writeU32(0) // rows
    ..writeU32(0) // visibleNodeCount
    ..writeU32(0) // navTurnCount
    ..writeStrings(const <String>[]) // committedToolCallIds
    ..writeU32(0) // trailingLiveSteps
    ..writeU64(0) // trailingDurationMs
    ..writeBool(false) // trailingHasSignature
    ..writeBool(false) // hasEarlier
    ..writeOptString(null); // oldestNodeId
  return w.takeBytes();
}

void _writeHealth(BinWriter w) {
  w
    ..writeString('2.8.0')
    ..writeU32(1)
    ..writeBool(true)
    ..writeU64(2)
    ..writeU64(4)
    ..writeU32(0)
    ..writeString('diag.ok')
    ..writeU8(0)
    ..writeOptString('ready');
}

void _writeSettings(BinWriter w) {
  w
    ..writeString('night')
    ..writeString('en')
    ..writeU8(2)
    ..writeOptI64(100000)
    ..writeBool(false)
    ..writeU32(16)
    ..writeU32(1500)
    ..writeU32(760)
    ..writeString('Inter')
    ..writeString('')
    ..writeString('JetBrains Mono')
    ..writeString('')
    ..writeString('bistre')
    ..writeString('')
    ..writeBool(true)
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeString('openai')
    ..writeString('gpt-4o')
    ..writeString('')
    ..writeString('stable')
    ..writeBool(true)
    ..writeString('{}')
    ..writeString('{}')
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeU8(0)
    ..writeString('medium')
    ..writeBool(false)
    ..writeString('wrap')
    ..writeBool(true)
    ..writeString('Ada')
    ..writeBool(false)
    ..writeString('')
    ..writeBool(false)
    ..writeStrings(const <String>['low'])
    ..writeBool(false)
    ..writeString('24h')
    ..writeString('whisper-base');
}

void _writeProjectedNode(BinWriter w, String id, String threadId) {
  w
    ..writeString(id)
    ..writeString(threadId)
    ..writeOptString(null)
    ..writeU8(2)
    ..writeString('Hello binary')
    ..writeOptString('{"model":"gpt-4o"}')
    ..writeI64(1700000000001)
    ..writeU32(0)
    ..writeU32(0)
    ..writeBool(false)
    ..writeBool(true);
}

Uint8List _sampleBootSnapshotBin() {
  final w = BinWriter()..writeU8(kSnapshotBinVersion);
  _writeHealth(w);
  _writeSettings(w);
  w
    ..writeU32(1)
    ..writeString('ollama')
    ..writeString('Ollama')
    ..writeU8(3)
    ..writeString('http://127.0.0.1:11434/v1')
    ..writeString('llama3')
    ..writeString('')
    ..writeBool(false)
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeString('ollama')
    ..writeString('')
    ..writeI64(10)
    ..writeI64(20)
    ..writeBool(true)
    ..writeBool(false)
    ..writeU32(1)
    ..writeString('a-1')
    ..writeString('Bistre')
    ..writeString('General')
    ..writeString('Be concise')
    ..writeU8(1)
    ..writeString('BI')
    ..writeString('bistre')
    ..writeString('ollama')
    ..writeString('llama3')
    ..writeOptU32(700)
    ..writeOptU32(2048)
    ..writeOptU32(950)
    ..writeBool(true)
    ..writeI64(10)
    ..writeU32(1)
    ..writeString('t-1')
    ..writeString('w-1')
    ..writeString('Boot Chat')
    ..writeU8(0)
    ..writeString('rust')
    ..writeString('a-1')
    ..writeBool(true)
    ..writeOptString('n-1')
    ..writeOptString(null)
    ..writeOptString(null)
    ..writeOptString(null)
    ..writeOptU32(null)
    ..writeOptU32(null)
    ..writeOptU32(null)
    ..writeI64(100)
    ..writeI64(200);
  _writeUiPrefs(w);
  w.writeOptString('assistant');
  _writeDefaultModels(w);
  w
    ..writeOptString('t-1')
    ..writeBool(true)
    ..writeOptI64(1234)
    ..writeU32(0)
    ..writeOptString('n-1')
    ..writeU32(0)
    ..writeOptString('draft')
    ..writeU8(1)
    ..writeBytes(_minimalRenderProjectionBin('t-1'))
    ..writeI64(5)
    ..writeStrings(const <String>['n-1'])
    ..writeU32(1);
  _writeProjectedNode(w, 'n-1', 't-1');
  w
    ..writeOptString('prefill')
    ..writeOptI64(5000)
    ..writeStrings(const <String>['n-9'])
    ..writeOptBool(true)
    ..writeU32(0)
    ..writeU32(0)
    // activeGoal = Some(...)
    ..writeU8(1)
    ..writeString('Goal')
    ..writeBool(false)
    ..writeString('in progress')
    ..writeString('flutter test')
    ..writeU8(0)
    ..writeU32(1)
    ..writeU32(4)
    ..writeI64(1500)
    ..writeI64(42);
  return w.takeBytes();
}

void _writeUiPrefs(BinWriter w) {
  w
    ..writeString('compact')
    ..writeString('always')
    ..writeBool(false)
    ..writeBool(true)
    ..writeBool(true)
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeBool(true)
    ..writeBool(false)
    ..writeString('sepia_light')
    ..writeString('sepia_dark')
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeBool(false)
    ..writeBool(true)
    ..writeBool(false)
    ..writeOptString('#1A2B3C');
  for (var i = 0; i < 11; i++) {
    w.writeOptString(null);
  }
  w.writeBool(false);
}

void _writeDefaultModels(BinWriter w) {
  w
    ..writeString('openai')
    ..writeString('test-chat-model')
    ..writeBool(false)
    ..writeString('anthropic')
    ..writeString('test-title-model')
    ..writeString('Short title')
    ..writeBool(true)
    ..writeString('')
    ..writeString('')
    ..writeBool(false)
    ..writeString('gemini')
    ..writeString('test-translate-model')
    ..writeString('French')
    ..writeString('openai')
    ..writeString('test-tts-model')
    ..writeString('openai')
    ..writeString('test-stt-model');
}

Uint8List _sampleThreadSnapshotBin() {
  final w = BinWriter()
    ..writeU8(kSnapshotBinVersion)
    ..writeString('t-1')
    ..writeBool(false)
    ..writeOptI64(999)
    ..writeI64(12)
    // pendingSteering (1)
    ..writeU32(1)
    ..writeString('st-1')
    ..writeString('t-1')
    ..writeOptString(null)
    ..writeString('keep going')
    ..writeString('[]')
    ..writeString('pending')
    ..writeU8(1)
    ..writeI64(500)
    // contextStartPin, checkpoints (0), draft
    ..writeOptString(null)
    ..writeU32(0)
    ..writeOptString(null)
    // pinnedNodeIds, pinnedNodes (0), replyPrefill, spendLimitMicros, excludedNodeIds
    ..writeStrings(const <String>[])
    ..writeU32(0)
    ..writeString('reply')
    ..writeOptI64(null)
    ..writeStrings(const <String>['n-0'])
    // goal = Some(...)
    ..writeU8(1)
    ..writeString('Ship codec')
    ..writeBool(false)
    ..writeString('running')
    ..writeString('flutter test')
    ..writeU8(1)
    ..writeU32(2)
    ..writeU32(6)
    ..writeI64(200)
    // persistentOverride
    ..writeOptBool(false)
    // grounding (1 node, 1 source)
    ..writeU32(1)
    ..writeString('n-1')
    ..writeU32(1)
    ..writeString('https://example.com')
    ..writeString('Example')
    ..writeOptString('snippet')
    // todos (1)
    ..writeU32(1)
    ..writeString('td-1')
    ..writeString('t-1')
    ..writeString('verify')
    ..writeString('run tests')
    ..writeU8(2)
    ..writeU8(1)
    ..writeI64(0)
    ..writeOptString('n-1')
    ..writeOptString(null)
    ..writeU32(1)
    ..writeU8(2)
    ..writeString('flutter test')
    ..writeOptString('tests')
    ..writeI64(100)
    ..writeI64(300)
    // chatFiles (1)
    ..writeU32(1)
    ..writeString('n-1')
    ..writeBool(false)
    ..writeString('notes.md')
    ..writeString('text/markdown')
    ..writeU64(256)
    ..writeString('attachments/notes.md')
    ..writeI64(1700000000001)
    // backgroundTasks (0)
    ..writeU32(0)
    // renderProjection
    ..writeBytes(_minimalRenderProjectionBin('t-1'))
    // threadSummary = Some(...)
    ..writeU8(1)
    ..writeString('t-1')
    ..writeU64(1)
    ..writeU64(0)
    ..writeU64(1)
    ..writeU64(0)
    ..writeU64(100)
    ..writeU64(200)
    ..writeI64(999)
    ..writeI64(12)
    // treeOutline = Some(1)
    ..writeU8(1)
    ..writeU32(1)
    ..writeString('n-1')
    ..writeOptString(null)
    ..writeU8(2)
    ..writeString('Hello')
    ..writeI64(1700000000001)
    // searchHits = Some(1)
    ..writeU8(1)
    ..writeU32(1)
    ..writeString('n-1')
    ..writeString('t-1')
    ..writeString('Boot Chat')
    ..writeString('w-1')
    ..writeU8(2)
    ..writeString('Hello')
    ..writeU32(1)
    ..writeU32(0)
    ..writeU32(5)
    ..writeI64(1700000000001);
  return w.takeBytes();
}

void main() {
  test('decodeBootSnapshotBin decodes projected providers, nodes, goal', () {
    final boot = decodeBootSnapshotBin(_sampleBootSnapshotBin());
    expect(boot.health.coreVersion, '2.8.0');
    expect(boot.health.vaultState, 'unlocked');
    expect(boot.settings.theme, 'night');
    expect(boot.settings.trustPreset, 'guided_craft');
    expect(boot.settings.localSttModelId, 'whisper-base');
    expect(boot.providers.single.dialect, 'custom_openai');
    expect(boot.providers.single.isLocal, isTrue);
    expect(boot.providers.single.requiresApiKey, isFalse);
    expect(boot.assistants.single.defaultMode, 'plan');
    expect(boot.threads.single.id, 't-1');
    expect(kSnapshotBinVersion, 4);
    expect(boot.activeThreadId, 't-1');
    expect(boot.activeNodes, isEmpty);
    expect(boot.activeRenderProjection?.threadId, 't-1');
    expect(boot.activePersistentOverride, isTrue);
    expect(boot.activeGoal?.objective, 'Goal');
    expect(boot.activeGoal?.status, 'active');
    expect(boot.activeGoal?.maxChecks, 4);
    expect(boot.eventCursor, 42);
  });

  test(
    'decodeBootSnapshotBin decodes typed uiPrefs, sidebarTab, defaultModels',
    () {
      final boot = decodeBootSnapshotBin(_sampleBootSnapshotBin());
      expect(boot.uiPrefs.chatDensity, ChatDensity.compact);
      expect(boot.uiPrefs.messageNavVisibility, 'always');
      expect(boot.uiPrefs.showUserAvatar, isFalse);
      expect(boot.uiPrefs.codeSyntaxThemeLight, 'sepia_light');
      expect(boot.uiPrefs.codeSyntaxThemeDark, 'sepia_dark');
      expect(boot.uiPrefs.newChatOnLaunch, isTrue);
      expect(boot.uiPrefs.customTheme.bgCanvas, '#1A2B3C');
      expect(boot.uiPrefs.customTheme.autoContrast, isFalse);
      expect(boot.uiSidebarTab, 'assistant');
      expect(boot.defaultModels.globalProviderId, 'openai');
      expect(boot.defaultModels.globalModelId, 'test-chat-model');
      expect(boot.defaultModels.titleFollowGlobal, isFalse);
      expect(boot.defaultModels.titleProviderId, 'anthropic');
      expect(boot.defaultModels.titleModelId, 'test-title-model');
      expect(boot.defaultModels.titlePromptTemplate, 'Short title');
      expect(boot.defaultModels.translationTargetLanguage, 'French');
      expect(boot.defaultModels.speechModelId, 'test-tts-model');
      expect(boot.defaultModels.sttModelId, 'test-stt-model');
    },
  );

  test('decodeThreadSnapshotBin decodes grounding, goal, outline, hits', () {
    final snap = decodeThreadSnapshotBin(_sampleThreadSnapshotBin());
    expect(snap.threadId, 't-1');
    expect(snap.nodes, isEmpty);
    expect(snap.pendingSteering.single.lane, 'steer');
    expect(snap.goal?.status, 'waiting_tasks');
    expect(snap.persistentOverride, isFalse);
    expect(snap.grounding.single.nodeId, 'n-1');
    expect(snap.grounding.single.title, 'Example');
    expect(snap.todos.single.proofLinks.single.kind, 'command');
    expect(snap.chatFiles.single.name, 'notes.md');
    expect(snap.renderProjection.threadId, 't-1');
    expect(snap.threadSummary?.totalNodes, 1);
    expect(snap.treeOutline?.single.id, 'n-1');
    expect(snap.searchHits?.single.threadTitle, 'Boot Chat');
    expect(snap.searchHits?.single.highlightRanges, const [(start: 0, end: 5)]);
  });

  test('snapshot decoders reject wrong version, truncated, trailing bytes', () {
    final boot = _sampleBootSnapshotBin();
    final thread = _sampleThreadSnapshotBin();

    expect(() => decodeBootSnapshotBin(Uint8List(0)), throwsFormatException);
    expect(() => decodeThreadSnapshotBin(Uint8List(0)), throwsFormatException);

    final badBootVer = Uint8List.fromList(boot)..[0] = kSnapshotBinVersion + 1;
    final badThreadVer = Uint8List.fromList(thread)
      ..[0] = kSnapshotBinVersion + 1;
    expect(() => decodeBootSnapshotBin(badBootVer), throwsFormatException);
    expect(() => decodeThreadSnapshotBin(badThreadVer), throwsFormatException);

    expect(
      () => decodeBootSnapshotBin(boot.sublist(0, boot.length - 1)),
      throwsFormatException,
    );
    expect(
      () => decodeThreadSnapshotBin(thread.sublist(0, thread.length - 1)),
      throwsFormatException,
    );
    expect(
      () => decodeBootSnapshotBin(Uint8List.fromList(<int>[...boot, 0xFF])),
      throwsFormatException,
    );
    expect(
      () => decodeThreadSnapshotBin(Uint8List.fromList(<int>[...thread, 0xFF])),
      throwsFormatException,
    );
  });

  test(
    'EngineSettingMutationResult.fromBin decodes unified u8-tagged AppSettings',
    () {
      final w = BinWriter()..writeU8(1); // settings bin version
      _writeSettings(w);
      _writeUiPrefs(w);
      w
        ..writeU32(1) // schema_version
        ..writeU32(0); // sections
      final res = EngineSettingMutationResult.fromBin(w.takeBytes());
      expect(res.settings.theme, 'night');
      expect(res.settings.trustPreset, 'guided_craft');
      expect(res.settings.unattendedPolicy, 'pause_and_notify');
      expect(res.settings.localSttModelId, 'whisper-base');
      expect(res.projection.settings.trustPreset, 'guided_craft');
    },
  );
}
