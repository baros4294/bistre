import 'package:bistre_app/bridge/bistre_engine.dart';

import 'recording_stub_gateway.dart';

/// Default typed responses for subagent and skill-state RPCs in [RecordingStubGateway].
Object? dispatchSubagentStubDefault(
  RecordingStubGateway gw,
  String name,
  StubCall c,
) {
  Future<T> g<T>(T Function() fn) => gw.gated<T>(name, fn);
  String s(int i) => c.arg(i)! as String;
  return switch (name) {
    'setSkillEnabled' => g(() {
      final slug = c.named['slug']! as String;
      final enabled = c.named['enabled']! as bool;
      final threadId = c.named['threadId'] as String?;
      return EngineSkillStateEntry(
        slug: slug,
        name: slug,
        description: '',
        source: 'app',
        enabledGlobal: threadId == null ? enabled : true,
        enabledThread: threadId == null ? null : enabled,
        effectiveEnabled: enabled,
        loaded: false,
        notSent: false,
        readOnly: false,
        disableModelInvocation: false,
      );
    }),
    'listSubagentTranscript' => g(
      () => EngineSubagentTranscriptSlice(
        subRunId: c.named['subRunId']! as String,
        mode: c.named['mode'] as String? ?? 'index',
        totalEntries: 0,
      ),
    ),
    'controlSubagent' => g(() {
      final req = c.arg(0)! as EngineSubagentControlRequest;
      return EngineSubagentControlResult(
        subRunId: req.subRunId,
        action: req.action,
        ok: true,
        status: req.action == 'stop' ? 'stopped' : 'running',
        message: 'ok',
      );
    }),
    'previewSubagentWorktree' => g(
      () => EngineWorktreePreviewResult(
        subRunId: s(0),
        status: 'review_pending',
        unifiedDiff: '',
      ),
    ),
    'applySubagentWorktree' => g(
      () => EngineWorktreeConflictResult(
        subRunId: s(0),
        status: 'applied',
        applied: true,
        discarded: false,
        message: 'ok',
      ),
    ),
    'discardSubagentWorktree' => g(
      () => EngineWorktreeConflictResult(
        subRunId: s(0),
        status: 'discarded',
        applied: false,
        discarded: true,
        message: 'ok',
      ),
    ),
    _ => null,
  };
}
