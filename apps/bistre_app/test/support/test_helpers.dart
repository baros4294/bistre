import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shell_harness.dart';

/// Mocks `bistre/desktop_host` for the current test and clears it on teardown.
void mockHostChannel(
  WidgetTester tester,
  FutureOr<Object?> Function(MethodCall call) handler,
) {
  const host = MethodChannel('bistre/desktop_host');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(host, (call) async => handler(call));
  addTearDown(() => messenger.setMockMethodCallHandler(host, null));
}

/// Mocks platform clipboard get/set and returns the list of strings written.
List<String> mockClipboard(WidgetTester tester, {String? initialText}) {
  final writes = <String>[];
  String? current = initialText;
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      final text = (call.arguments as Map<Object?, Object?>)['text'] as String?;
      if (text != null) {
        current = text;
        writes.add(text);
      }
      return null;
    }
    if (call.method == 'Clipboard.getData') {
      return current == null ? null : <String, Object?>{'text': current};
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return writes;
}

/// Unmounts any prior Overlay tree before mounting [child] inside [pumpThemed].
Future<BistreLocalizationController> pumpFresh(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(1280, 820),
  double textScale = 1.0,
  String locale = 'en',
  BistreThemeData theme = BistreThemeData.warmSepia,
  EdgeInsets padding = EdgeInsets.zero,
  EdgeInsets viewInsets = EdgeInsets.zero,
  bool withOverlay = true,
  bool settle = false,
}) async {
  await tester.pumpWidget(const SizedBox.shrink());
  return pumpThemed(
    tester,
    child,
    size: size,
    textScale: textScale,
    locale: locale,
    theme: theme,
    padding: padding,
    viewInsets: viewInsets,
    withOverlay: withOverlay,
    settle: settle,
  );
}

/// Seeds a thread with [messages] alternating user/assistant nodes.
Future<EngineThread> seedConversation(
  RecordingStubGateway gw, {
  String title = 'Chat',
  int messages = 2,
  int updatedAtMs = 1000,
  String Function(int i)? body,
}) async {
  final chat = gw.seedThread(title: title, updatedAtMs: updatedAtMs);
  String? parent;
  for (var i = 0; i < messages; i++) {
    final node = await gw.appendNode(
      threadId: chat.id,
      parentId: parent,
      role: i.isEven ? 'user' : 'assistant',
      content: body != null ? body(i) : 'message $i',
    );
    parent = node.id;
  }
  return chat;
}

/// Finds a [BistreIconButton] by its semantic label.
Finder iconButtonByLabel(String label) => find.byWidgetPredicate(
  (w) => w is BistreIconButton && w.semanticsLabel == label,
);

/// Finds a [BistreIconButton] by its icon enum.
Finder iconButtonByIcon(BistreUiIcon icon) =>
    find.byWidgetPredicate((w) => w is BistreIconButton && w.icon == icon);

/// Opens [tab] in Settings and settles frames cleanly.
Future<void> openSettingsOn(ShellHarness shell, SettingsTab tab) async {
  shell.controller.openSettings(tab);
  await shell.tester.pumpAndSettle(const Duration(milliseconds: 250));
}

/// Pumps [ShellHarness], runs [fn], unmounts the tree, and disposes cleanly.
Future<void> withShell(
  WidgetTester tester,
  Future<void> Function(ShellHarness s) fn, {
  ShellLayout layout = ShellLayout.desktop,
  double scale = 1,
  String locale = 'en',
  RecordingStubGateway? gw,
  DateTime Function()? clock,
  bool settle = true,
}) async {
  final s = await ShellHarness.pump(
    tester,
    layout: layout,
    textScale: scale,
    locale: locale,
    gateway: gw,
    clock: clock,
    settle: settle,
  );
  try {
    await fn(s);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await s.dispose();
  }
}

/// Wires chat-action RPCs (exclusions, reply edits, goals, compaction, fork, delete) on [gw].
RecordingStubGateway wireChatActionStubs(
  RecordingStubGateway gw, {
  String sideAnswer = 'About 300 km.',
  Map<String, EngineRawExchange> raw = const {},
}) {
  final excluded = <String, List<String>>{};
  final goals = <String, EngineThreadGoal>{};
  gw
    ..on<List<String>>('setNodeExcluded', (c) {
      final tid = c.named['threadId']! as String;
      final nid = c.named['nodeId']! as String;
      final ids = (excluded[tid] ?? const []).where((x) => x != nid).toList();
      if (c.named['excluded'] == true) ids.add(nid);
      return excluded[tid] = List<String>.unmodifiable(ids);
    })
    ..on<List<String>>(
      'listExcludedNodes',
      (c) => excluded[c.arg(0)] ?? const [],
    )
    ..on<EngineNode>('editReply', (c) {
      final nid = c.named['nodeId']! as String;
      final src = gw.nodes.firstWhere((n) => n.id == nid);
      final n = EngineNode(
        id: 'edit-${gw.nodes.length}',
        threadId: c.named['threadId']! as String,
        parentId: src.parentId,
        role: 'assistant',
        content: (c.named['content']! as String).trim(),
        providerMetaJson: jsonEncode({'edited_from': nid}),
        createdAtMs: src.createdAtMs + 1,
      );
      gw.nodes.add(n);
      return n;
    })
    ..on<String>('askSideQuestion', (_) => sideAnswer)
    ..on<EngineThread>('summarizeIntoNewChat', (c) async {
      final src = gw.threads.firstWhere((t) => t.id == c.arg(0));
      final fresh = await gw.createThread(
        src.title,
        src.mode,
        assistantId: src.assistantId,
      );
      gw.nodes.add(
        EngineNode(
          id: 'resume-${gw.nodes.length}',
          threadId: fresh.id,
          role: 'compaction_summary',
          content: 'Summary of the chat',
          providerMetaJson: '{"compaction":true}',
          createdAtMs: fresh.createdAtMs,
        ),
      );
      return fresh;
    })
    ..on<EngineThreadGoal?>('getThreadGoal', (c) => goals[c.arg(0)])
    ..on<EngineThreadGoal?>('setThreadGoal', (c) {
      final tid = c.named['threadId']! as String;
      final obj = (c.named['objective']! as String).trim();
      if (obj.isEmpty) {
        goals.remove(tid);
        return null;
      }
      return goals[tid] = EngineThreadGoal(objective: obj, completed: false);
    })
    ..on<EngineRawExchange?>('rawExchange', (c) => raw[c.arg(0)])
    ..on<EngineNode>('compactThread', (c) {
      final tid = c.named['threadId']! as String;
      final n = EngineNode(
        id: 'compact-${++gw.clock}',
        threadId: tid,
        parentId: gw.nodesOf(tid).lastOrNull?.id,
        role: 'compaction_summary',
        content: c.named['customSummary'] as String? ?? 'Condensed summary.',
        createdAtMs: gw.clock,
      );
      gw.nodes.add(n);
      return n;
    })
    ..on<EngineThread>('forkThread', (c) async {
      final tid = c.named['threadId']! as String;
      final src = gw.threads.firstWhere((t) => t.id == tid);
      final byId = {for (final n in gw.nodesOf(tid)) n.id: n};
      final path = <EngineNode>[];
      for (var n = byId[c.named['nodeId']]; n != null; n = byId[n.parentId]) {
        path.insert(0, n);
      }
      final fork = await gw.createThread(
        src.title,
        src.mode,
        assistantId: src.assistantId,
      );
      String? p;
      for (final n in path) {
        p = gw
            .seedNode(
              threadId: fork.id,
              parentId: p,
              role: n.role,
              content: n.content,
            )
            .id;
      }
      return fork;
    })
    ..on<void>('deleteFromNode', (c) {
      final tid = c.named['threadId']! as String;
      final doomed = <String>{c.named['nodeId']! as String};
      for (var g = true; g;) {
        g = false;
        for (final n in gw.nodesOf(tid)) {
          if (doomed.contains(n.parentId) && doomed.add(n.id)) g = true;
        }
      }
      gw.nodes.removeWhere((n) => n.threadId == tid && doomed.contains(n.id));
    });
  return gw;
}

/// Concise [ToolTimelineStep] builder for timeline tests.
ToolTimelineStep makeToolStep(
  String id,
  String name, {
  String? summary,
  String args = '',
  String output = '',
  String status = 'completed',
  String? diff,
  String? checkpointId,
  int durationMs = 0,
}) => ToolTimelineStep(
  entry: ToolActivityEntry(
    id: id,
    toolName: name,
    summary: summary ?? '$name $id',
    status: status,
    argumentsJson: args,
    outputText: output,
    diffText: diff,
    checkpointId: checkpointId,
    durationMs: durationMs,
  ),
);

/// Concise [ThoughtTimelineStep] builder for timeline tests.
ThoughtTimelineStep makeThoughtStep(
  String id,
  String text, [
  int durationMs = 1200,
  bool hasSignature = false,
]) => ThoughtTimelineStep(
  id: id,
  index: 1,
  text: text,
  durationMs: durationMs,
  hasSignature: hasSignature,
);

/// Seeds a gateway with committed multi-step tool calls (and optional `ask_user`).
RecordingStubGateway seedToolStepsGateway({
  required bool twoSteps,
  bool asked = false,
}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final tid = gw.seedThread(title: 'Notes', updatedAtMs: 2000).id;
  String add(String r, String c, [String? p, Map<String, Object?>? m]) =>
      gw.seedNode(threadId: tid, parentId: p, role: r, content: c, meta: m).id;
  Map<String, Object?> tc(String i, String n, String a) => {
    'call_id': i,
    'name': n,
    'arguments_json': a,
  };
  Map<String, Object?> tr(String i, String n) => {
    'tool_result': {'call_id': i, 'name': n},
    'risk_tier': 'tier0_read_only',
    'duration_ms': 1200,
  };
  var p = add('user', twoSteps ? 'Find hello.' : 'What does the note say?');
  if (twoSteps) {
    for (final (i, n, a, th) in const [
      (
        'c1',
        'read',
        '{"path":"note.txt"}',
        'Open the note first.\nMore detail.',
      ),
      ('c2', 'shell', '{"command":"grep hello"}', 'Now search for hello.'),
    ]) {
      p = add('assistant', '', p, {
        'thinking_text': th,
        'thinking_duration_ms': 1500,
        'tool_calls': [tc(i, n, a)],
      });
      p = add('tool', 'out', p, tr(i, n));
    }
    add('assistant', 'Found it.', p);
    return gw;
  }
  const ask =
      '{"question":"Which file next?","options":["todo.txt","plan.txt"]}';
  p = add('assistant', '', p, {
    'tool_calls': [
      tc('c1', 'read', '{"path":"note.txt"}'),
      tc('c2', 'grep', '{"pattern":"hello"}'),
      if (asked) tc('c3', 'ask_user', ask),
    ],
  });
  for (final (i, n, o) in [
    ('c1', 'read', 'SECRET-NOTE-BODY'),
    ('c2', 'grep', '1 match'),
    if (asked) ('c3', 'ask_user', 'The user sees your question.'),
  ]) {
    p = add('tool', o, p, tr(i, n));
  }
  if (!asked) add('assistant', 'It says hello.', p);
  return gw;
}

/// Seeds a 1- or 2-turn chat with action stubs wired.
RecordingStubGateway seedTripGateway({
  bool twoTurns = false,
  String? secondQ,
  Map<String, Object?>? meta,
  Map<String, EngineRawExchange> raw = const {},
}) {
  final gw = wireChatActionStubs(
    RecordingStubGateway(seedConnectedOpenAi: true),
    raw: raw,
  );
  final th = gw.seedThread(title: 'Trip', updatedAtMs: 2000);
  final turns = twoTurns
      ? [
          ('user', 'Where to?'),
          ('assistant', 'Lisbon.'),
          ('user', secondQ ?? 'And then?'),
          ('assistant', 'Porto.'),
        ]
      : const [('user', 'Where to?'), ('assistant', 'Porto.')];
  String? p;
  for (var i = 0; i < turns.length; i++) {
    final (r, x) = turns[i];
    p = gw
        .seedNode(
          threadId: th.id,
          parentId: p,
          role: r,
          content: x,
          meta: i == turns.length - 1 ? meta : null,
        )
        .id;
  }
  return gw;
}

/// Seeds a compacted chat returning `(gateway, threadId, summaryNodeId)`.
Future<(RecordingStubGateway, String, String)> seedCondensedGateway() async {
  final gw = wireChatActionStubs(
    RecordingStubGateway(seedConnectedOpenAi: true),
  );
  final chat = gw.seedThread(title: 'Long talk', updatedAtMs: 1000);
  for (final (r, x) in const [
    ('user', 'Which parser?'),
    ('assistant', 'The strict one.'),
    ('user', 'And the tests?'),
    ('assistant', 'Red first.'),
  ]) {
    await gw.appendNode(threadId: chat.id, role: r, content: x);
  }
  final sum = await gw.appendNode(
    threadId: chat.id,
    role: 'compaction_summary',
    content: 'They chose the strict parser.',
  );
  return (gw, chat.id, sum.id);
}

class _TrackingWriteFile implements File {
  _TrackingWriteFile(this._inner, this._onWrite);
  final File _inner;
  final void Function(Future<bool> done) _onWrite;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    final callerZone = Zone.current;
    final out = Completer<File>();
    final done = Zone.root.run(
      () => _inner
          .writeAsString(contents, mode: mode, encoding: encoding, flush: flush)
          .then<bool>(
            (file) {
              callerZone.run(() => out.complete(file));
              return true;
            },
            onError: (Object error, StackTrace stack) {
              callerZone.run(() => out.completeError(error, stack));
              return false;
            },
          ),
    );
    _onWrite(done);
    return out.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected File call: ${invocation.memberName}');
}

/// Runs [trigger] while intercepting [File.writeAsString] on [filesByPath],
/// awaits the real async write outside FakeAsync, and pumps post-write state.
Future<bool> runAndAwaitFileWrite(
  WidgetTester tester, {
  required Map<String, File> filesByPath,
  required Future<void> Function() trigger,
}) async {
  Future<bool>? pendingWrite;
  await IOOverrides.runZoned(
    () async {
      await trigger();
      await tester.pump();
    },
    createFile: (path) {
      final target = filesByPath[path];
      if (target == null) {
        throw StateError('Unexpected file path in test: $path');
      }
      return _TrackingWriteFile(target, (done) => pendingWrite = done);
    },
  );
  final write = pendingWrite;
  if (write == null) {
    throw StateError('Expected File.writeAsString to be invoked.');
  }
  final succeeded = await tester.runAsync(() => write);
  await tester.pump();
  return succeeded ?? false;
}
