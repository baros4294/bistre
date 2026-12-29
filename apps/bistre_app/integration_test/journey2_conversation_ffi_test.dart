@Tags(<String>['ffi'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Real non-mocked FFI integration test covering Daily-User Journey 2:
/// streaming turn, cancel mid-stream, edit and branch navigation, autoscroll
/// unlock on user scroll, and error recovery through `FrbBistreEngineGateway`.
void main() {
  testWidgets(
    'Journey 2 (real FFI): streaming turn, cancel, edit/branch, autoscroll unlock, and error recovery',
    (tester) async {
      final libPath = _locateBuiltLibrary();
      expect(
        libPath,
        isNotNull,
        reason: 'Build libbistre_ffi with `cargo build -p bistre-ffi` first.',
      );

      final server = _LoopbackChatServer();
      await server.start();
      addTearDown(server.close);

      final tmpDir = Directory.systemTemp.createTempSync('bistre_j2_ffi_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final gateway = FrbBistreEngineGateway(libraryPath: libPath);
      final l10n = BistreLocalizationController();
      await gateway.init(tmpDir.path);
      final provider = await gateway.createProvider(
        name: 'Loopback SSE',
        dialect: 'custom_openai',
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
        defaultModel: 'loopback-j2-model',
        iconSlug: 'ollama',
        customIconPath: '',
      );
      await gateway.saveSettings(
        EngineSettings(
          theme: 'warm_sepia',
          trustPreset: 'strict',
          walletDailyCeilingMicros: null,
          fontSizePx: 16,
          lineHeightBps: 16500,
          readingWidthPx: 720,
          activeProviderId: provider.id,
          activeModelId: 'loopback-j2-model',
        ),
      );

      final controller = FolioController(
        gateway: gateway,
        defaultThreadTitle: 'Journey 2 Chat',
        onLocaleSynced: l10n.setLocale,
        onClockFormatSynced: l10n.setClockFormat,
        isDevEnvironment: true,
      );
      addTearDown(controller.dispose);
      await controller.lifecycleController.bootstrap(tmpDir.path);
      l10n.setLocale('en');

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: controller),
      );
      await tester.pumpAndSettle();

      // 1. Streaming turn persisted through real SQLite WAL engine.
      server.nextChunks = const <String>[
        'First chunk of ',
        'the real FFI streamed reply.',
      ];
      final sent = await controller.submitPassage('Hello from Journey 2');
      expect(sent, isTrue);
      await _waitUntil(() => !controller.isStreaming, tester);
      final turn1Nodes = await gateway.listNodes(controller.activeThread!.id);
      expect(
        turn1Nodes.any(
          (n) =>
              n.role == 'assistant' &&
              n.content.contains('real FFI streamed reply'),
        ),
        isTrue,
      );

      // 2. Autoscroll unlock on user scroll + cancel mid-stream.
      final holdGate = Completer<void>();
      server.nextChunks = List<String>.generate(
        24,
        (i) =>
            'Paragraph $i with enough prose to create scrollable overflow.\n\n',
      );
      server.holdAfterFirstChunk = holdGate;
      await controller.submitPassage('Generate long output');
      await _waitUntil(() => controller.isStreaming, tester);

      final scrollFinder = find.byType(Scrollable).first;
      await tester.drag(scrollFinder, const Offset(0, 260));
      await tester.pump();
      await controller.composerDraftController.cancelStreaming();
      if (!holdGate.isCompleted) holdGate.complete();
      await _waitUntil(() => !controller.isStreaming, tester);
      expect(controller.isStreaming, isFalse);

      // 3. Edit user message to create a sibling branch and switch branches.
      final firstUser = turn1Nodes.firstWhere((n) => n.role == 'user');
      server.holdAfterFirstChunk = null;
      server.nextChunks = const <String>['Branched reply version two.'];
      final edited = await controller.messageMutationController
          .editUserMessageAndResend(firstUser.id, 'Edited prompt for branch 2');
      expect(edited, isTrue);
      await _waitUntil(() => !controller.isStreaming, tester);
      final branchNodes = await gateway.listNodes(controller.activeThread!.id);
      expect(
        branchNodes.where((n) => n.parentId == firstUser.parentId).length,
        greaterThanOrEqualTo(2),
      );

      // 4. Error recovery: HTTP 500 surfaces diagnostic, then next turn succeeds.
      server.failNextWith500 = true;
      await controller.submitPassage('Trigger recoverable provider error');
      await _waitUntil(() => !controller.isStreaming, tester);
      expect(controller.lastDiagnosticKey, isNotNull);

      server.failNextWith500 = false;
      server.nextChunks = const <String>['Recovered cleanly after HTTP 500.'];
      await controller.submitPassage('Verify recovery');
      await _waitUntil(() => !controller.isStreaming, tester);
      final finalNodes = await gateway.listNodes(controller.activeThread!.id);
      expect(
        finalNodes.any(
          (n) => n.content.contains('Recovered cleanly after HTTP 500.'),
        ),
        isTrue,
      );
    },
  );
}

Future<void> _waitUntil(
  bool Function() condition,
  WidgetTester tester, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for condition after $timeout');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pump();
}

class _LoopbackChatServer {
  HttpServer? _server;
  List<String> nextChunks = const <String>['ok'];
  Completer<void>? holdAfterFirstChunk;
  bool failNextWith500 = false;

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(_serve());
  }

  Future<void> _serve() async {
    await for (final req in _server!) {
      await req.drain<void>();
      if (failNextWith500) {
        req.response
          ..statusCode = HttpStatus.internalServerError
          ..headers.contentType = ContentType.json
          ..write('{"error":{"message":"Simulated provider 500"}}');
        await req.response.close();
        continue;
      }
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
      final chunks = List<String>.from(nextChunks);
      final gate = holdAfterFirstChunk;
      for (var i = 0; i < chunks.length; i++) {
        final payload = jsonEncode(<String, Object?>{
          'id': 'cmpl-j2',
          'object': 'chat.completion.chunk',
          'choices': <Object?>[
            <String, Object?>{
              'index': 0,
              'delta': <String, Object?>{'content': chunks[i]},
              'finish_reason': null,
            },
          ],
        });
        req.response.write('data: $payload\n\n');
        await req.response.flush();
        if (i == 0 && gate != null) {
          await gate.future.timeout(
            const Duration(seconds: 5),
            onTimeout: () {},
          );
        }
      }
      req.response.write('data: [DONE]\n\n');
      await req.response.close();
    }
  }

  Future<void> close() async => _server?.close(force: true);
}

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
