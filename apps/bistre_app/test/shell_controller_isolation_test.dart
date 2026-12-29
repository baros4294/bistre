import 'dart:io';

import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/recording_stub_gateway.dart';

const int _kMinProdSloc = 30;
const int _kMaxProdSloc = 450;
const int _kBaselineTotalSloc = 3654;

const List<String> _kDecomposedControllerFiles = <String>[
  'thread_store.dart',
  'thread_store_projection.dart',
  'session_lifecycle_controller.dart',
  'session_post_boot_hydration.dart',
  'folio_controller.dart',
  'folio_controller_delegates.dart',
  'provider_catalog_controller.dart',
  'provider_discovery_probes.dart',
  'voice_controller.dart',
  'voice_live_session.dart',
  'settings_navigation_extension.dart',
  'settings_controller_facade.dart',
  'thread_controller.dart',
  'thread_mutations.dart',
  'live_turn_notifier.dart',
  'live_turn_snapshot.dart',
];

int _countProdSloc(String source) {
  var count = 0;
  for (final raw in source.split('\n')) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.startsWith('//')) continue;
    count++;
  }
  return count;
}

Directory _controllerDir() {
  const rel = 'lib/features/shell/controller';
  final direct = Directory(rel);
  return direct.existsSync() ? direct : Directory('apps/bistre_app/$rel');
}

Future<FolioController> _bootedController() async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await ctrl.lifecycleController.bootstrap('memory');
  await Future<void>.delayed(Duration.zero);
  return ctrl;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('LiveTurnNotifier deltas isolate rebuilds from shell stores', () async {
    final ctrl = await _bootedController();
    addTearDown(ctrl.dispose);
    var liveTicks = 0, threadTicks = 0, catalogTicks = 0, prefsTicks = 0;
    ctrl.liveTurn.addListener(() => liveTicks++);
    ctrl.threadStore.addListener(() => threadTicks++);
    ctrl.catalog.addListener(() => catalogTicks++);
    ctrl.prefs.addListener(() => prefsTicks++);

    final tid = ctrl.activeThread!.id;
    ctrl.liveTurn
      ..coalescePerVsync = false
      ..shouldPace = () => false;
    ctrl.liveTurn.start(tid, 'n-live');
    ctrl.liveTurn.appendThinking(tid, 'plan one', nodeId: 'n-live');
    ctrl.liveTurn.appendText(tid, 'hello world', nodeId: 'n-live');

    expect(liveTicks, 3);
    expect(threadTicks, 0);
    expect(catalogTicks, 0);
    expect(prefsTicks, 0);
    expect(ctrl.liveTurn.value?.text, 'hello world');
    expect(ctrl.liveTurn.value?.resolvedTextWordCount, 2);
    expect(ctrl.liveTurn.value?.resolvedThinkingWordCount, 2);
  });

  test(
    'ProviderCatalogController.fetchModelsForProvider narrows notifications',
    () async {
      final ctrl = await _bootedController();
      addTearDown(ctrl.dispose);
      final providerId = ctrl.providers.first.id;
      var catalogTicks = 0, sessionTicks = 0, prefsTicks = 0, threadTicks = 0;
      ctrl.catalog.addListener(() => catalogTicks++);
      ctrl.session.addListener(() => sessionTicks++);
      ctrl.prefs.addListener(() => prefsTicks++);
      ctrl.threadStore.addListener(() => threadTicks++);

      final count = await ctrl.providerCatalogController.fetchModelsForProvider(
        providerId,
      );

      expect(count, isNotNull);
      expect(catalogTicks, greaterThanOrEqualTo(2));
      expect(sessionTicks, 0);
      expect(prefsTicks, 0);
      expect(threadTicks, 0);
    },
  );

  test(
    'VoiceController applies amplitude deadband and idempotent idle stops',
    () async {
      final ctrl = await _bootedController();
      addTearDown(ctrl.dispose);
      var ampTicks = 0, controlsTicks = 0, transcriptTicks = 0;
      ctrl.voiceController.voiceAmplitudeNotifier.addListener(() => ampTicks++);
      ctrl.voiceControlsState.addListener(() => controlsTicks++);
      ctrl.voiceController.liveVoiceTranscriptNotifier.addListener(
        () => transcriptTicks++,
      );

      ctrl.voiceController.pushVoiceAmplitudeForTest(0.6);
      final afterJump = ampTicks;
      ctrl.voiceController.pushVoiceAmplitudeForTest(
        ctrl.voiceController.voiceAmplitudeNotifier.value + 0.002,
      );
      expect(afterJump, 1);
      expect(ampTicks, afterJump);

      await ctrl.voiceController.stopDictation();
      await ctrl.voiceController.stopSpeaking();
      await ctrl.voiceController.stopLiveVoice();
      expect(controlsTicks, 0);
      expect(transcriptTicks, 0);
    },
  );

  test(
    'LiveTurnNotifier and FolioController handle safe double disposal',
    () async {
      final live = LiveTurnNotifier();
      live.start('t1', 'n1');
      live.dispose();
      live.dispose();
      live.start('t1', 'n2');
      live.appendText('t1', 'ignored');
      live.appendThinking('t1', 'ignored');
      live.setUserScrolling(true);
      live.flush();
      live.clear();

      final ctrl = await _bootedController();
      ctrl.dispose();
      ctrl.dispose();
      expect(ctrl.disposed, isTrue);

      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.lifecycleController.retryBootstrap();
      ctrl.lifecycleController.exitSafeMode();
      await ctrl.lifecycleController.onAppResumed();
      await ctrl.lifecycleController.shutdownEngine();
      expect(ctrl.session.engineShutDown, isTrue);
    },
  );

  test('ThreadController and SettingsNavigationMixin isolate state and guard disposal', () async {
    final ctrl = await _bootedController();
    var threadTicks = 0, catalogTicks = 0, prefsTicks = 0;
    ctrl.threadStore.addListener(() => threadTicks++);
    ctrl.catalog.addListener(() => catalogTicks++);
    ctrl.prefs.addListener(() => prefsTicks++);

    await ctrl.threadController.setActiveThreadMode('plan');
    expect(ctrl.activeThread?.mode, 'plan');
    expect(threadTicks, 1);
    expect(catalogTicks, 0);
    expect(prefsTicks, 0);

    ctrl.openSettings(SettingsTab.general);
    final afterOpen = prefsTicks;
    ctrl.setSettingsTab(SettingsTab.general);
    expect(prefsTicks, afterOpen);

    final tid = ctrl.activeThread!.id;
    ctrl.dispose();
    await ctrl.threadController.selectThread(tid);
    await ctrl.threadController.renameThread(tid, 'Renamed');
    await ctrl.threadController.setActiveThreadMode('act');
    await ctrl.threadController.deleteThread(tid);
    await ctrl.threadController.clearAllThreads();
    expect(ctrl.disposed, isTrue);
  });

  test('decomposed shell controllers satisfy SLOC and em-dash budgets', () {
    final dir = _controllerDir();
    expect(dir.existsSync(), isTrue);
    var totalSloc = 0;
    for (final name in _kDecomposedControllerFiles) {
      final file = File('${dir.path}/$name');
      expect(file.existsSync(), isTrue, reason: '$name must exist');
      final content = file.readAsStringSync();
      final lines = content.split('\n');
      final sloc = _countProdSloc(content);
      totalSloc += sloc;
      expect(
        sloc,
        inInclusiveRange(_kMinProdSloc, _kMaxProdSloc),
        reason: '$name prod SLOC $sloc outside $_kMinProdSloc..=$_kMaxProdSloc',
      );
      expect(
        lines.length,
        lessThanOrEqualTo(_kMaxProdSloc + 1),
        reason: '$name raw lines exceed $_kMaxProdSloc',
      );
      expect(
        content.contains('\u2014'),
        isFalse,
        reason: '$name must not contain em dashes',
      );
    }
    expect(
      totalSloc,
      lessThan(_kBaselineTotalSloc),
      reason: 'total prod SLOC $totalSloc must be < $_kBaselineTotalSloc',
    );
  });
}
