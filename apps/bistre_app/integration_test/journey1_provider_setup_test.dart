@Tags(<String>['ffi'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

Directory _openIsolatedTempDir(FrbBistreEngineGateway gateway) {
  final tmpDir = Directory.systemTemp.createTempSync('bistre_journey1_ffi_');
  addTearDown(() async {
    await gateway.shutdown();
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });
  return tmpDir;
}

String? _locateBuiltBinary(String unixName, String winName) {
  final name = Platform.isWindows ? winName : unixName;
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

Future<HttpServer> _startCatalogLoopbackServer() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  unawaited(() async {
    await for (final req in server) {
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode(<String, Object?>{
          'data': <Map<String, String>>[
            <String, String>{'id': 'journey1-chat-model'},
            <String, String>{'id': 'journey1-fast-model'},
          ],
        }),
      );
      await req.response.close();
    }
  }());
  return server;
}

void main() {
  final libPath = _locateBuiltBinary('libbistre_ffi.so', 'bistre_ffi.dll');
  final gateway = FrbBistreEngineGateway(libraryPath: libPath);

  test('Journey 1: first launch seeds Big 4 built-in providers and 5 presets with zero extra presets', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    final health = await gateway.init(tmpDir.path);
    expect(health.statusKey, 'diag.ok');
    expect(health.walModeActive, isTrue);

    final presets = gateway.providerPresets();
    expect(presets.length, 5);
    expect(presets.map((p) => p.dialect).toSet(), <String>{
      'openai',
      'anthropic',
      'google_gemini',
      'custom_openai',
    });
    expect(
      presets.any((p) => p.name.toLowerCase().contains('openrouter')),
      isTrue,
    );

    final providers = await gateway.listProviders();
    expect(providers.map((p) => p.id).toSet(), <String>{
      'openai',
      'google_gemini',
      'anthropic',
      'openrouter',
    });
    expect(providers.every((p) => !p.hasApiKey), isTrue);
  });

  test('Journey 1: provider config, multi-key vault save/read/promote/remove, and loopback catalog auto-fill', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    final ctrl = FolioController(gateway: gateway, defaultThreadTitle: 'Chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap(tmpDir.path);
    final server = await _startCatalogLoopbackServer();

    final created = await gateway.createProvider(
      name: 'Local Journey Server',
      dialect: 'custom_openai',
      baseUrl: 'http://127.0.0.1:${server.port}/v1',
      defaultModel: '',
      iconSlug: 'ollama',
      customIconPath: '',
    );
    expect(created.name, 'Local Journey Server');

    final withPrimary = await gateway.setProviderApiKey(
      providerId: created.id,
      apiKey: 'sk-journey1-primary-1111',
    );
    expect((withPrimary.hasApiKey, withPrimary.keyHint), (true, '••••1111'));

    final added = await ctrl.providerCatalogController.addProviderApiKey(
      created.id,
      'sk-journey1-backup-2222',
    );
    expect(added, isTrue);
    expect(await gateway.getProviderApiKeys(created.id), <String>[
      'sk-journey1-primary-1111',
      'sk-journey1-backup-2222',
    ]);

    final promoted = await ctrl.providerCatalogController.promoteProviderApiKey(
      created.id,
      1,
    );
    expect(promoted, isTrue);
    expect(await gateway.getProviderApiKeys(created.id), <String>[
      'sk-journey1-backup-2222',
      'sk-journey1-primary-1111',
    ]);

    final removed = await ctrl.providerCatalogController.removeProviderApiKeyAt(
      created.id,
      1,
    );
    expect(removed, isTrue);
    expect(await gateway.getProviderApiKeys(created.id), <String>[
      'sk-journey1-backup-2222',
    ]);

    final models = await gateway.fetchProviderModels(created.id);
    expect(
      models.map((m) => m.id),
      containsAll(<String>['journey1-chat-model', 'journey1-fast-model']),
    );

    final updated = await gateway.updateProvider(
      providerId: created.id,
      defaultModel: models.first.id,
    );
    expect(updated.defaultModel, 'journey1-chat-model');

    await ctrl.modelCatalogController.ensureCachedModelsLoaded(created.id);
    expect(
      ctrl.modelsForProvider(created.id).map((m) => m.id),
      contains('journey1-chat-model'),
    );
  });

  test('Journey 1: cold empty state fails closed and offline provider recovers when endpoint comes online', () async {
    final tmpDir = _openIsolatedTempDir(gateway);
    await gateway.init(tmpDir.path);

    for (final p in await gateway.listProviders()) {
      await gateway.deleteProvider(p.id);
    }
    expect(await gateway.listProviders(), isEmpty);

    final thread = await gateway.createThread('Cold Start', 'chat');
    await expectLater(
      () => gateway.sendAndStreamReply(
        threadId: thread.id,
        userContent: 'Hello without provider',
      ),
      throwsA(
        predicate<Object>(
          (e) => e.toString().contains('diag.provider.not_configured'),
        ),
      ),
    );

    // Bind and immediately close a loopback socket to obtain a deterministic closed port.
    final closedSocket = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final deadPort = closedSocket.port;
    await closedSocket.close();

    final offline = await gateway.createProvider(
      name: 'Offline Endpoint',
      dialect: 'custom_openai',
      baseUrl: 'http://127.0.0.1:$deadPort/v1',
      defaultModel: 'offline-model',
      iconSlug: 'server',
      customIconPath: '',
    );
    await expectLater(
      () => gateway.fetchProviderModels(offline.id),
      throwsA(isA<Object>()),
    );

    // Recover by updating baseUrl to a live loopback catalog server.
    final liveServer = await _startCatalogLoopbackServer();
    await gateway.updateProvider(
      providerId: offline.id,
      baseUrl: 'http://127.0.0.1:${liveServer.port}/v1',
    );
    final recovered = await gateway.fetchProviderModels(offline.id);
    expect(recovered.map((m) => m.id), contains('journey1-chat-model'));
  });
}
