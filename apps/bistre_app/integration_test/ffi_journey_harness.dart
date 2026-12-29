import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:flutter_test/flutter_test.dart';

String? locateBuiltBinary(String unixName, String winName) {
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

String? locateFfiLibrary() =>
    locateBuiltBinary('libbistre_ffi.so', 'bistre_ffi.dll');

String? locateDaemonExe() {
  final override = Platform.environment['BISTRE_DAEMON_EXE']?.trim();
  if (override != null && override.isNotEmpty && File(override).existsSync()) {
    return override;
  }
  return locateBuiltBinary('bistre-daemon', 'bistre-daemon.exe');
}

Future<void> stopDaemonForDir(String dataDir) async {
  final daemonExe = locateDaemonExe();
  if (daemonExe == null) return;
  await Process.run(daemonExe, <String>['--stop', '--data-dir', dataDir]);
}

Directory openIsolatedFfiDir(
  FrbBistreEngineGateway gateway, {
  String prefix = 'bistre_journey_ffi_',
}) {
  final tmpDir = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() async {
    await gateway.shutdown();
    await stopDaemonForDir(tmpDir.path);
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });
  return tmpDir;
}

Future<void> waitUntil(
  bool Function() condition, {
  WidgetTester? tester,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for condition after $timeout');
    }
    if (tester != null) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    } else {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
  if (tester != null) {
    await tester.pump();
  }
}

Future<int> reserveClosedLoopbackPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

/// Deterministic local loopback HTTP server implementing `/v1/models` and
/// `/v1/chat/completions` SSE streaming for real Rust FFI E2E tests.
class LoopbackProviderServer {
  HttpServer? _server;

  List<String> modelIds = <String>['journey-chat-model', 'journey-fast-model'];
  List<String> nextChunks = const <String>['Loopback FFI reply.'];
  Completer<void>? holdAfterFirstChunk;
  Completer<void>? firstChunkSent;
  int? failNextChatStatus;
  int? failNextModelsStatus;
  bool abortNextModelsConnection = false;
  int chatRequestCount = 0;
  int modelsRequestCount = 0;

  int get port => _server!.port;
  String get baseUrl => 'http://127.0.0.1:$port/v1';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(close);
    unawaited(_serve());
  }

  Future<void> _serve() async {
    await for (final req in _server!) {
      unawaited(_handleRequest(req));
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      await req.drain<void>();
      if (req.method == 'GET') {
        modelsRequestCount++;
        if (abortNextModelsConnection) {
          abortNextModelsConnection = false;
          final socket = await req.response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        final status = failNextModelsStatus;
        if (status != null) {
          req.response
            ..statusCode = status
            ..headers.contentType = ContentType.json
            ..write('{"error":{"message":"Simulated models HTTP $status"}}');
          await req.response.close();
          return;
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, Object?>{
            'data': <Map<String, String>>[
              for (final id in modelIds) <String, String>{'id': id},
            ],
          }),
        );
        await req.response.close();
        return;
      }

      chatRequestCount++;
      final errStatus = failNextChatStatus;
      if (errStatus != null) {
        req.response
          ..statusCode = errStatus
          ..headers.contentType = ContentType.json
          ..write('{"error":{"message":"Simulated provider HTTP $errStatus"}}');
        await req.response.close();
        return;
      }

      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
      final chunks = List<String>.from(nextChunks);
      final gate = holdAfterFirstChunk;
      final sentSignal = firstChunkSent;
      for (var i = 0; i < chunks.length; i++) {
        final payload = jsonEncode(<String, Object?>{
          'id': 'cmpl-loopback',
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
        if (i == 0) {
          if (sentSignal != null && !sentSignal.isCompleted) {
            sentSignal.complete();
          }
          if (gate != null) {
            await gate.future.timeout(
              const Duration(seconds: 8),
              onTimeout: () {},
            );
          }
        }
      }
      req.response.write(
        'data: {"choices":[],"usage":{"prompt_tokens":24,"completion_tokens":12}}\n\n'
        'data: [DONE]\n\n',
      );
      await req.response.close();
    } on SocketException catch (_) {
      // Client cancelled stream mid-flight.
    } on HttpException catch (_) {
      // Client disconnected mid-stream.
    }
  }

  Future<void> close() async => _server?.close(force: true);
}
