import 'package:bistre_app/bridge/bistre_engine.dart';

import 'recording_stub_gateway.dart';

/// Default typed responses for skill-state RPCs in [RecordingStubGateway].
Object? dispatchSubagentStubDefault(
  RecordingStubGateway gw,
  String name,
  StubCall c,
) {
  Future<T> g<T>(T Function() fn) => gw.gated<T>(name, fn);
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
    _ => null,
  };
}
