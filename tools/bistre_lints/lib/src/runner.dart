import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:bistre_lints/src/ast_visitor.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/notifier_decls.dart';
import 'package:bistre_lints/src/target_path.dart';

export 'package:bistre_lints/src/ast_visitor.dart' show lintCompilationUnit;

const Set<String> _skippedDirNames = <String>{
  '.dart_tool',
  '.git',
  'build',
  'android',
  'windows',
  'linux',
  'macos',
  'ios',
  'web',
};

/// Discovers all non-generated `.dart` files under [targetPaths].
/// Throws [ArgumentError] if a target path does not exist.
List<String> collectDartFiles(List<String> targetPaths) {
  final files = <String>[];
  final seen = <String>{};
  for (final raw in targetPaths) {
    final type = FileSystemEntity.typeSync(raw);
    if (type == FileSystemEntityType.notFound) {
      throw ArgumentError.value(raw, 'targetPaths', 'Path does not exist');
    }
    if (type == FileSystemEntityType.file) {
      final abs = File(raw).absolute.path;
      if (abs.endsWith('.dart') &&
          !isGeneratedDartPath(abs) &&
          seen.add(normalizePath(abs))) {
        files.add(abs);
      }
      continue;
    }
    _walkDirectory(Directory(raw).absolute, files, seen);
  }
  files.sort();
  return files;
}

void _walkDirectory(Directory dir, List<String> out, Set<String> seen) {
  for (final entity in dir.listSync(followLinks: false)) {
    if (entity is Directory) {
      final norm = normalizePath(entity.path);
      final name = norm.substring(norm.lastIndexOf('/') + 1);
      if (!_skippedDirNames.contains(name)) {
        _walkDirectory(entity, out, seen);
      }
    } else if (entity is File && entity.path.endsWith('.dart')) {
      final abs = entity.path;
      if (!isGeneratedDartPath(abs) && seen.add(normalizePath(abs))) {
        out.add(abs);
      }
    }
  }
}

/// Runs all registered `bistre_lints` rules across [targetPaths] using parallel worker
/// isolates that parse each Dart file once for Pass-1 `ValueNotifier` discovery
/// and Pass-2 single-pass AST linting.
Future<List<LintViolation>> runBistreLintsOnPaths(
  List<String> targetPaths, {
  int? workers,
}) async {
  final files = collectDartFiles(targetPaths);
  if (files.isEmpty) return const <LintViolation>[];

  final workerCount = (workers ?? Platform.numberOfProcessors.clamp(1, 4))
      .clamp(1, 4);
  final shards = _partition(files, workerCount);
  final violations = shards.length == 1
      ? _runSingleThreaded(shards.first)
      : await _runParallelWorkers(shards);
  violations.sort(LintViolation.compare);
  return violations;
}

(List<(String, CompilationUnit)>, List<NotifierDeclSummary>) _parseShard(
  List<String> paths,
) {
  final parsed = <(String, CompilationUnit)>[];
  final summaries = <NotifierDeclSummary>[];
  for (final path in paths) {
    final rel = repoRelativePath(path);
    if (!isBistreAppFilePath(rel) && !isCatchEnforcedPath(rel)) {
      continue;
    }
    final unit = parseString(
      content: File(path).readAsStringSync(),
      path: path,
      throwIfDiagnostics: false,
    ).unit;
    parsed.add((path, unit));
    if (isBistreAppLibPath(rel)) {
      summaries.add(extractNotifierDeclSummary(unit));
    }
  }
  return (parsed, summaries);
}

List<LintViolation> _lintParsedShard(
  List<(String, CompilationUnit)> parsed,
  NotifierDeclTable table,
) => <LintViolation>[
  for (final (path, unit) in parsed)
    ...lintCompilationUnit(unit, filePath: path, notifierTable: table),
];

List<LintViolation> _runSingleThreaded(List<String> paths) {
  final (parsed, summaries) = _parseShard(paths);
  return _lintParsedShard(parsed, NotifierDeclTable.fromSummaries(summaries));
}

Future<List<LintViolation>> _runParallelWorkers(
  List<List<String>> shards,
) async {
  final handles = <_WorkerHandle>[];
  try {
    handles.addAll(
      await Future.wait<_WorkerHandle>(<Future<_WorkerHandle>>[
        for (final shard in shards) _spawnShardWorker(shard),
      ]),
    );
    final table = NotifierDeclTable.fromSummaries(<NotifierDeclSummary>[
      for (final h in handles) ...h.summaries,
    ]);
    final batches = await Future.wait<List<LintViolation>>(
      <Future<List<LintViolation>>>[for (final h in handles) h.finish(table)],
    );
    return <LintViolation>[for (final batch in batches) ...batch];
  } finally {
    for (final h in handles) {
      await h.close();
    }
  }
}

final class _WorkerHandle {
  _WorkerHandle(this.summaries, this._commandPort, this._events, this._port);

  final List<NotifierDeclSummary> summaries;
  final SendPort _commandPort;
  final StreamIterator<Object?> _events;
  final ReceivePort _port;
  bool _closed = false;

  Future<List<LintViolation>> finish(NotifierDeclTable table) async {
    _commandPort.send(table);
    final msg = await _nextWorkerMessage(_events);
    await close();
    return msg as List<LintViolation>;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _events.cancel();
    _port.close();
  }
}

Future<Object?> _nextWorkerMessage(StreamIterator<Object?> events) async {
  if (!await events.moveNext()) {
    throw StateError('bistre_lints worker exited before returning a result');
  }
  final msg = events.current;
  if (msg is (String, Object?)) {
    if (msg.$1 == 'error') {
      throw StateError('bistre_lints worker failed: ${msg.$2}');
    }
    return msg.$2;
  }
  // Isolate.spawn `onError` delivers `[errorString, stackString]`.
  if (msg is List<Object?> && msg.length == 2) {
    throw StateError('bistre_lints worker crashed: ${msg[0]}\n${msg[1]}');
  }
  return msg;
}

Future<_WorkerHandle> _spawnShardWorker(List<String> shard) async {
  final port = ReceivePort();
  final events = StreamIterator<Object?>(port);
  try {
    await Isolate.spawn<(List<String>, SendPort)>(
      _shardWorkerMain,
      (shard, port.sendPort),
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    final ready = await _nextWorkerMessage(
      events,
    ) as (SendPort, List<NotifierDeclSummary>);
    return _WorkerHandle(ready.$2, ready.$1, events, port);
  } on Object {
    await events.cancel();
    port.close();
    rethrow;
  }
}

Future<void> _shardWorkerMain((List<String>, SendPort) init) async {
  final (paths, replyPort) = init;
  try {
    final (parsed, summaries) = _parseShard(paths);
    final commandPort = ReceivePort();
    replyPort.send(('ok', (commandPort.sendPort, summaries)));
    final table = await commandPort.first as NotifierDeclTable;
    commandPort.close();
    Isolate.exit(replyPort, ('ok', _lintParsedShard(parsed, table)));
  } on Object catch (err, st) {
    Isolate.exit(replyPort, ('error', '$err\n$st'));
  }
}

List<List<String>> _partition(List<String> items, int bucketCount) {
  final count = items.length < bucketCount ? items.length : bucketCount;
  if (count <= 0) return const <List<String>>[];
  final buckets = List<List<String>>.generate(count, (_) => <String>[]);
  for (var i = 0; i < items.length; i++) {
    buckets[i % count].add(items[i]);
  }
  return buckets;
}
