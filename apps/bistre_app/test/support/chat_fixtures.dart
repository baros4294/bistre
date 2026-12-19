import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shell_harness.dart';
import 'test_helpers.dart';

const String kTinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

const String kSampleDiff =
    '--- a/lib.rs\n+++ b/lib.rs\n@@ -1,3 +1,3 @@\n fn keep() {}\n'
    '-let old = 1;\n+let new = 2;\n+let extra = 3;\n tail();';

const String kSampleEditDiff =
    '--- a/src/app.dart\n+++ b/src/app.dart\n@@ -120,4 +120,6 @@\n line0\n'
    '-oldLine\n+newLine1\n+newLine2\n+newLine3\n tail';

const String kSampleLongCmd =
    'cargo nextest run -p bistre-core --verbose --status-level all '
    '--final-status-level all --no-fail-fast '
    'a_very_long_command_with_over_two_hundred_characters_that_must_never_be_'
    'truncated_inside_the_expanded_shell_card_body';

const String kSampleThinkingMd =
    '### Plan\n- Check ~~old formula~~ and use \\(\\alpha + \\beta\\)\n'
    '- Read [Bistre docs](https://example.com/docs) and ignore '
    '[bad](javascript:alert(1))\n\n---\n\n\\[\nE = mc^2\n\\]';

const EngineRawExchange kSampleRawExchange = EngineRawExchange(
  url: 'https://api.example.test/v1/responses',
  requestBody: '{"store":false}',
  response: 'data: {"type":"done"}',
  truncated: true,
);

const ToolActivityEntry kSampleImageToolEntry = ToolActivityEntry(
  id: 'rd-img',
  toolName: 'read',
  summary: 'read diagram.png',
  status: 'completed',
  argumentsJson: '{"path":"docs/diagram.png"}',
  attachments: [
    EngineNodeAttachment(
      name: 'diagram.png',
      mimeType: 'image/png',
      blobRelPath: 'blobs/diagram.png',
      sizeBytes: 128,
    ),
  ],
);

const EngineGroundingSource kSampleGroundingSource = EngineGroundingSource(
  nodeId: 'n1',
  url: 'https://example.org/spec',
  title: 'Protocol Spec',
  citedText: 'Line 12',
);

const EngineContextBreakdown kSampleContextBreakdown = EngineContextBreakdown(
  categories: [
    EngineContextCategory(kind: 'messages', tokens: 39800, count: 12),
    EngineContextCategory(kind: 'built_in_tools', tokens: 4000, count: 6),
    EngineContextCategory(kind: 'mcp_tools', tokens: 2000, count: 6),
    EngineContextCategory(kind: 'system_prompt', tokens: 4200),
    EngineContextCategory(
      kind: 'deferred_mcp_tools',
      tokens: 3000,
      count: 4,
      sent: false,
    ),
  ],
  totalSent: 50000,
  limitTokens: 100000,
  reserveTokens: 15000,
  mcp: [
    EngineMcpServerUsage(
      serverId: 's1',
      label: 'Files server',
      tools: [
        EngineMcpToolUsage(name: 'list_dir', tokens: 300, deferred: false),
        EngineMcpToolUsage(name: 'stat', tokens: 200, deferred: true),
      ],
    ),
  ],
);

const NodeUsageMeta kSampleLastReqUsage = NodeUsageMeta(
  modelId: 'model-a',
  providerName: 'Provider',
  inputTokens: 500,
  outputTokens: 120,
  firstTokenMs: 420,
  firstVisibleMs: 1180,
  usageEstimated: true,
  elapsedMs: 2400,
  decodeMs: 1200,
  decodeTokens: 100,
  decodeTokensNet: true,
  outputChunks: 12,
  costMicros: 2500,
);

const List<EnginePurposeUsage> kSamplePurposeUsage = [
  EnginePurposeUsage(
    purpose: EngineSpendPurpose.chat,
    requests: 12,
    costMicros: 840000,
  ),
  EnginePurposeUsage(
    purpose: EngineSpendPurpose.title,
    requests: 1,
    costMicros: 2000,
  ),
];

/// Sample timeline steps combining thinking, web search, image result, and pending edit.
List<TurnTimelineStep> sampleDrawerApprovalSteps() => [
  makeThoughtStep('th-1', 'Inspecting files and searching docs.', 2100),
  makeToolStep(
    'ws-1',
    'web_search',
    summary: 'web_search flutter',
    args: '{"query":"flutter widgets"}',
    output:
        '[Flutter Widgets](https://docs.flutter.dev/ui/widgets)\n'
        '[Dart Guide](https://dart.dev/language)',
  ),
  const ToolTimelineStep(entry: kSampleImageToolEntry),
  makeToolStep(
    'ed-1',
    'edit',
    summary: 'edit lib/app.dart',
    status: 'awaiting_approval',
    args: '{"path":"lib/app.dart","old_string":"oldVal","new_string":"newVal"}',
    checkpointId: 'cp-1',
  ),
];

/// Sample timeline steps for streaming live peek + read grouping.
List<TurnTimelineStep> sampleStreamingReadSteps() => [
  makeThoughtStep('t1', 'Inspecting workspace files first.', 1200, true),
  makeToolStep(
    'c1',
    'read',
    summary: 'read lib/main.dart',
    output: 'void main() {}',
    durationMs: 40,
  ),
  makeToolStep(
    'c2',
    'read',
    summary: 'read pubspec.yaml',
    output: 'name: bistre_app',
    durationMs: 30,
  ),
];

/// Sample timeline steps with edit diff and long shell command.
List<TurnTimelineStep> sampleEditAndShellSteps() => [
  makeToolStep(
    'e1',
    'edit',
    summary: 'edit src/app.dart',
    diff: kSampleEditDiff,
    durationMs: 420,
  ),
  makeToolStep(
    's1',
    'shell',
    summary: 'shell (exit 0) cargo nextest run...',
    args: '{"command":"$kSampleLongCmd"}',
    output: '2 passed',
    durationMs: 1200,
  ),
];

/// Builds a test [EngineProvider] with concise defaults.
EngineProvider makeTestProvider(
  String id,
  String name,
  String model, {
  String dialect = 'custom_openai',
  String url = 'http://127.0.0.1:11434/v1',
  String icon = 'ollama',
  bool builtin = false,
  bool local = true,
}) => EngineProvider(
  id: id,
  name: name,
  dialect: dialect,
  baseUrl: url,
  defaultModel: model,
  keyHint: '••••9c2d',
  hasApiKey: true,
  isEnabled: true,
  isBuiltin: builtin,
  useServerStateCache: false,
  iconSlug: icon,
  createdAtMs: 1,
  updatedAtMs: 1,
  isLocal: local,
);

/// Pumps [AttachmentViewerModal] in a fresh themed shell.
Future<void> pumpAttachmentViewer(
  WidgetTester tester,
  ComposerAttachment attachment, {
  VoidCallback? onOpenInApp,
  VoidCallback? onOpenFolder,
  VoidCallback? onCopyPicture,
  VoidCallback? onCopied,
}) => pumpFresh(
  tester,
  AttachmentViewerModal(
    attachment: attachment,
    reduceMotionOverride: true,
    onClose: () {},
    onOpenInApp: onOpenInApp,
    onOpenFolder: onOpenFolder,
    onCopyPicture: onCopyPicture,
    onCopied: onCopied,
  ),
);

/// Scrolls [finder] into view, taps it, and advances 6 frames.
Future<void> tapVisible(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await pumpFrames(t, 6);
  await t.tap(finder);
  await pumpFrames(t, 6);
}

/// Enters [text] in the last composer field and submits with Enter.
Future<void> sendComposerText(WidgetTester t, String text) async {
  await t.enterText(find.byType(EditableText).last, text);
  await t.sendKeyEvent(LogicalKeyboardKey.enter);
  await pumpFrames(t, 6);
}

/// Opens a seeded gateway shell and selects [threadId] (or first thread).
Future<void> openChatShell(
  WidgetTester t,
  RecordingStubGateway gw,
  Future<void> Function(ShellHarness s) fn, {
  ShellLayout layout = ShellLayout.phone,
  double scale = 1,
  String locale = 'en',
  String? threadId,
}) => withShell(t, layout: layout, scale: scale, locale: locale, gw: gw, (
  s,
) async {
  await s.controller.selectThread(threadId ?? s.controller.threads.first.id);
  await pumpFrames(t, 6);
  await fn(s);
});

/// Builds a synthetic [EngineAgentRun] for multi-run tests.
EngineAgentRun makeAgentRun(String tid, String status, {String? err}) =>
    EngineAgentRun(
      id: 'run-$tid-$status',
      threadId: tid,
      mode: 'chat',
      status: status,
      stepIndex: 0,
      maxSteps: 24,
      unattendedPolicy: 'pause_and_notify',
      lastHeartbeatMs: 20,
      costMicros: 0,
      errorKey: err,
      createdAtMs: 20,
      updatedAtMs: 20,
    );

/// Wires `listAgentRuns` and batched `listUnreadDoneSummary` on [gw] to filter [runs].
void wireAgentRuns(RecordingStubGateway gw, List<EngineAgentRun> runs) {
  gw.on<List<EngineAgentRun>>('listAgentRuns', (c) {
    final tid = c.named['threadId'] as String?;
    final act = c.named['onlyActive'] as bool? ?? false;
    return runs
        .where(
          (r) => (tid == null || r.threadId == tid) && (!act || r.isActive),
        )
        .take(c.named['limit'] as int? ?? 50)
        .toList(growable: false);
  });
  gw.on<List<EngineUnreadDoneEntry>>('listUnreadDoneSummary', (_) {
    final finishedThreads = <String>{
      for (final r in runs)
        if (!r.isActive && r.status != 'cancelled') r.threadId,
    };
    final out = <EngineUnreadDoneEntry>[];
    for (final tid in finishedThreads) {
      final latestRev = gw.nodesOf(tid).length;
      final rawViewed = gw.kvMeta['thread.last_viewed_rev:$tid'];
      final viewed = int.tryParse(rawViewed ?? '') ?? 0;
      if (latestRev > viewed) {
        out.add(
          EngineUnreadDoneEntry(
            threadId: tid,
            latestRev: latestRev,
            lastViewedRev: viewed,
            hasViewedRev: rawViewed != null,
          ),
        );
      }
    }
    return out;
  });
}

/// Sample long Markdown document used by streaming parse-cache checks.
const String kStreamingSampleDoc =
    '# Heading One\n\n'
    'First paragraph with **bold**, *italic*, `inlineCode()`, and [a link](https://example.invalid).\n\n'
    '- Bullet item one\n- Bullet item two\n\n'
    '> Quoted editorial line with \$x^2 + 1\$.\n\n'
    '| Col A | Col B |\n| --- | ---: |\n| 10 | 20 |\n\n'
    '```dart\nvoid main() {\n  print(\'hello\');\n}\n```\n\n'
    'Final concluding paragraph after code fence.';

/// Builds a [UnifiedThinkingToolDrawer] paired with [MarkdownFolioView] for link/math checks.
Widget buildThoughtMarkdownColumn({
  required void Function(String) onQuote,
  required void Function(String) onOpenLink,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    UnifiedThinkingToolDrawer(
      steps: [
        makeThoughtStep('t1', kSampleThinkingMd, 2400),
        makeThoughtStep('t2', r'Using \(\gamma + \delta\)'),
      ],
      totalDurationMs: 2400,
      autoCollapse: false,
      onCopyCode: (_) {},
      onQuoteThinking: onQuote,
    ),
    MarkdownFolioView(
      markdown: 'Open [Site](https://example.org/guide) and [No](javascript:void(0)).',
      onCopyCode: (_) {},
      onOpenLink: onOpenLink,
    ),
  ],
);

/// Builds a [ComposerNotice] paired with [InlineSourcesDrawer].
Widget buildHealAndSourcesColumn(
  FolioController ctrl,
  void Function(String) onOpenLink,
) => Column(
  mainAxisSize: MainAxisSize.min,
  children: [
    ComposerNotice(controller: ctrl),
    InlineSourcesDrawer(
      sources: const [kSampleGroundingSource],
      onOpenLink: onOpenLink,
      onCopyLink: (_) {},
    ),
  ],
);

/// Seeds a live tool-call assistant node and emits its commit event.
EngineNode commitLiveReadCall(
  RecordingStubGateway gw,
  String tid,
  String parentId,
) {
  final n = gw.seedNode(
    threadId: tid,
    parentId: parentId,
    role: 'assistant',
    content: '',
    meta: const {
      'thinking_text': 'Read the file.',
      'tool_calls': [
        {
          'call_id': 'c9',
          'name': 'read',
          'arguments_json': '{"path":"live.txt"}',
        },
      ],
    },
  );
  gw.emit(NodeCommittedEvent(n));
  return n;
}

/// Seeds a live tool-result node and emits its commit event.
void commitLiveReadResult(
  RecordingStubGateway gw,
  String tid,
  String parentId,
) {
  gw.emit(
    NodeCommittedEvent(
      gw.seedNode(
        threadId: tid,
        parentId: parentId,
        role: 'tool',
        content: 'file body',
        meta: const {
          'tool_result': {'call_id': 'c9', 'name': 'read'},
        },
      ),
    ),
  );
}

/// Builds a gateway seeded with OpenAI, Gemini, and Local Ollama for picker tests.
RecordingStubGateway seedHeaderPickerGateway() {
  final customModels = <String, List<EngineProviderModel>>{
    'openai': const [
      EngineProviderModel(id: kTestChatModel, displayName: kTestChatModelName),
      EngineProviderModel(id: 'openai/gpt-test', displayName: 'gpt-test'),
      EngineProviderModel(
        id: 'anthropic/claude-test',
        displayName: 'claude-test',
      ),
    ],
    'extra_local': const [
      EngineProviderModel(
        id: 'deepseek/test-reasoner',
        displayName: 'test-reasoner',
      ),
      EngineProviderModel(id: 'qwen/test-chat', displayName: 'test-chat'),
    ],
  };
  final gw = RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<List<EngineProviderModel>>(
      'fetchProviderModels',
      (c) => customModels[c.arg(0)! as String] ?? const [],
    );
  final gIdx = gw.providers.indexWhere((p) => p.id == 'google_gemini');
  gw.providers[gIdx] = makeTestProvider(
    'google_gemini',
    'Google Gemini',
    kTestProModel,
    dialect: 'google_gemini',
    url: 'https://generativelanguage.googleapis.com',
    icon: 'gemini',
    builtin: true,
    local: false,
  );
  gw.providers.add(
    makeTestProvider('extra_local', 'Local Ollama', 'deepseek/test-reasoner'),
  );
  return gw;
}
