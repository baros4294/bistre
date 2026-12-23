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
  Future<EngineWorktreeConflictResult> wt(String status, bool applied) => g(
    () => EngineWorktreeConflictResult(
      subRunId: s(0),
      status: status,
      applied: applied,
      discarded: !applied,
      message: 'ok',
    ),
  );
  return switch (name) {
    'setSkillEnabled' => g(() {
      final slug = c.named['slug']! as String;
      final enabled = c.named['enabled']! as bool;
      final hasThread = c.named['threadId'] != null;
      return EngineSkillStateEntry(
        slug: slug,
        name: slug,
        description: '',
        source: 'app',
        enabledGlobal: !hasThread ? enabled : true,
        enabledThread: hasThread ? enabled : null,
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
    'getSubagentConflictDiff' => g(() => ''),
    'applySubagentWorktree' => wt('applied', true),
    'discardSubagentWorktree' => wt('discarded', false),
    _ => null,
  };
}
