@Tags(<String>['ffi'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_app/bridge/api.dart'
    show
        BistreNativeBridge,
        DesktopAudioDevice,
        audioListDevices,
        audioPlayWavBytes,
        audioProbe,
        audioSetVolume,
        audioStartMicCapture,
        audioStopMicCapture,
        audioStopPlayback,
        reclaimIdleMemoryIfAvailable;
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/features/chat/markdown/streaming_markdown_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final gateway = FrbBistreEngineGateway(libraryPath: _locateBuiltLibrary());

  test('FRB round-trip: init, assistants list, providers, OS vault key, and unconfigured send', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    final health = await gateway.init(tmpDir.path);
    final pubspecVersion = RegExp(
      r'^version: (\d+\.\d+\.\d+)',
      multiLine: true,
    ).firstMatch(File('pubspec.yaml').readAsStringSync())?.group(1);
    expect(
      (health.coreVersion, health.walModeActive, health.statusKey),
      (pubspecVersion, true, 'diag.ok'),
    );
    expect(health.schemaVersion, 1);

    final initialAssistants = await gateway.listAssistants();
    expect(initialAssistants.map((a) => a.name), <String>['Default']);
    await expectLater(
      () => gateway.deleteAssistant(initialAssistants.first.id),
      throwsA(
        predicate<Object>(
          (e) => e.toString().contains('cannot_delete_last_assistant'),
        ),
      ),
    );
    final customAssistant = await gateway.createAssistant(
      name: 'Researcher',
      roleSubtitle: 'Citation checker',
      systemPrompt: 'Verify every claim.',
      defaultMode: 'plan',
      badgeCode: 'RS',
    );
    expect(
      (
        customAssistant.name,
        customAssistant.defaultMode,
        customAssistant.isBuiltin,
      ),
      ('Researcher', 'plan', false),
    );
    final updatedAssistant = await gateway.updateAssistant(
      assistantId: customAssistant.id,
      name: 'Senior Researcher',
      temperatureMilli: 350,
      maxOutputTokens: 2048,
      topPMilli: 900,
    );
    expect(
      (
        updatedAssistant.name,
        updatedAssistant.temperatureMilli,
        updatedAssistant.maxOutputTokens,
        updatedAssistant.topPMilli,
      ),
      ('Senior Researcher', 350, 2048, 900),
    );
    final clearedAssistant = await gateway.updateAssistant(
      assistantId: customAssistant.id,
      clearTemperature: true,
      clearMaxOutputTokens: true,
      clearTopP: true,
    );
    expect(
      (
        clearedAssistant.temperatureMilli,
        clearedAssistant.maxOutputTokens,
        clearedAssistant.topPMilli,
      ),
      (null, null, null),
    );
    await gateway.deleteAssistant(customAssistant.id);
    expect((await gateway.listAssistants()).length, 1);

    final presets = gateway.providerPresets();
    expect(presets.length, 5);
    expect(
      presets.firstWhere((p) => p.name == 'Custom'),
      isA<EngineProviderPreset>()
          .having((p) => p.defaultBaseUrl, 'url', 'http://127.0.0.1:11434/v1')
          .having((p) => p.requiresApiKey, 'requiresApiKey', isFalse),
    );

    final providers = await gateway.listProviders();
    expect(providers.map((p) => p.id).toSet(), <String>{
      'openai',
      'google_gemini',
      'anthropic',
      'openrouter',
    });
    await gateway.deleteProvider('anthropic');
    expect((await gateway.listProviders()).length, 3);

    final withKey = await gateway.setProviderApiKey(
      providerId: 'openai',
      apiKey: 'sk-live-test-key-4321',
    );
    expect((withKey.hasApiKey, withKey.keyHint), (true, '••••4321'));
    final cleared = await gateway.clearProviderApiKey('openai');
    expect(cleared.hasApiKey, isFalse);

    final thread = await gateway.createThread(
      'Live FFI Chat',
      'chat',
      topic: 'general',
    );
    await expectLater(
      () => gateway.sendAndStreamReply(
        threadId: thread.id,
        userContent: 'Should require provider',
      ),
      throwsA(
        predicate<Object>(
          (e) => e.toString().contains('diag.provider.not_configured'),
        ),
      ),
    );
  });

  test(
    'FRB round-trip: post_boot_idle_reclaim succeeds over daemon IPC',
    () async {
      final tmpDir = _openIsolatedTempDir(gateway);
      final health = await gateway.init(tmpDir.path);
      expect(health.statusKey, 'diag.ok');

      await reclaimIdleMemoryIfAvailable();
      await reclaimIdleMemoryIfAvailable();

      final thread = await gateway.createThread('Post-Reclaim Thread', 'chat');
      expect(thread.title, 'Post-Reclaim Thread');
    },
  );

  test('FRB round-trip: live HTTP/SSE stream, usage metrics, cron, memory, and token estimation', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    await gateway.init(tmpDir.path);
    final server = await _startLoopbackProviderServer();
    final (custom, thread, userNode, nodesAfterStream) =
        await _streamOneLoopbackTurn(gateway, server);

    expect(custom.iconSlug, 'ollama');
    expect(
      (await gateway.fetchProviderModels(custom.id)).map((m) => m.id),
      contains('local-ffi-model'),
    );
    expect(nodesAfterStream.length, 2);
    expect(nodesAfterStream.last.content, 'Streamed over real Rust HTTP');
    expect(
      (
        nodesAfterStream.last.usageMeta?.inputTokens,
        nodesAfterStream.last.usageMeta?.outputTokens,
      ),
      (42, 18),
    );

    final savedJob = await gateway.upsertCronJob(
      const EngineCronJob(
        name: 'Nightly summary',
        scheduleExpr: '0 3 * * *',
        prompt: 'Summarize yesterday',
        mode: 'plan',
      ),
    );
    expect(savedJob.id, isNotEmpty);
    expect(savedJob.mode, 'plan');
    final jobs = await gateway.listCronJobs();
    expect(
      jobs.firstWhere((j) => j.id == savedJob.id).scheduleExpr,
      '0 3 * * *',
    );

    final memory = await gateway.upsertMemoryEntry(
      scope: 'global',
      scopeId: 'default',
      key: 'tone',
      content: 'Prefers short answers',
      pinned: true,
    );
    expect(memory.id, isNotEmpty);
    expect(
      (await gateway.listMemoryEntries())
          .firstWhere((m) => m.id == memory.id)
          .pinned,
      isTrue,
    );

    final emptyUsage = await gateway.contextBreakdown(
      thread.id,
      nodesAfterStream.last.id,
    );
    final usage = await gateway.contextBreakdown(
      thread.id,
      nodesAfterStream.last.id,
      draft: 'a draft of about forty characters long..',
    );
    final longerUsage = await gateway.contextBreakdown(
      thread.id,
      nodesAfterStream.last.id,
      draft: 'a draft of about forty characters long.. extended with additional words for monotonic estimation',
    );
    expect(usage.tokensOf('messages'), greaterThan(0));
    expect(
      (
        emptyUsage.tokensOf('draft'),
        usage.tokensOf('draft'),
        longerUsage.tokensOf('draft') > usage.tokensOf('draft'),
      ),
      (0, 9, true),
    );
    expect(
      usage.totalSent,
      usage.categories
          .where((c) => c.sent)
          .fold<int>(0, (sum, c) => sum + c.tokens),
    );
    final summary = await gateway.listThreadSummary(thread.id);
    expect((summary.totalNodes, summary.userTurns), (2, 1));
    final outline = await gateway.listTreeOutline(thread.id);
    expect(outline.length, 2);
    final around = await gateway.listNodesWindowAround(
      threadId: thread.id,
      anchorNodeId: userNode.id,
      before: 5,
      after: 5,
    );
    expect(around.length, 2);
    expect(
      await gateway.listUnreadDoneSummary(),
      isA<List<EngineUnreadDoneEntry>>(),
    );
    expect(await gateway.getCheckpointBlob('missing-cp'), isNull);
    final hits = await gateway.searchNodes('native', threadId: thread.id);
    expect(hits.first.nodeId, userNode.id);
  });

  test('FRB round-trip: export, WAL backup, durable runs, steering, and restart persistence', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    await gateway.init(tmpDir.path);
    await gateway.deleteProvider('anthropic');
    final server = await _startLoopbackProviderServer();
    final (_, thread, _, _) = await _streamOneLoopbackTurn(gateway, server);

    final mdExport = await gateway.exportThread(
      threadId: thread.id,
      format: 'markdown',
    );
    expect(mdExport, contains('Streamed over real Rust HTTP'));
    final jsonExport = await gateway.exportThread(
      threadId: thread.id,
      format: 'json',
    );
    expect(jsonExport, contains('local-ffi-model'));

    final backupFile = File('${tmpDir.path}/backup.sqlite3');
    await gateway.backupDatabase(backupFile.path);
    expect(backupFile.existsSync(), isTrue);
    expect(backupFile.lengthSync(), greaterThan(4096));

    final stats = await gateway.getStorageStats();
    expect(stats.schemaVersion, 1);
    expect(stats.dbSizeBytes, greaterThan(0));

    expect(await gateway.listAgentRuns(threadId: thread.id), isNotEmpty);
    final steered = await gateway.enqueueSteering(
      threadId: thread.id,
      content: 'Follow up cleanly after tool check',
    );
    final pendingSteers = await gateway.listPendingSteering(thread.id);
    expect(pendingSteers.map((s) => s.id), <String>[steered.id]);
    await gateway.deleteSteering(steered.id);
    expect(await gateway.listPendingSteering(thread.id), isEmpty);
    expect((await gateway.powerGuardStatus()).platform, isNotEmpty);

    const draftText = 'Unsent draft persisted across Rust engine restart';
    await gateway.saveDraft(thread.id, draftText);
    await gateway.shutdown();

    final reopenedHealth = await gateway.init(tmpDir.path);
    expect(reopenedHealth.schemaVersion, 1);
    expect((reopenedHealth.threadCount, reopenedHealth.nodeCount), (1, 2));
    expect(
      (await gateway.listProviders()).any((p) => p.id == 'anthropic'),
      isFalse,
    );
    expect(await gateway.loadDraft(thread.id), draftText);

    final reloadedSettings = await gateway.loadSettings();
    expect(
      (
        reloadedSettings.theme,
        reloadedSettings.isWalletUnlimited,
        reloadedSettings.fontSizePx,
        reloadedSettings.readingWidthPx,
        reloadedSettings.activeModelId,
      ),
      ('night', true, 18, 880, 'local-ffi-model'),
    );
  });

  test('FRB round-trip: projects, thread mutations, exclusions, settings bundle, wallet, MCP, and wipe', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    await gateway.init(tmpDir.path);

    expect(gateway.dialectDescriptors().length, 4);
    expect(gateway.defaultTitlePrompt(), isNotEmpty);
    expect(
      gateway
          .resolveProviderEndpoint('openai', 'https://api.openai.com/v1')
          .modelsUrl,
      contains('/models'),
    );

    final thread = await gateway.createThread('Expanded FFI', 'act');
    final updated = await gateway.updateThread(
      threadId: thread.id,
      title: 'Renamed FFI',
      isPinned: true,
    );
    expect((updated.title, updated.isPinned), ('Renamed FFI', true));

    final n1 = await gateway.appendNode(
      threadId: thread.id,
      role: 'user',
      content: 'First manual node',
    );
    final n2 = await gateway.appendNode(
      threadId: thread.id,
      parentId: n1.id,
      role: 'assistant',
      content: 'Second manual node',
    );
    expect(
      (await gateway.listNodesWindow(threadId: thread.id, limit: 10)).length,
      2,
    );
    expect(await gateway.threadHistoryRev(thread.id), greaterThan(0));
    expect(await gateway.getThreadSpendMicros(thread.id), 0);

    await gateway.setNodeExcluded(
      threadId: thread.id,
      nodeId: n2.id,
      excluded: true,
    );
    expect(await gateway.listExcludedNodes(thread.id), <String>[n2.id]);
    await gateway.setContextStartPin(threadId: thread.id, nodeId: n1.id);
    expect(await gateway.getContextStartPin(thread.id), n1.id);

    await gateway.setKvMeta('ffi.probe.key', 'probe-val');
    expect(await gateway.getKvMeta('ffi.probe.key'), 'probe-val');
    final exportedSettings = await gateway.exportSettingsJson();
    expect(exportedSettings, contains('provider_stateless_default'));

    await gateway.setMcpToken(serverId: 'srv-ffi', token: 'tok-123');
    final hasToken = await gateway.hasMcpToken('srv-ffi');
    final dailySpend = await gateway.getWalletDailySpendMicros();
    final storageFiles = await gateway.listStorageFiles();
    final skillsState = await gateway.listSkillsState(threadId: thread.id);
    final checkpoints = await gateway.listCheckpoints(thread.id);
    expect((hasToken, dailySpend, checkpoints.isEmpty), (true, 0, true));
    expect(storageFiles, isA<List<Object>>());
    expect(skillsState, isA<List<Object>>());

    await gateway.requestDataWipe();
    final pendingBefore = await gateway.dataWipePending();
    final cancelledWipe = await gateway.cancelDataWipe();
    final pendingAfter = await gateway.dataWipePending();
    expect((pendingBefore, cancelledWipe, pendingAfter), (true, true, false));

    await gateway.clearDiagnosticLog();
    expect(await gateway.getDiagnosticLog(), isA<String>());
    await gateway.deleteThread(thread.id);
  });

  test('binary FFI wire round-trip: display frame, stream delta, render and settings projections', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    await gateway.init(tmpDir.path);

    final frame = projectDisplayFrame('# Title\n\nHello **world** `code`');
    expect(frame.blocks.length, greaterThanOrEqualTo(2));

    final diff = projectDiffFrameOrNull(
      '--- a/x.rs\n+++ b/x.rs\n@@ -1,2 +1,2 @@\n-old\n+new\n',
    );
    expect(diff, isNotNull);
    expect((diff!.added, diff.removed), (1, 1));

    final tracker = StreamingMarkdownTracker();
    addTearDown(tracker.dispose);
    tracker.sync(streamId: 's1', rope: null, markdown: 'First block\n\n');
    tracker.sync(
      streamId: 's1',
      rope: null,
      markdown: 'First block\n\nSecond block',
    );
    expect(tracker.blocks.length, greaterThanOrEqualTo(2));

    final settingsProj = await gateway.getSettingsProjection();
    expect(settingsProj.sections, isNotEmpty);
    final beforeShow = settingsProj.uiPrefs.showUserAvatar;
    final mutated = await gateway.applySettingMutation(
      EngineSettingMutation.boolValue('show_user_avatar', !beforeShow),
    );
    expect(mutated.uiPrefs?.showUserAvatar, !beforeShow);
    expect(mutated.projection.uiPrefs.showUserAvatar, !beforeShow);

    final thread = await gateway.createThread(
      'Binary Projection Thread',
      'chat',
      topic: 'general',
    );
    final proj = await gateway.getThreadRenderProjection(
      EngineRenderProjectionRequest(threadId: thread.id),
    );
    expect(proj.threadId, thread.id);

    await gateway.setKvMeta(
      'settings.ui_prefs',
      '{"chatDensity":"compact","sidebarTab":"assistant","customTheme":{"bgCanvas":"#1A2B3C","autoContrast":false}}',
    );
    await gateway.setKvMeta(
      'settings.default_models',
      '{"globalProviderId":"openai","globalModelId":"test-chat-model","titleFollowGlobal":false,"translationTargetLanguage":"French","sttModelId":"test-stt-model"}',
    );
    final boot = await gateway.loadBootSnapshot();
    expect(boot, isNotNull);
    expect(boot!.uiPrefs.chatDensity.name, 'compact');
    expect(boot.uiPrefs.customTheme.bgCanvas, '#1A2B3C');
    expect(boot.uiPrefs.customTheme.autoContrast, isFalse);
    expect(boot.uiSidebarTab, 'assistant');
    expect(boot.defaultModels.globalProviderId, 'openai');
    expect(boot.defaultModels.globalModelId, 'test-chat-model');
    expect(boot.defaultModels.titleFollowGlobal, isFalse);
    expect(boot.defaultModels.translationTargetLanguage, 'French');
    expect(boot.defaultModels.sttModelId, 'test-stt-model');
  });

  test('FRB round-trip: unified desktop Rust FFI audio (devices, volume, probe, WAV playback, mic capture)', () async {
    // Exercises compiled libbistre_ffi directly with zero mocks.
    BistreNativeBridge.ensureInitialized(libraryPath: _locateBuiltLibrary());
    final devices = await audioListDevices();
    expect(devices, isA<List<DesktopAudioDevice>>());

    final muted = await audioSetVolume(volume: 0.4, muted: true);
    expect(muted.muted, isTrue);
    expect(muted.volume, closeTo(0.4, 0.01));
    final restored = await audioSetVolume(volume: 1.0);
    expect(restored.muted, isFalse);
    expect(restored.volume, closeTo(1.0, 0.01));

    // Corrupt WAV must be rejected with a structured <Failure>: <Cause>. <Fix> error.
    await expectLater(
      () => audioPlayWavBytes(wavBytes: const <int>[1, 2, 3, 4]),
      throwsA(
        predicate<Object>(
          (e) => '$e'.contains('Audio playback failed:') && '$e'.contains('. '),
        ),
      ),
    );

    // Valid 5 ms silent 16 kHz mono PCM16 WAV either succeeds or returns a structured no-device error on headless hosts.
    final silentWav = _buildSilentPcm16Wav();
    try {
      await audioPlayWavBytes(wavBytes: silentWav);
    } on Object catch (e) {
      final msg = '$e';
      expect(msg, contains('Audio playback failed:'));
      expect(msg, contains('. '));
    }
    await audioStopPlayback();

    // Mic capture either starts/stops cleanly or returns a structured no-input / permission error on headless hosts.
    try {
      await audioStartMicCapture(onFrame: (_, _) {}, onError: (_) {});
      await audioStopMicCapture();
    } on Object catch (e) {
      final msg = '$e';
      expect(
        msg.contains('Microphone capture failed:') ||
            msg.contains('Microphone permission denied:'),
        isTrue,
        reason: 'Unexpected unstructured mic error: $msg',
      );
    }

    final report = await audioProbe();
    expect(report.backend, isNotEmpty);
    expect(report.playback, isNotEmpty);
    expect(report.capture, isNotEmpty);
  });

  test('FRB round-trip: daemon background run continuity across client disconnect and daemon restart', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    await gateway.init(tmpDir.path);
    final server = await _startLoopbackProviderServer();
    final (_, thread, _, _) = await _streamOneLoopbackTurn(gateway, server);

    // Disconnect client while leaving bistre-daemon running, then reattach.
    await gateway.shutdown();
    final reattached = await gateway.init(tmpDir.path);
    expect((reattached.statusKey, reattached.walModeActive), ('diag.ok', true));
    expect((await gateway.listNodes(thread.id)).length, 2);

    // Stop daemon process and verify auto-restart preserves SQLite WAL state.
    await gateway.shutdown();
    final daemonExe = _locateDaemonExe();
    if (daemonExe != null) {
      await Process.run(daemonExe, <String>[
        '--stop',
        '--data-dir',
        tmpDir.path,
      ]);
    }
    final restarted = await gateway.init(tmpDir.path);
    expect((restarted.statusKey, restarted.threadCount), ('diag.ok', 1));
    expect((await gateway.listNodes(thread.id)).length, 2);
  });
}

Uint8List _buildSilentPcm16Wav({int durationMs = 5}) {
  const sampleRate = 16000;
  const channels = 1;
  const bitsPerSample = 16;
  final dataBytes =
      (sampleRate * channels * (bitsPerSample ~/ 8) * durationMs) ~/ 1000;
  final buffer = ByteData(44 + dataBytes);
  final bytes = buffer.buffer.asUint8List();
  bytes
    ..setRange(0, 4, ascii.encode('RIFF'))
    ..setRange(8, 12, ascii.encode('WAVE'))
    ..setRange(12, 16, ascii.encode('fmt '))
    ..setRange(36, 40, ascii.encode('data'));
  buffer
    ..setUint32(4, 36 + dataBytes, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, channels, Endian.little)
    ..setUint32(24, sampleRate, Endian.little)
    ..setUint32(28, sampleRate * channels * 2, Endian.little)
    ..setUint16(32, channels * 2, Endian.little)
    ..setUint16(34, bitsPerSample, Endian.little)
    ..setUint32(40, dataBytes, Endian.little);
  return bytes;
}

Directory _openIsolatedTempDir(FrbBistreEngineGateway gateway) {
  final tmpDir = Directory.systemTemp.createTempSync('bistre_ffi_e2e_');
  addTearDown(() async {
    await gateway.shutdown();
    final daemonExe = _locateDaemonExe();
    if (daemonExe != null) {
      await Process.run(daemonExe, <String>[
        '--stop',
        '--data-dir',
        tmpDir.path,
      ]);
    }
    if (tmpDir.existsSync()) {
      tmpDir.deleteSync(recursive: true);
    }
  });
  return tmpDir;
}

String? _locateDaemonExe() {
  final override = Platform.environment['BISTRE_DAEMON_EXE']?.trim();
  if (override != null && override.isNotEmpty && File(override).existsSync()) {
    return override;
  }
  final name = Platform.isWindows ? 'bistre-daemon.exe' : 'bistre-daemon';
  var dir = Directory.current.absolute;
  for (var depth = 0; depth < 6; depth++) {
    if (File('${dir.path}${Platform.pathSeparator}Cargo.toml').existsSync()) {
      for (final profile in const <String>['debug', 'release']) {
        final candidate = File(
          '${dir.path}${Platform.pathSeparator}target'
          '${Platform.pathSeparator}$profile${Platform.pathSeparator}$name',
        );
        if (candidate.existsSync()) return candidate.path;
      }
      break;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  return null;
}

Future<HttpServer> _startLoopbackProviderServer() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  unawaited(() async {
    await for (final req in server) {
      if (req.method == 'GET') {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, Object?>{
            'data': <Map<String, String>>[
              <String, String>{'id': 'local-ffi-model'},
            ],
          }),
        );
        await req.response.close();
      } else {
        req.response.headers.set('content-type', 'text/event-stream');
        req.response.write(
          'data: {"choices":[{"delta":{"content":"Streamed over real Rust HTTP"}}],"usage":{"prompt_tokens":42,"completion_tokens":18}}\n\n'
          'data: [DONE]\n\n',
        );
        await req.response.close();
      }
    }
  }());
  return server;
}

Future<(EngineProvider, EngineThread, EngineNode, List<EngineNode>)>
_streamOneLoopbackTurn(
  FrbBistreEngineGateway gateway,
  HttpServer server,
) async {
  final custom = await gateway.createProvider(
    name: 'Local Loopback',
    dialect: 'custom_openai',
    baseUrl: 'http://127.0.0.1:${server.port}/v1',
    defaultModel: 'local-ffi-model',
    iconSlug: 'ollama',
    customIconPath: '',
  );
  await gateway.saveSettings(
    EngineSettings(
      theme: 'night',
      locale: 'vi',
      trustPreset: 'strict',
      walletDailyCeilingMicros: null,
      fontSizePx: 18,
      lineHeightBps: 17500,
      readingWidthPx: 880,
      activeProviderId: custom.id,
      activeModelId: 'local-ffi-model',
    ),
  );
  final thread = await gateway.createThread(
    'Live FFI Chat',
    'chat',
    topic: 'general',
  );
  final finishCompleter = Completer<void>();
  final sub = gateway.subscribeEvents().listen((event) {
    if (event is RunFinishedEvent &&
        event.threadId == thread.id &&
        !finishCompleter.isCompleted) {
      finishCompleter.complete();
    }
  });
  final userNode = await gateway.sendAndStreamReply(
    threadId: thread.id,
    userContent: 'Tiếng Việt: مرحبا FTS5 native bridge',
  );
  await finishCompleter.future.timeout(const Duration(seconds: 5));
  await sub.cancel();
  final nodesAfterStream = await gateway.listNodes(thread.id);
  return (custom, thread, userNode, nodesAfterStream);
}

/// On Linux/Windows locates the compiled `libbistre_ffi.so` / `bistre_ffi.dll`
/// from the workspace `target/` directory for live FFI round-trip tests.
String? _locateBuiltLibrary() {
  final name = Platform.isWindows ? 'bistre_ffi.dll' : 'libbistre_ffi.so';
  var dir = Directory.current.absolute;
  for (var depth = 0; depth < 6; depth++) {
    if (File('${dir.path}${Platform.pathSeparator}Cargo.toml').existsSync()) {
      for (final profile in const <String>['debug', 'release']) {
        final candidate = File(
          '${dir.path}${Platform.pathSeparator}target'
          '${Platform.pathSeparator}$profile${Platform.pathSeparator}$name',
        );
        if (candidate.existsSync()) return candidate.path;
      }
      break;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  return null;
}
