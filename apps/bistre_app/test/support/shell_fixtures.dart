import 'dart:async';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/file_transfer_host.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_fixtures.dart' show makeAgentRun, makeTestProvider, wireAgentRuns;
import 'fake_context.dart';
import 'shell_harness.dart';
import 'stub_defaults.dart' show buildStubThreadSnapshot;
import 'test_helpers.dart';

void _noop() {}
Finder _inType<A, B>() =>
    find.descendant(of: find.byType(A), matching: find.byType(B));

Future<void> pumpAct(
  WidgetTester t,
  FutureOr<Object?> Function() fn, [
  bool settle = true,
]) async {
  await fn();
  await (settle ? t.pumpAndSettle() : t.pump());
}

Future<void> popRoute(WidgetTester t) => pumpAct(t, t.binding.handlePopRoute);

RecordingStubGateway seedTitleGen({
  String? title,
  String? err,
  List<String> msgs = const [],
  bool connected = true,
  bool thread = true,
}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: connected);
  if (err != null || title != null) {
    gw.on<EngineThread>('generateThreadTitle', (c) {
      if (err != null) throw StateError(err);
      final i = gw.threads.indexWhere((t) => t.id == c.arg(0)),
          o = gw.threads[i];
      return gw.threads[i] = EngineThread(
        id: o.id,
        workspaceId: o.workspaceId,
        title: title!,
        mode: o.mode,
        createdAtMs: o.createdAtMs,
        updatedAtMs: ++gw.clock,
      );
    });
  }
  if (thread) {
    final tid = gw.seedThread(title: 'New chat', updatedAtMs: 2000).id;
    String? p;
    for (var i = 0; i < msgs.length; i++) {
      final r = i.isEven ? 'user' : 'assistant';
      p = gw.seedNode(threadId: tid, parentId: p, role: r, content: msgs[i]).id;
    }
  }
  return gw;
}

RecordingStubGateway seedFailingInitGateway() {
  var fail = 1;
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  return gw..on<EngineBootSnapshot>(
    'initAndLoadBootSnapshot',
    (_) => fail-- > 0
        ? throw StateError('diag.storage.unavailable')
        : EngineBootSnapshot(
            health: testHealth(gw),
            settings: gw.settings,
            providers: List<EngineProvider>.unmodifiable(gw.providers),
            assistants: List<EngineAssistant>.unmodifiable(gw.assistants),
            threads: List<EngineThread>.unmodifiable(gw.threads),
          ),
  );
}

Future<RecordingStubGateway> seedZaiDefaultModelGateway() async {
  final gw = RecordingStubGateway()
    ..providers.clear()
    ..providers.add(
      makeTestProvider(
        'zai',
        'zAI',
        '',
        dialect: 'openai',
        url: 'https://api.example.invalid/v1',
        icon: 'gemini',
        local: false,
      ),
    )
    ..settings = const EngineSettings(activeProviderId: 'zai');
  await gw.setKvMeta(
    'settings.default_models',
    '{"globalProviderId":"zai","globalModelId":"alpha-pro"}',
  );
  return gw;
}

(RecordingStubGateway, EngineThread, EngineThread) seedThreadPair(
  String first,
  String second, {
  String? firstMsg,
}) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final b = gw.seedThread(title: second, updatedAtMs: 1000);
  final a = gw.seedThread(title: first, updatedAtMs: 2000);
  if (firstMsg != null) {
    gw.seedNode(threadId: a.id, role: 'user', content: firstMsg);
  }
  return (gw, a, b);
}

Future<(FolioController, RecordingStubGateway, String, String, Completer<void>)>
bootSlowFastController() async {
  final (gw, slow, fast) = seedThreadPair('Slow', 'Fast', firstMsg: 'slow msg');
  gw.seedNode(threadId: fast.id, role: 'user', content: 'fast msg');
  final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await c.lifecycleController.bootstrap('memory');
  final gate = Completer<void>();
  gw.on<EngineThreadSnapshot>('loadThreadSnapshot', (call) async {
    final req = call.arg(0)! as EngineThreadSnapshotRequest;
    if (req.threadId == slow.id) await gate.future;
    return buildStubThreadSnapshot(gw, req);
  });
  return (c, gw, slow.id, fast.id, gate);
}

Future<(RecordingStubGateway, EngineThread, EngineThread, EngineThread)>
seedUnreadRunsGateway() async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final unseen = gw.seedThread(title: 'Unseen', updatedAtMs: 1000);
  final never = gw.seedThread(title: 'Never opened', updatedAtMs: 1500);
  final seen = gw.seedThread(title: 'Seen', updatedAtMs: 3000);
  final runs = <EngineAgentRun>[];
  for (final t in [unseen, seen, never]) {
    gw.seedNode(threadId: t.id, role: 'user', content: 'hi');
    runs.add(makeAgentRun(t.id, EngineRunStatus.completed));
  }
  wireAgentRuns(gw, runs);
  await gw.setKvMeta('thread.last_viewed_rev:${unseen.id}', '0');
  await gw.setKvMeta('thread.last_viewed_rev:${seen.id}', '1');
  return (gw, unseen, never, seen);
}

(RecordingStubGateway, List<EngineNode>) seedToolTurnGateway([String? tid]) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final id = tid ?? gw.seedThread(title: 'Search thread', updatedAtMs: 2000).id;
  EngineNode add(String r, String c, [String? p, Map<String, Object?>? m]) =>
      gw.seedNode(threadId: id, parentId: p, role: r, content: c, meta: m);
  final n1 = add('user', 'Check the repository');
  const c = {'call_id': 'c1', 'name': 'web_search'};
  final n2 = add('assistant', '', n1.id, const {
    'tool_calls': [
      {...c, 'arguments_json': '{"query":"b"}'},
    ],
  });
  final n3 = add(
    'tool',
    'GitHub - baros4294/bistre: Local-first AI client',
    n2.id,
    const {
      'tool_result': {...c, 'is_error': false},
    },
  );
  final n4 = add('assistant', 'Bistre is a local-first AI client.', n3.id);
  return (gw, [n1, n2, n3, n4]);
}

Widget buildNavRail(
  List<EngineNode> nodes,
  ValueChanged<int> jump, {
  bool reduce = false,
}) => Align(
  alignment: AlignmentDirectional.centerEnd,
  child: MessageNavRail(
    nodes: nodes,
    visible: true,
    reduceMotionOverride: reduce,
    onJumpTop: _noop,
    onJumpPrev: _noop,
    onJumpNext: _noop,
    onJumpLatest: _noop,
    onJumpToIndex: jump,
  ),
);

bool isNavRailVisible(WidgetTester t) {
  final rails = find.byType(MessageNavRail);
  if (rails.evaluate().isEmpty) return false;
  return !t
      .widget<IgnorePointer>(_inType<MessageNavRail, IgnorePointer>().first)
      .ignoring;
}

ScrollPosition feedScrollPos(WidgetTester t) => t
    .state<ScrollableState>(_inType<FolioMessageFeed, Scrollable>().first)
    .position;

Future<void> _pump30(WidgetTester t, VoidCallback snap) async {
  for (var i = 0; i < 30; i++) {
    await t.pump(const Duration(milliseconds: 16));
    snap();
  }
}

Future<(List<double>, List<double>, List<double>, List<double>)>
sampleSidebarToggle(WidgetTester t, ShellHarness s, {bool rtl = false}) async {
  final chat = find.byType(BistreScaffold).first;
  final comp = find.byType(FolioComposer).first;
  final tog = find.bySemanticsLabel(s.t(L10nKey.sidebarToggle)).first;
  final bar = find.byType(FolioSidebar, skipOffstage: false).first;
  final w = <double>[], c = <double>[], x = <double>[], e = <double>[];
  void snap() {
    w.add(t.getRect(chat).width);
    c.add(t.getRect(comp).center.dx);
    x.add(rtl ? t.getRect(tog).right : t.getRect(tog).left);
    e.add(rtl ? t.getRect(bar).left : t.getRect(bar).right);
  }

  snap();
  s.controller.toggleSidebar();
  await _pump30(t, snap);
  return (w, c, x, e);
}

Future<List<double>> sampleStudioToggle(WidgetTester t, ShellHarness s) async {
  final comp = find.byType(FolioComposer).first;
  final c = [t.getRect(comp).center.dx];
  s.controller.toggleStudioPane();
  await _pump30(t, () => c.add(t.getRect(comp).center.dx));
  return c;
}

RecordingStubGateway seedRichFeedGateway() {
  final (gw, t1, _) = seedThreadPair(
    'Refactor SQLite WAL actor',
    'Q4 product roadmap notes',
    firstMsg: 'How should we keep SQLite WAL checkpoints fast?',
  );
  final body = [
    for (var i = 0; i < 12; i++)
      '## Section $i\n\nDetailed WAL actor paragraph $i with enough vertical height to overflow.',
  ].join('\n\n');
  final p = gw.nodes.first.id;
  gw.seedNode(threadId: t1.id, parentId: p, role: 'assistant', content: body);
  return gw;
}

EngineNode ensureAssistantNode(ShellHarness s) {
  final c = s.controller, nodes = c.visibleBranchNodes;
  return nodes.where((n) => n.role == 'assistant').firstOrNull ??
      s.gateway.seedNode(
        threadId: c.activeThread!.id,
        parentId: nodes.lastOrNull?.id,
        role: 'assistant',
        content: 'Pinned assistant reply',
      );
}

Future<ValueSetter<bool>> pumpTrailingSidebarDock(
  WidgetTester t,
  List<double> widths,
) async {
  var open = true;
  late StateSetter setHost;
  final dock = StatefulBuilder(
    builder: (_, setState) {
      setHost = setState;
      return SidebarDock(
        open: open,
        trailing: true,
        sidebar: const SizedBox(key: Key('panel'), width: 240),
        child: LayoutBuilder(
          builder: (_, c) {
            widths.add(c.maxWidth);
            return const SizedBox.expand();
          },
        ),
      );
    },
  );
  await pumpFresh(t, dock, size: const Size(800, 400), settle: true);
  return (bool next) => setHost(() => open = next);
}

Widget buildOverlayShowcase({
  required VoidCallback onDismiss,
  required ValueChanged<int> onJump,
}) {
  final gw = RecordingStubGateway();
  EngineNode n(String r, String c, [String? p]) =>
      gw.seedNode(threadId: 't1', parentId: p, role: r, content: c);
  final u = n('user', 'First user prompt');
  final a = n('assistant', 'Assistant answer', u.id);
  return Stack(
    children: [
      Column(
        children: [
          FolioTopBanner(
            visible: true,
            icon: BistreUiIcon.download,
            message: 'Update v$kTestNextVersion is available',
            actionLabel: 'Update',
            onAction: _noop,
            onDismiss: onDismiss,
          ),
          const SizedBox(
            height: 40,
            child: SidebarDock(
              open: true,
              trailing: true,
              reduceMotionOverride: true,
              sidebar: SizedBox(width: 120),
              child: SizedBox.expand(),
            ),
          ),
          BistreSlider(
            value: 2,
            min: 0,
            max: 5,
            reduceMotionOverride: true,
            semanticsLabel: 'Effort',
            onChanged: (_) {},
          ),
        ],
      ),
      FolioToastBanner(
        message: 'Connection OK',
        reduceMotionOverride: true,
        onDismiss: onDismiss,
      ),
      buildNavRail([u, a], onJump, reduce: true),
    ],
  );
}

typedef SafWrite = Future<bool> Function(String);

(
  List<String>,
  String,
  ValueSetter<bool>,
  Future<SaveFileResult?> Function(SafWrite),
)
setupSafMock(WidgetTester t) {
  final dir = Directory.systemTemp.createTempSync('bistre_saf_test_');
  final p = dir.path, s = Platform.pathSeparator;
  final staged = '$p${s}settings.json', picked = '$p${s}picked.json';
  BistreFileTransferHost.requireSafCommitOverride = true;
  addTearDown(() {
    BistreFileTransferHost.requireSafCommitOverride = null;
    dir.deleteSync(recursive: true);
  });
  final calls = <String>[];
  var commitOk = true;
  mockHostChannel(t, (c) {
    calls.add(c.method);
    return switch (c.method) {
      'saveLocalFile' => staged,
      'commitSavedFile' => commitOk,
      'discardSavedFile' => true,
      'pickLocalFile' => picked,
      _ => null,
    };
  });
  Future<SaveFileResult?> save(SafWrite w) => t.runAsync(
    () => BistreFileTransferHost.saveFileWith(
      title: 'Export settings',
      defaultName: 'bistre-settings.json',
      filterLabel: 'JSON',
      filterSpec: '*.json',
      writeToPath: w,
    ),
  );
  return (calls, picked, (v) => commitOk = v, save);
}

Future<void> pumpInteractiveSidebar(
  WidgetTester t,
  InteractiveSidebarController ctrl, {
  bool rtl = false,
  bool reduce = false,
}) {
  const th = BistreThemeData.warmSepia;
  Widget pane(String k, Color c) => ColoredBox(key: ValueKey(k), color: c);
  return pumpThemed(
    t,
    InteractiveSidebarHost(
      controller: ctrl,
      reduceMotionOverride: reduce,
      sidebarBuilder: (_) => pane('sidebar-pane', th.bgSurface),
      child: pane('chat-pane', th.bgCanvas),
    ),
    size: const Size(390, 844),
    locale: rtl ? 'ar' : 'en',
    withOverlay: false,
  );
}

class SafeAreaStateMarker extends StatefulWidget {
  const SafeAreaStateMarker({super.key, required this.onInit});
  final VoidCallback onInit;
  @override
  State<SafeAreaStateMarker> createState() => _SafeAreaStateMarkerState();
}

class _SafeAreaStateMarkerState extends State<SafeAreaStateMarker> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

Future<(FolioController, RecordingStubGateway, String)>
pumpMobileSettingsWorkspace(WidgetTester t) async {
  t.view.padding = const FakeViewPadding(top: 32);
  t.view.viewInsets = FakeViewPadding.zero;
  addTearDown(t.view.resetPadding);
  addTearDown(t.view.resetViewInsets);
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await ctrl.lifecycleController.bootstrap('/tmp/bistre_test');
  final l10n = await pumpFresh(
    t,
    MediaQuery.fromView(
      view: t.view,
      child: SettingsWorkspace(controller: ctrl),
    ),
    size: const Size(412, 902),
    settle: true,
  );
  return (ctrl, gw, l10n.t(L10nKey.settingsTabProviders));
}
