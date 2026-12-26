import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';

import 'fake_context.dart';
import 'stub_defaults.dart';

/// One recorded gateway RPC invocation.
class StubCall {
  const StubCall(this.method, this.positional, this.named);

  final String method;
  final List<Object?> positional;
  final Map<String, Object?> named;

  Map<String, Object?> get args => named;
  Object? arg(int i) => i < positional.length ? positional[i] : null;
  @override
  String toString() => '$method($positional, $named)';
}

/// `noSuchMethod`-backed [BistreEngineGateway] test double (`<=150` lines).
///
/// New RPCs added to [BistreEngineGateway] require zero edits here: every call is recorded,
/// `gate`/`release` and `on<T>` overrides apply uniformly, and unconfigured `Future<void>` /
/// `Future<T?>` methods resolve to `null`.
class RecordingStubGateway implements BistreEngineGateway {
  RecordingStubGateway({bool seedConnectedOpenAi = false})
    : providers = starterProviders(seedConnectedOpenAi: seedConnectedOpenAi),
      assistants = <EngineAssistant>[kDefaultAssistant],
      settings = seedConnectedOpenAi
          ? const EngineSettings(
              activeProviderId: 'openai',
              activeModelId: kTestChatModel,
            )
          : const EngineSettings();

  final List<EngineProvider> providers;
  final List<EngineAssistant> assistants;
  final List<EngineThread> threads = <EngineThread>[];
  final List<EngineNode> nodes = <EngineNode>[];
  final List<EngineAgentRun> agentRuns = <EngineAgentRun>[];
  final List<EnginePromptTemplate> promptTemplates = <EnginePromptTemplate>[];
  final Map<String, String> drafts = <String, String>{};
  final Map<String, String> kvMeta = <String, String>{};
  final List<StubCall> calls = <StubCall>[];
  final Map<String, Completer<void>> _gates = <String, Completer<void>>{};
  final Map<String, Object? Function(StubCall)> _handlers =
      <String, Object? Function(StubCall)>{};
  final Map<String, Object? Function(StubCall)> rawHandlers =
      <String, Object? Function(StubCall)>{};
  final StreamController<BistreEvent> _events =
      StreamController<BistreEvent>.broadcast();

  EngineSettings settings;
  int clock = 10, threadSeq = 0, _replySeq = 0;

  Stream<BistreEvent> get eventStream => _events.stream;
  Future<void> closeEvents() => _events.close();
  void emit(BistreEvent event) {
    syncStubRunEvent(this, event);
    _events.add(event);
  }

  void gate(String method) => _gates.putIfAbsent(method, Completer<void>.new);
  void release(String method) {
    final g = _gates.remove(method);
    if (g != null && !g.isCompleted) g.complete();
  }

  Iterable<StubCall> callsTo(String m) => calls.where((c) => c.method == m);

  void on<T>(String method, FutureOr<T> Function(StubCall call) fn) {
    rawHandlers[method] = fn;
    _handlers[method] = (c) => gated<T>(method, () => fn(c));
  }

  void onSync(String method, Object? Function(StubCall call) fn) {
    rawHandlers[method] = fn;
    _handlers[method] = fn;
  }

  Future<T> gated<T>(String method, FutureOr<T> Function() run) async {
    final g = _gates[method];
    if (g != null) await g.future;
    return run();
  }

  EngineThread seedThread({required String title, int? updatedAtMs}) {
    final ts = updatedAtMs ?? ++clock;
    final t = EngineThread(
      id: 'thread-${++threadSeq}',
      workspaceId: 'ws-default',
      title: title,
      mode: 'chat',
      createdAtMs: ts,
      updatedAtMs: ts,
    );
    threads.add(t);
    return t;
  }

  EngineNode seedNode({
    required String threadId,
    String? parentId,
    required String role,
    required String content,
    Map<String, Object?>? meta,
    List<EngineNodeAttachment> attachments = const <EngineNodeAttachment>[],
    List<EngineContextChip> contextChips = const <EngineContextChip>[],
    bool interrupted = false,
    bool truncated = false,
  }) {
    final n = EngineNode(
      id: 'node-${nodes.length + 1}',
      threadId: threadId,
      parentId: parentId,
      role: role,
      content: content,
      createdAtMs: ++clock,
      providerMetaJson: meta == null ? null : jsonEncode(meta),
      attachments: attachments,
      contextChips: contextChips,
      interrupted: interrupted,
      truncated: truncated,
    );
    nodes.add(n);
    return n;
  }

  List<EngineNode> nodesOf(String threadId) =>
      nodes.where((n) => n.threadId == threadId).toList(growable: false);

  String emitSimulatedReply(String threadId, String parentUserId) =>
      scheduleSimulatedReply(this, ++_replySeq, threadId, parentUserId);

  static String _sym(Symbol s) {
    final raw = s.toString();
    return raw.substring(8, raw.length - 2);
  }

  @override
  Object? noSuchMethod(Invocation inv) {
    final name = _sym(inv.memberName);
    final call = StubCall(
      name,
      List<Object?>.unmodifiable(inv.positionalArguments),
      Map<String, Object?>.unmodifiable(<String, Object?>{
        for (final e in inv.namedArguments.entries) _sym(e.key): e.value,
      }),
    );
    calls.add(call);
    if (_handlers[name] case final fn?) return fn(call);
    return dispatchStubDefault(this, name, call);
  }
}
