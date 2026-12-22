import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_helpers.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<void> _put(
  WidgetTester t,
  Widget w, [
  Size s = const Size(900, 900),
  bool st = true,
]) => pumpFresh(
  t,
  SingleChildScrollView(child: w),
  size: s,
  withOverlay: false,
  settle: st,
);

Future<void> _tap(WidgetTester t, Finder f, [bool st = true]) async {
  await t.tap(f);
  await (st ? t.pumpAndSettle() : t.pump());
}

String _txt(WidgetTester t) => t
    .widgetList<Text>(find.byType(Text))
    .map(
      (x) =>
          x.textSpan?.toPlainText(includeSemanticsLabels: false) ??
          x.data ??
          '',
    )
    .join('\n');

Finder _fc(String s) => find.textContaining(s, findRichText: true);

List<List<TurnTimelineStep>> _drs(WidgetTester t, String sum) => [
  for (final d in t.widgetList<UnifiedThinkingToolDrawer>(
    find.byType(UnifiedThinkingToolDrawer),
  ))
    if (d.steps.any((s) => s is ToolTimelineStep && s.entry.summary == sum))
      d.steps,
];

Widget _drawer(
  List<TurnTimelineStep> steps, {
  int ms = 2500,
  bool open = false,
  String live = '',
  bool stream = false,
  bool sig = false,
}) => UnifiedThinkingToolDrawer(
  steps: steps,
  totalDurationMs: ms,
  autoCollapse: !open,
  liveThinking: live,
  isStreaming: stream,
  hasSignature: sig,
  onCopyCode: (_) {},
);

void main() {
  final l = loadShellCatalogs();
  String k(L10nKey x) => l.t(x);

  test('consequence header, tool names, diff pairing, search, and icons', () {
    final rd = makeToolStep(
      'r1',
      'read',
      args: '{"path":"crates/core/src/tools.rs"}',
    );
    final rn = makeToolStep('s1', 'shell', args: '{"command":"cargo test"}');
    final ed = makeToolStep(
      'e1',
      'edit',
      args: '{"path":"crates/core/src/tools.rs"}',
    );
    String hdr(List<TurnTimelineStep> s, int ms) => consequenceHeaderLabel(
      steps: s,
      totalDurationMs: ms,
      isStreaming: false,
      l10n: l,
    );
    expect(
      hdr([rd, rn, ed], 2400),
      allOf(
        contains('Edited tools.rs'),
        contains('1 command'),
        contains('1 read'),
      ),
    );
    expect(
      hdr([rd, rn], 1200),
      allOf(contains('Ran cargo test'), contains('1 read')),
    );
    final explore = [
      for (final n in const ['read', 'read', 'grep', 'web_search'])
        makeToolStep(n, n),
    ];
    for (final (got, want) in [
      (hdr([rd], 300), 'Read tools.rs'),
      (hdr(explore, 0), 'Explored 2 files, 1 search, 1 web search'),
      (humanToolName('web_search', l), 'Search web'),
      (humanToolName('web_fetch', l), 'Fetch web'),
      (
        humanToolName('skill_load', l, args: const {'name': 'rust-audit'}),
        'Loaded rust-audit skill',
      ),
      (humanToolName('mcp__github__create_issue', l), 'Create issue'),
      (mcpServerNamespace('mcp__github__create_issue'), 'github'),
    ]) {
      expect(got, want);
    }
    expect(
      synthesizePendingEditDiff('edit', const {
        'path': 'lib/main.dart',
        'old_string': 'oldLine()',
        'new_string': 'newLine()',
      }, l),
      allOf(
        contains('--- lib/main.dart'),
        contains('-oldLine()'),
        contains('+newLine()'),
      ),
    );
    String makeLines(int n) => List.generate(n, (i) => 'line $i').join('\n');
    final ar = loadShellCatalogs()..setLocale('ar');
    final vi = loadShellCatalogs()..setLocale('vi');
    expect(
      synthesizePendingEditDiff('edit', {'new_string': makeLines(81)}, l),
      contains('... (1 more line)'),
    );
    expect(
      synthesizePendingEditDiff('edit', {'new_string': makeLines(85)}, l),
      contains('... (5 more lines)'),
    );
    expect(
      synthesizePendingEditDiff('edit', {'new_string': makeLines(82)}, ar),
      contains('... (سطران إضافيان)'),
    );
    expect(
      synthesizePendingEditDiff('edit', {'new_string': makeLines(85)}, ar),
      contains('... (5 أسطر إضافية)'),
    );
    expect(
      synthesizePendingEditDiff('edit', {'new_string': makeLines(92)}, ar),
      contains('... (12 سطرًا إضافيًا)'),
    );
    expect(
      synthesizePendingEditDiff('edit', {'new_string': makeLines(85)}, vi),
      contains('... (5 dòng nữa)'),
    );
    final hits = parseWebSearchResults(
      '1. [Flutter Docs](https://docs.flutter.dev/ui)\n2. [Rust Book](https://doc.rust-lang.org/book/)\n',
    );
    expect(
      (hits.length, hits[0].title, hits[0].host, hits[0].url),
      (2, 'Flutter Docs', 'docs.flutter.dev', 'https://docs.flutter.dev/ui'),
    );
    const iconMap = {
      'read_file': BistreUiIcon.document,
      'grep': BistreUiIcon.search,
      'web_fetch': BistreUiIcon.globe,
      'mcp_github': BistreUiIcon.mcpPlug,
      'shell': BistreUiIcon.terminal,
      'fs_delete': BistreUiIcon.trash,
      'fs_list': BistreUiIcon.folder,
      'fs_move': BistreUiIcon.edit,
      'agent_delegate': BistreUiIcon.branchTree,
    };
    iconMap.forEach((k, v) => expect(toolIconFor(k), v));
    final rows = pairSplitDiffRows(kSampleDiff);
    expect(rows.where((r) => r.header).map((r) => r.left), [
      '--- a/lib.rs',
      '+++ b/lib.rs',
      '@@ -1,3 +1,3 @@',
    ]);
    expect(rows.where((r) => !r.header).map((r) => (r.left, r.right)), [
      (' fn keep() {}', ' fn keep() {}'),
      ('-let old = 1;', '+let new = 2;'),
      (null, '+let extra = 3;'),
      (' tail();', ' tail();'),
    ]);
  });

  testWidgets(
    'drawer: approval diff, search, images, quote, rewind, Markdown',
    (t) async {
      await t.runAsync(MathFontGate.ensureLoaded);
      String? url, qt, cp, ap, ln;
      EngineNodeAttachment? img;
      await _put(
        t,
        UnifiedThinkingToolDrawer(
          steps: sampleDrawerApprovalSteps(),
          totalDurationMs: 3200,
          onCopyCode: (_) {},
          onApproveOnce: (x) => ap = x,
          onRewindCheckpoint: (x) => cp = x,
          onQuoteThinking: (x) => qt = x,
          onOpenLink: (u) => url = u,
          onOpenAttachment: (a) => img = a,
          attachmentPathResolver: (a) => '/no/${a.blobRelPath}',
        ),
      );
      expect(_fc('Thought #1'), findsNothing);
      expect(_fc('web_search'), findsNothing);
      for (final s in [
        'Search web',
        '-oldVal',
        '+newVal',
        k(L10nKey.toolApproveOnce),
      ]) {
        expect(find.text(s), findsOneWidget);
      }
      await _tap(t, find.text('Search web'));
      await _tap(t, find.text('Flutter Widgets'), false);
      expect(url, 'https://docs.flutter.dev/ui/widgets');
      expect(find.byType(ToolResultImages), findsOneWidget);
      await _tap(t, find.bySemanticsLabel('diagram.png'), false);
      await _tap(t, find.text(k(L10nKey.toolRewind)), false);
      await _tap(t, find.text(k(L10nKey.toolApproveOnce)), false);
      expect((img?.name, cp, ap), ('diagram.png', 'cp-1', 'ed-1'));

      await _put(
        t,
        buildThoughtMarkdownColumn(
          onQuote: (x) => qt = x,
          onOpenLink: (u) => ln = u,
        ),
      );
      expect(
        find.byWidgetPredicate((w) => w is MarkdownFolioView && w.compact),
        findsAtLeastNWidgets(1),
      );
      expect(find.byType(MathFolioView), findsOneWidget);
      expect(find.byType(FolioDivider), findsAtLeastNWidgets(1));
      expect(
        _txt(t),
        allOf(
          contains('α + β'),
          contains('[bad](javascript:alert(1))'),
          contains('γ + δ'),
        ),
      );
      await _tap(t, iconButtonByIcon(BistreUiIcon.reply).first, false);
      expect(qt, isNotNull);
      await _tap(t, find.text('Site'), false);
      expect(ln, 'https://example.org/guide');
    },
  );

  testWidgets('drawer: signed reasoning, collapse, diff peek, and shell cmd', (
    t,
  ) async {
    final dw = _drawer(
      sampleStreamingReadSteps(),
      live: '**Checking root cause**\nInspecting `continue_turn` wiring.',
      stream: true,
      sig: true,
    );
    await _put(t, dw, const Size(900, 900), false);
    expect(
      _txt(t),
      allOf(contains('Checking root cause'), isNot(contains('**Checking'))),
    );
    expect(find.text(k(L10nKey.chatPeekSignatureVerified)), findsOneWidget);
    await _tap(t, _fc('Explored'));
    expect(find.text('Read 2'), findsOneWidget);
    expect(_fc('Thought #1'), findsNothing);

    final big = List.filled(
      18,
      'Verifying **bold heading** and `inline_code`.',
    ).join('\n\n');
    await _put(
      t,
      _drawer([makeThoughtStep('tl', big, 75000)], ms: 75000, open: true),
    );
    expect(_fc('1m 15s'), findsOneWidget);
    final col = find.text(k(L10nKey.chatCollapse));
    await _tap(t, col);
    expect(col, findsNothing);

    await _put(
      t,
      SizedBox(width: 780, child: _drawer(sampleEditAndShellSteps(), ms: 1620)),
    );
    await _tap(t, find.byType(UnifiedThinkingToolDrawer).first);
    for (final f in [_fc('L120-125'), find.text('+3'), find.text('-1')]) {
      expect(f, findsOneWidget);
    }
    await _tap(t, _fc('L120-125'));
    for (final f in [
      find.byType(ToolDiffViewer),
      find.text('+newLine1'),
      find.text('-oldLine'),
    ]) {
      expect(f, findsOneWidget);
    }
    await _tap(t, _fc('cargo nextest run'));
    expect(find.text(kSampleLongCmd), findsOneWidget);
  });

  testWidgets('Split diff toggle (wide vs narrow)', (t) async {
    Future<void> show(double w) async {
      final st = makeToolStep(
        'e1',
        'edit',
        summary: 'edit lib.rs',
        diff: kSampleDiff,
      );
      final box = Center(
        child: SizedBox(width: w - 40, child: _drawer([st], open: true)),
      );
      await _put(t, box, Size(w, 900), false);
      await _tap(t, _fc('lib.rs').last);
    }

    await show(1200);
    await _tap(t, find.text(k(L10nKey.toolDiffSplit)), false);
    final rm = t.getTopLeft(find.text('-let old = 1;'));
    final add = t.getTopLeft(find.text('+let new = 2;'));
    expect((rm.dy, rm.dx < add.dx), (add.dy, true));
    expect(find.text(' fn keep() {}'), findsNWidgets(2));
    expect(find.text(k(L10nKey.toolDiffUnified)), findsOneWidget);
    await show(520);
    expect(find.text(k(L10nKey.toolDiffSplit)), findsNothing);
    expect(find.text(' fn keep() {}'), findsOneWidget);
  });

  testWidgets(
    'committed tool steps, interleaved thinking, and ask_user across layouts/RTL',
    (t) async {
      for (final lo in const [ShellLayout.desktop, ShellLayout.phone]) {
        await openChatShell(
          t,
          seedToolStepsGateway(twoSteps: false),
          layout: lo,
          (s) async {
            expect(find.byType(UnifiedThinkingToolDrawer), findsOneWidget);
            expect(_fc('SECRET-NOTE-BODY'), findsNothing);
            expect(_fc('It says hello.'), findsOne);
            await _tap(t, _fc('Explored'));
            for (final f in [
              find.text('Read'),
              find.text(k(L10nKey.toolNameGrep)),
              find.text('hello'),
              _fc('note.txt'),
            ]) {
              expect(f, findsOneWidget);
            }
          },
        );
        await openChatShell(
          t,
          seedToolStepsGateway(twoSteps: true),
          layout: lo,
          (s) async {
            await _tap(t, _fc('Ran grep hello'));
            final ths = _fc('Thought');
            expect(ths, findsNWidgets(2));
            await _tap(t, ths.first);
            await _tap(t, ths.last);
            final ys = [
              for (final x in const [
                'Open the note first.',
                'note.txt',
                'Now search for hello.',
                'grep hello',
              ])
                t.getTopLeft(_fc(x).last).dy,
            ];
            expect(ys, List<double>.of(ys)..sort());
            expect(ys.toSet().length, 4);
            expect(_fc('More detail.'), findsOneWidget);
          },
        );
      }
      for (final (lo, sc, lc) in const [
        (ShellLayout.desktop, 1.0, 'en'),
        (ShellLayout.phone, 2.0, 'en'),
        (ShellLayout.phone, 1.0, 'ar'),
      ]) {
        final gw = seedToolStepsGateway(twoSteps: false, asked: true);
        await openChatShell(t, gw, layout: lo, scale: sc, locale: lc, (
          s,
        ) async {
          expect(find.byType(AskUserCard), findsOneWidget);
          expect(_fc('Which file next?'), findsOneWidget);
          expect(t.takeException(), isNull);
          await _tap(t, find.widgetWithText(EngravedButton, 'plan.txt'));
          expect(
            gw.callsTo('sendAndStreamReply').single.args['userContent'],
            'plan.txt',
          );
          final todo = find.widgetWithText(
            EngravedButton,
            'todo.txt',
            skipOffstage: false,
          );
          expect(t.widget<EngravedButton>(todo).onPressed, isNull);
        });
      }
    },
  );

  testWidgets('live step dedup and single Thinking label during streaming', (
    t,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final tid = gw.seedThread(title: 'Live', updatedAtMs: 2000).id;
    final u = gw.seedNode(threadId: tid, role: 'user', content: 'Read it.').id;
    await openChatShell(t, gw, layout: ShellLayout.desktop, threadId: tid, (
      s,
    ) async {
      final c = s.controller;
      gw
        ..emit(RunStartedEvent(threadId: tid, nodeId: 'live-1'))
        ..emit(
          ThinkingDeltaEvent(
            threadId: tid,
            nodeId: 'live-1',
            delta: '**Draft**\nRead the file.',
          ),
        );
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(c.liveTurn.value?.thinking, isNotEmpty);
      final label = s.t(L10nKey.chatThinkingLabel);
      expect(_txt(t).split('\n').where((x) => x.trim() == label), hasLength(1));
      final stp = commitLiveReadCall(gw, tid, u);
      final eRun = ToolActivityEntry(
        id: 'c9',
        toolName: 'read',
        summary: 'read live.txt',
        status: 'running',
        threadId: tid,
        runId: 'run-1',
      );
      c.recordToolActivity(eRun);
      await t.pump();
      expect(c.liveTurn.value?.thinking, isEmpty);
      final liveSteps = _drs(t, 'read live.txt').single;
      expect(
        liveSteps.whereType<ToolTimelineStep>().single.entry.status,
        'running',
      );
      commitLiveReadResult(gw, tid, stp.id);
      c.recordToolActivity(eRun.withStatus('completed'));
      await t.pump();
      final done = _drs(t, 'read live.txt').single;
      expect(done.first, isA<ThoughtTimelineStep>());
      expect((done.last as ToolTimelineStep).entry.toolName, 'read');
      gw.emit(
        RunFinishedEvent(threadId: tid, nodeId: 'live-1', cancelled: false),
      );
      await pumpFrames(t);
    });
  });

  testWidgets(
    'tool approval submission resets button state on IPC error and surfaces diagnostic banner',
    (t) async {
      final reported = <Object>[];
      final prevOnError = FlutterError.onError;
      FlutterError.onError = (details) => reported.add(details.exception);
      addTearDown(() => FlutterError.onError = prevOnError);

      final l10n = loadShellCatalogs();
      const entry = ToolActivityEntry(
        id: 'call-err',
        toolName: 'shell',
        summary: 'echo hi',
        status: 'awaiting_approval',
        argumentsJson: '{"command":"echo hi"}',
        threadId: 'thread-1',
        runId: 'run-1',
      );
      await _put(
        t,
        ToolTimelineRow(
          entry: entry,
          onApproveOnce: (_) => Future<void>.error(StateError('ipc_fail')),
        ),
      );
      final approveBtn = find.widgetWithText(
        EngravedButton,
        l10n.t(L10nKey.toolApproveOnce),
      );
      expect(t.widget<EngravedButton>(approveBtn).onPressed, isNotNull);
      await _tap(t, approveBtn);
      expect(reported, isNotEmpty);
      expect(t.widget<EngravedButton>(approveBtn).onPressed, isNotNull);

      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<bool>(
          'respondToolApproval',
          (_) => Future<bool>.error(StateError('diag.daemon.unavailable')),
        );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final c = s.controller;
        final tid = c.activeThread!.id;
        c.recordToolActivity(
          ToolActivityEntry(
            id: 'call-ipc',
            toolName: 'shell',
            summary: 'echo hi',
            status: 'awaiting_approval',
            argumentsJson: '{"command":"echo hi"}',
            threadId: tid,
            runId: 'run-ipc',
          ),
        );
        await c.respondToolApproval('call-ipc', 'approve_once');
        await t.pump();
        expect(c.lastDiagnosticKey, 'diag.daemon.unavailable');
        expect(
          c.toolActivities.firstWhere((e) => e.id == 'call-ipc').status,
          'awaiting_approval',
        );
      });
    },
  );

  testWidgets(
    'collapsed thinking rope stream avoids flattening and body builds and expands mid-stream',
    (t) async {
      final notifier = LiveTurnNotifier()..start('thread-1', 'node-think');
      addTearDown(notifier.dispose);
      final quoted = <String>[];
      LiveTextRope.debugTotalFlattenCount = 0;
      UnifiedThinkingToolDrawer.debugBodyBuildCount = 0;

      await _put(
        t,
        ValueListenableBuilder<LiveTurn?>(
          valueListenable: notifier,
          builder: (context, turn, _) => UnifiedThinkingToolDrawer(
            steps: const <TurnTimelineStep>[],
            liveThinkingRope: turn?.thinkingRope,
            liveThinkingVersion: turn?.thinkingVersion ?? 0,
            liveThinkingStreamId: turn?.nodeId,
            isStreaming: true,
            onCopyCode: (_) {},
            onQuoteThinking: quoted.add,
          ),
        ),
        const Size(900, 900),
        false,
      );

      for (var i = 0; i < 50; i++) {
        notifier.appendThinking(
          'thread-1',
          'Step $i: inspecting rope chunk boundaries and memoized headers.\n',
          nodeId: 'node-think',
        );
        await t.pump(const Duration(milliseconds: 16));
      }

      expect(notifier.value?.thinkingVersion, 50);
      expect(LiveTextRope.debugTotalFlattenCount, 0);
      expect(UnifiedThinkingToolDrawer.debugBodyBuildCount, 0);

      await _tap(t, find.byType(ActivityRowTap).first);
      expect(UnifiedThinkingToolDrawer.debugBodyBuildCount, greaterThan(0));
      expect(LiveTextRope.debugTotalFlattenCount, 0);
      expect(_txt(t), contains('Step 49: inspecting rope chunk boundaries'));

      final quoteBtn = find.byWidgetPredicate(
        (w) => w is BistreIconButton && w.icon == BistreUiIcon.reply,
      );
      await t.ensureVisible(quoteBtn);
      await _tap(t, quoteBtn);
      expect(quoted, hasLength(1));
      expect(quoted.single, contains('Step 0:'));
      expect(quoted.single, contains('Step 49:'));
    },
  );

  testWidgets(
    'rebuilding tool drawer with 50 steps keeps JSON decode count constant after first frame',
    (t) async {
      clearTimelineMemoCaches();
      final steps = <TurnTimelineStep>[
        for (var i = 0; i < 50; i++)
          makeToolStep(
            'step-$i',
            i.isEven ? 'read' : 'shell',
            args: i.isEven
                ? '{"path":"lib/file_$i.dart"}'
                : '{"command":"cargo test -- step_$i"}',
          ),
      ];
      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      await _put(
        t,
        ValueListenableBuilder<int>(
          valueListenable: tick,
          builder: (context, _, _) => UnifiedThinkingToolDrawer(
            steps: List<TurnTimelineStep>.of(steps),
            isStreaming: true,
            onCopyCode: (_) {},
          ),
        ),
        const Size(900, 900),
        false,
      );
      final afterFirstFrame = debugArgsDecodeCount;
      expect(afterFirstFrame, 50);

      for (var frame = 1; frame <= 10; frame++) {
        tick.value = frame;
        await t.pump(const Duration(milliseconds: 16));
      }
      expect(debugArgsDecodeCount, afterFirstFrame);
    },
  );

  testWidgets(
    'DisclosureReveal childBuilder skips building while closed and builds lazily when opened',
    (t) async {
      var builds = 0;
      final open = ValueNotifier<bool>(false);
      addTearDown(open.dispose);
      await _put(
        t,
        ValueListenableBuilder<bool>(
          valueListenable: open,
          builder: (context, isOpen, _) => DisclosureReveal(
            open: isOpen,
            childBuilder: (_) {
              builds++;
              return const SizedBox(height: 40);
            },
          ),
        ),
      );
      expect(builds, 0);
      open.value = true;
      await t.pumpAndSettle();
      expect(builds, 1);
    },
  );

  testWidgets('quick-picker saves draft, filters tags, and syncs presets', (
    t,
  ) async {
    Finder ed(String key) => find.descendant(
      of: find.byKey(Key(key)),
      matching: find.byType(EditableText),
    );
    await withShell(t, (s) async {
      await t.tap(ed('composer_input'));
      await t.enterText(ed('composer_input'), 'Summarize {{doc}} in 3 bullets');
      await t.pump();
      await t.tap(find.byKey(const Key('composer_prompts_button')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('composer_prompts_popover')), findsOneWidget);
      await t.tap(find.byKey(const Key('composer_prompts_save_draft_btn')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('prompt_editor_dialog')), findsOneWidget);
      await t.enterText(ed('prompt_editor_title_input'), 'Three Bullets');
      await t.enterText(ed('prompt_editor_tags_input'), 'summary, quick');
      await t.tap(find.byKey(const Key('prompt_editor_save_btn')));
      await t.pumpAndSettle();
      expect(
        s.controller.userPromptTemplates.any((p) => p.title == 'Three Bullets'),
        isTrue,
      );
      await t.tap(find.byKey(const Key('composer_prompts_button')));
      await t.pumpAndSettle();
      await t.tap(find.text('summary'));
      await t.pumpAndSettle();
      expect(find.text('Three Bullets'), findsOneWidget);
      final exported = await s.controller.exportPromptTemplatesJson();
      expect(exported, contains('Three Bullets'));
      expect(
        await s.controller.importPromptTemplatesJson(exported!),
        greaterThanOrEqualTo(1),
      );
      await s.controller.savePromptPreset(
        'Strict Reviewer\nBe concise and direct.',
      );
      await t.pumpAndSettle();
      final saved = s.controller.promptPresets.firstWhere(
        (p) => p.name == 'Strict Reviewer',
      );
      expect(saved.text, 'Strict Reviewer\nBe concise and direct.');
      expect(
        s.controller.allPromptTemplates.any(
          (p) => p.isSystemScope && p.title == 'Strict Reviewer',
        ),
        isTrue,
      );
      expect(
        s.controller.userPromptTemplates.any(
          (p) => p.title == 'Strict Reviewer',
        ),
        isFalse,
      );
      await s.controller.deletePromptPreset(saved);
      await t.pumpAndSettle();
      expect(
        s.controller.promptPresets.any((p) => p.name == 'Strict Reviewer'),
        isFalse,
      );
    });
  });
}
