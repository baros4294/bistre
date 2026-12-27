import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/scroll_to_latest_pill.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/live_run_status_bar.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/gallery_harness.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'draft_cost_test_cases.dart';

const _unicodeWs =
    '\t\n\x0B\x0C\r \u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF';

void main() {
  test('LiveTurnNotifier buffer, incremental word counts, and copyWith', () {
    final n = LiveTurnNotifier();
    addTearDown(n.dispose);

    n.start('t1', 'n1');
    for (var i = 0; i < 500; i++) {
      n.appendText('t1', 'word$i ');
      n.appendThinking('t1', 'step$i ');
    }
    n.flush();
    expect(n.value?.text, contains('word499'));
    expect(n.value?.thinking, contains('step499'));

    n.start('t1', 'n2');
    expect((n.value?.textWordCount, n.value?.thinkingWordCount), (0, 0));
    const textSteps = {
      '   ': 0,
      '\t\r\n': 0,
      'hel': 1,
      'lo': 1,
      '  ': 1,
      'wo': 2,
      'rld': 2,
      '\u00A0': 2,
      'next': 3,
      '\u2003\u3000': 3,
      'final': 4,
      '\uFEFF': 4,
      'end': 5,
    };
    textSteps.forEach((d, w) {
      n.appendText('t1', d);
      expect(
        (n.value!.textWordCount, countLiveTurnWords(n.value!.text)),
        (w, w),
      );
    });
    const thinkSteps = {'th': 1, 'ink': 1, '\u2028': 1, 'mo': 2, 're': 2};
    thinkSteps.forEach((d, w) {
      n.appendThinking('t1', d);
      final t = n.value!;
      expect((t.thinkingWordCount, countLiveTurnWords(t.thinking)), (w, w));
    });
    for (final u in _unicodeWs.codeUnits) {
      final ws = String.fromCharCode(u);
      expect((countLiveTurnWords(ws), countLiveTurnWords('a${ws}b')), (0, 2));
    }
    n.seed(text: 'alpha be', thinking: 'step o');
    expect((n.value?.textWordCount, n.value?.thinkingWordCount), (2, 2));
    n
      ..appendText('t1', 'ta gamma')
      ..appendThinking('t1', 'ne two');
    expect((n.value?.textWordCount, n.value?.thinkingWordCount), (3, 3));
    n.clear();
    expect(n.value, isNull);
    n
      ..start('t2', 'n3')
      ..appendText('t2', 'after');
    expect(n.value?.textWordCount, 1);

    const base = LiveTurn(
      threadId: 't1',
      nodeId: 'n1',
      text: 'one two',
      thinking: 'hmm',
      textWordCount: 2,
      thinkingWordCount: 1,
    );
    final ct = base.copyWith(text: 'a b c d');
    final ck = base.copyWith(thinking: 'x y z');
    const unc = LiveTurn(
      threadId: 't1',
      nodeId: 'n1',
      text: '  hi\u3000there ',
      thinking: 'one\ntwo',
    );
    expect(
      [
        ct.textWordCount,
        ct.resolvedTextWordCount,
        ck.thinkingWordCount,
        ck.resolvedThinkingWordCount,
        base.copyWith(runStartedAtMs: 123).textWordCount,
        base.copyWith(text: 'a b c', textWordCount: 3).textWordCount,
        unc.resolvedTextWordCount,
        unc.resolvedThinkingWordCount,
      ],
      [null, 4, null, 3, 2, 3, 2, 2],
    );
  });

  testWidgets('paced reveal, surrogate-safe catch-up, and VSync throttle', (
    tester,
  ) async {
    final live = LiveTurnNotifier()..shouldPace = () => true;
    addTearDown(live.dispose);
    const fullText = 'alpha beta gamma delta epsilon';
    const fullThinking = 'first second third';
    live
      ..start('t1', 'n1')
      ..appendText('t1', fullText)
      ..appendThinking('t1', fullThinking);
    var partial = 0;
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final t = live.value!;
      expect(
        (t.textWordCount, t.thinkingWordCount),
        (countLiveTurnWords(t.text), countLiveTurnWords(t.thinking)),
      );
      if (t.text.isNotEmpty && t.text.length < fullText.length) partial++;
      if (t.text == fullText && t.thinking == fullThinking) break;
    }
    expect(partial, greaterThan(0));
    expect(
      (
        live.value?.text,
        live.value?.textWordCount,
        live.value?.thinkingWordCount,
      ),
      (fullText, 5, 3),
    );

    live.start('t', 'n');
    live.appendText('t', 'a' * 20);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(live.value!.text.length, inExclusiveRange(0, 20));
    live.appendText('t', '\u{1F600}' * 600);
    for (var i = 0; i < 70; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final s = live.value!.text;
      expect(
        s.isEmpty ||
            s.codeUnitAt(s.length - 1) < 0xD800 ||
            s.codeUnitAt(s.length - 1) > 0xDBFF,
        isTrue,
      );
    }
    expect(live.value!.text.length, 1220);

    var ticks = 0;
    live.addListener(() => ticks++);
    live.shouldPace = () => false;
    live
      ..minInterval = const Duration(milliseconds: 33)
      ..start('t1', 'm1');
    ticks = 0;
    live
      ..appendText('t1', 'hel')
      ..appendText('t1', 'lo ');
    expect(ticks, 0);
    await tester.pump(const Duration(milliseconds: 16));
    expect(
      (ticks, live.value?.text, live.value?.textWordCount),
      (1, 'hello ', 1),
    );
    live.appendText('t1', 'wo');
    await tester.pump(const Duration(milliseconds: 16));
    expect(ticks, 1);
    await tester.pump(const Duration(milliseconds: 35));
    expect(ticks, 2);
    live.appendText('t1', 'rld');
    await tester.pump(const Duration(milliseconds: 40));
    expect((live.value?.text, live.value?.textWordCount), ('hello world', 2));
  });

  testWidgets('incremental parse cache and InlineLiveRunStatus selection', (
    tester,
  ) async {
    MarkdownFolioView.debugClearParseCache();
    await pumpFresh(
      tester,
      SingleChildScrollView(
        child: MarkdownFolioView(
          markdown: kStreamingSampleDoc,
          onCopyCode: (_) {},
        ),
      ),
      settle: true,
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Heading One'), findsOneWidget);
    expect(find.text('Col A'), findsOneWidget);
    expect(find.textContaining('Final concluding paragraph'), findsOneWidget);

    final writes = mockClipboard(tester);
    await withShell(tester, (app) async {
      final tid = app.controller.activeThread!.id;
      app.gateway
        ..emit(RunStartedEvent(threadId: tid, nodeId: 'live-1'))
        ..emit(
          DeltaBatchEvent(threadId: tid, nodeId: 'live-1', textDelta: 'one tw'),
        )
        ..emit(
          DeltaBatchEvent(
            threadId: tid,
            nodeId: 'live-1',
            textDelta: 'o three',
          ),
        );
      await tester.pump(const Duration(milliseconds: 20));
      app.controller.liveTurn.flush();
      await tester.pump();
      final words = app.t(L10nKey.chatStatusWordCount, {'count': 3});
      final bar = find.byType(InlineLiveRunStatus);
      expect(
        find.descendant(of: bar, matching: find.textContaining(words)),
        findsOneWidget,
      );
      await pumpFresh(
        tester,
        SelectableRegion(
          selectionControls: emptyTextSelectionControls,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Selectable body'),
              ListenableBuilder(
                listenable: app.controller,
                builder: (_, _) =>
                    InlineLiveRunStatus(controller: app.controller),
              ),
            ],
          ),
        ),
      );
      final el = tester.element(find.text('Selectable body'));
      Actions.invoke(
        el,
        const SelectAllTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      Actions.invoke(el, CopySelectionTextIntent.copy);
      await tester.pump();
      expect(writes.last, 'Selectable body');
      expect(writes.last, isNot(contains(words)));
      app.gateway.emit(
        RunFinishedEvent(threadId: tid, nodeId: 'live-1', cancelled: false),
      );
      await tester.pumpAndSettle();
    });
  });

  testWidgets('streaming deltas never notify, re-layout, or repaint shell', (
    tester,
  ) async {
    final (ctrl, gw, l10n) = await bootGalleryController();
    tester.view
      ..physicalSize = const Size(1320, 820)
      ..devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view
        ..resetPhysicalSize()
        ..resetDevicePixelRatio();
    });
    await tester.pumpWidget(
      BistreApp(l10nController: l10n, folioController: ctrl),
    );
    await tester.pumpAndSettle();
    ctrl.liveTurn.shouldPace = () => false;
    final tid = ctrl.activeThread!.id;
    gw.emit(RunStartedEvent(threadId: tid, nodeId: 'live'));
    await tester.pump();
    var sh = 0, lf = 0;
    void onS() => sh++;
    void onL() => lf++;
    ctrl.addListener(onS);
    ctrl.liveTurn.addListener(onL);
    Future<void> emit(int n, String Function(int) line) async {
      for (var i = 0; i < n; i++) {
        gw.emit(
          DeltaBatchEvent(threadId: tid, nodeId: 'live', textDelta: line(i)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
    }

    int blocks(String k) => FlutterTimeline.debugCollect().aggregatedBlocks
        .where((b) => b.name == k)
        .fold<int>(0, (s, b) => s + b.count);
    FlutterTimeline.debugCollectionEnabled = true;
    debugProfileLayoutsEnabled = true;
    FlutterTimeline.debugReset();
    await emit(20, (i) => 'w$i ');
    final shLayouts = blocks('_RenderLayoutBuilder');
    debugProfileLayoutsEnabled = false;
    ctrl.removeListener(onS);
    ctrl.liveTurn.removeListener(onL);
    expect((sh, lf), (0, 20));
    expect(shLayouts, lessThan(5));
    await emit(1, (_) => '\n```rust\nfn probe() {\n');
    await emit(20, (i) => '    let v_$i = compute_checkpoint(frames, b);\n');
    debugProfilePaintsEnabled = true;
    FlutterTimeline.debugReset();
    await emit(10, (i) => '    let m_$i = compute_checkpoint(frames, b);\n');
    final mp = blocks('RenderMouseRegion');
    debugProfilePaintsEnabled = false;
    FlutterTimeline.debugCollectionEnabled = false;
    expect(mp / 10.0, lessThan(20.0));
    gw.emit(RunFinishedEvent(threadId: tid, nodeId: 'live', cancelled: false));
    await tester.pumpAndSettle();
    ctrl.dispose();
    await gw.shutdown();
  });

  testWidgets('auto-follow tracks tool stream and yields to trackpad drag', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final chat = await seedConversation(
      gw,
      title: 'Long',
      messages: 12,
      body: (i) => 'message $i\n\n${'Line of text. ' * 40}',
    );
    await withShell(tester, gw: gw, (shell) async {
      gw.emit(RunStartedEvent(threadId: chat.id, nodeId: 'live'));
      await tester.pump(const Duration(milliseconds: 100));
      final feed = find.bySubtype<CustomScrollView>().last;
      final pos = tester
          .state<ScrollableState>(
            find.descendant(of: feed, matching: find.byType(Scrollable)).first,
          )
          .position;
      pos.jumpTo(pos.maxScrollExtent);
      await tester.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 6; i++) {
        gw.emit(_toolExecEvent(chat.id, 'call_$i', 'read', 'ok'));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 100));
      expect(pos.maxScrollExtent - pos.pixels, lessThan(2));
      final drag = await tester.startGesture(
        tester.getCenter(feed),
        kind: PointerDeviceKind.trackpad,
      );
      for (var i = 0; i < 12; i++) {
        await drag.moveBy(const Offset(0, 4));
        gw.emit(
          DeltaBatchEvent(threadId: chat.id, nodeId: 'live', textDelta: 'm$i '),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      final away = pos.maxScrollExtent - pos.pixels;
      await drag.up();
      await tester.pump(const Duration(milliseconds: 100));
      expect(away, greaterThan(30));
    });
  });

  testWidgets('500-turn tool stream stays bounded and idles cleanly', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final chat = await seedConversation(
      gw,
      title: 'Long',
      messages: 4,
      body: (i) => 'message $i',
    );
    await withShell(tester, gw: gw, (shell) async {
      gw.emit(RunStartedEvent(threadId: chat.id, nodeId: 'live'));
      await tester.pump(const Duration(milliseconds: 16));
      MarkdownFolioView.debugClearParseCache();
      for (var turn = 0; turn < 500; turn++) {
        gw
          ..emit(
            _toolExecEvent(
              chat.id,
              'c_$turn',
              'shell',
              'line of output\n' * 2000,
            ),
          )
          ..emit(
            DeltaBatchEvent(
              threadId: chat.id,
              nodeId: 'live',
              textDelta: 'Step $turn done. ',
            ),
          );
        if (turn % 25 == 0) {
          await tester.pump(const Duration(milliseconds: 16));
        }
      }
      await tester.pump(const Duration(milliseconds: 16));
      final rows = shell.controller.toolApprovalController.toolActivities;
      expect(rows.length, lessThanOrEqualTo(kMaxToolActivitiesPerThread));
      expect(
        rows.every((r) => r.outputText.length <= kMaxToolActivityOutputChars),
        isTrue,
      );
      gw.emit(
        RunFinishedEvent(threadId: chat.id, nodeId: 'live', cancelled: false),
      );
      await tester.pumpAndSettle();
      expect(
        (
          tester.binding.hasScheduledFrame,
          tester.binding.transientCallbackCount,
        ),
        (false, 0),
      );
    });
  });

  testWidgets(
    'streaming auto-follow interrupts immediately during active Jump-to-latest animateTo',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = await seedConversation(
        gw,
        title: 'Scroll',
        messages: 16,
        body: (i) => 'turn $i\n\n${'Paragraph text for scrolling. ' * 32}',
      );
      await withShell(tester, gw: gw, (shell) async {
        await shell.controller.applySettingMutation(
          const EngineSettingMutation.textValue(
            'message_nav_visibility',
            'hidden',
          ),
        );
        await tester.pump();
        gw.emit(RunStartedEvent(threadId: chat.id, nodeId: 'live'));
        await tester.pump(const Duration(milliseconds: 50));
        final feed = find.bySubtype<CustomScrollView>().last;
        final pos = tester
            .state<ScrollableState>(
              find
                  .descendant(of: feed, matching: find.byType(Scrollable))
                  .first,
            )
            .position;
        pos.jumpTo(0);
        await tester.pump();
        expect(find.byType(ScrollToLatestPill), findsOneWidget);

        await tester.tap(find.byType(ScrollToLatestPill));
        await tester.pump(const Duration(milliseconds: 32));
        final drag = await tester.startGesture(tester.getCenter(feed));
        await drag.moveBy(const Offset(0, 80));
        await drag.up();
        gw.emit(
          DeltaBatchEvent(
            threadId: chat.id,
            nodeId: 'live',
            textDelta: 'More streaming tokens arriving mid-glide. ',
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(pos.maxScrollExtent - pos.pixels, greaterThan(40));

        gw.emit(
          RunFinishedEvent(threadId: chat.id, nodeId: 'live', cancelled: false),
        );
        await tester.pumpAndSettle();
      });
    },
  );

  testWidgets('liveRegion announces phase transitions and approval flip', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    Finder liveWith(String needle) => find.byWidgetPredicate(
      (w) =>
          w is Semantics &&
          w.properties.liveRegion == true &&
          (w.properties.label ?? '').contains(needle),
    );
    try {
      await withShell(tester, (app) async {
        final tid = app.controller.activeThread!.id;
        app.gateway
          ..emit(RunStartedEvent(threadId: tid, nodeId: 'live-lr'))
          ..emit(
            ThinkingDeltaEvent(
              threadId: tid,
              nodeId: 'live-lr',
              delta: 'Considering options',
            ),
          );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 450));
        final thinkingAnn = app.t(L10nKey.chatStatusThinkingLive, const {
          'meta': '',
        });
        expect(liveWith(thinkingAnn), findsWidgets);

        app.gateway.emit(
          ToolApprovalRequestedEvent(
            threadId: tid,
            runId: 'run-lr',
            callId: 'call-lr',
            toolName: 'shell',
            argumentsJson: '{"command":"echo hi"}',
            riskTier: 'tier2_external_side_effect',
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        final waitingLabel = app.t(L10nKey.studioRunStatusWaitingApproval);
        expect(
          find.descendant(
            of: find.byType(UnifiedThinkingToolDrawer),
            matching: liveWith(waitingLabel),
          ),
          findsOneWidget,
        );

        app.gateway.emit(
          RunFinishedEvent(threadId: tid, nodeId: 'live-lr', cancelled: false),
        );
        await tester.pumpAndSettle();
        expect(
          liveWith(app.t(L10nKey.studioRunStatusCompleted)),
          findsOneWidget,
        );
      });
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'BistreDropdown moves roving platform focus, scrolls long menu, and restores trigger focus',
    (tester) async {
      var selected = 'opt-0';
      final options = <BistreDropdownOption<String>>[
        for (var i = 0; i < 14; i++)
          BistreDropdownOption<String>(value: 'opt-$i', label: 'Option $i'),
      ];
      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: Padding(
            padding: const EdgeInsetsDirectional.all(24),
            child: StatefulBuilder(
              builder: (_, setState) => BistreDropdown<String>(
                options: options,
                selected: selected,
                semanticsLabel: 'Choice',
                onSelected: (v) => setState(() => selected = v),
              ),
            ),
          ),
        ),
        settle: true,
      );
      final trigger = find.byType(BistreDropdown<String>);
      await tester.tap(trigger);
      await tester.pumpAndSettle();
      final menu = find.byKey(const ValueKey<String>('bistre_dropdown_menu'));
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_0',
      );
      final menuScroll = tester
          .state<ScrollableState>(
            find.descendant(of: menu, matching: find.byType(Scrollable)),
          )
          .position;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_1',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_13',
      );
      expect(menuScroll.pixels, greaterThan(0));
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'bistre_dropdown_option_0',
      );
      expect(menuScroll.pixels, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      final triggerNode = Focus.of(
        tester.element(
          find.descendant(of: trigger, matching: find.byType(InkText)).first,
        ),
      );
      expect(triggerNode.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, 'opt-1');
      expect(triggerNode.hasFocus, isTrue);
    },
  );

  testWidgets(
    'FolioMessageFeed settles streaming autoscroll in-layout and ignores horizontal code-card scroll metrics',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final wideLine = 'let wide_identifier = "${'x' * 160}";';
      final chat = await seedConversation(
        gw,
        title: 'Anchored',
        messages: 10,
        body: (i) => i == 9
            ? 'Code turn:\n\n```rust\n$wideLine\n```\n'
            : 'Turn $i\n\n${'Body paragraph content for vertical overflow. ' * 20}',
      );
      await withShell(tester, gw: gw, (shell) async {
        await shell.controller.applySettingMutation(
          const EngineSettingMutation.textValue(
            'message_nav_visibility',
            'hidden',
          ),
        );
        await tester.pump();
        final feed = find.bySubtype<CustomScrollView>().last;
        final verticalScroll = tester.state<ScrollableState>(
          find.descendant(of: feed, matching: find.byType(Scrollable)).first,
        );
        final pos = verticalScroll.position;
        pos.jumpTo(pos.maxScrollExtent);
        await tester.pump();

        // Start streaming and emit a multi-line delta; in-layout anchoring must settle without scheduling another frame.
        gw.emit(RunStartedEvent(threadId: chat.id, nodeId: 'live-anchor'));
        await tester.pump(const Duration(milliseconds: 50));
        final maxBefore = pos.maxScrollExtent;
        gw.emit(
          DeltaBatchEvent(
            threadId: chat.id,
            nodeId: 'live-anchor',
            textDelta: List<String>.generate(
              10,
              (i) => 'Paragraph $i of live streaming response.',
            ).join('\n\n'),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        expect(pos.maxScrollExtent, greaterThan(maxBefore));
        expect(pos.maxScrollExtent - pos.pixels, lessThan(1.0));
        expect(find.byType(ScrollToLatestPill), findsNothing);

        // Scroll the nested horizontal code card scroller; vertical scroll pinning must remain unaffected.
        final hScroll = find.byWidgetPredicate(
          (w) =>
              w is SingleChildScrollView &&
              w.scrollDirection == Axis.horizontal,
        );
        expect(hScroll, findsWidgets);
        final hPos = tester
            .state<ScrollableState>(
              find
                  .descendant(
                    of: hScroll.first,
                    matching: find.byType(Scrollable),
                  )
                  .first,
            )
            .position;
        final verticalBeforeHorizontal = pos.pixels;
        if (hPos.maxScrollExtent > 0) {
          hPos.jumpTo(hPos.maxScrollExtent);
          await tester.pump();
        }
        expect(pos.pixels, closeTo(verticalBeforeHorizontal, 1.0));

        // Manual scroll-up detaches autoscroll and reveals ScrollToLatestPill even as more tokens arrive.
        final drag = await tester.startGesture(
          tester.getCenter(feed),
          kind: PointerDeviceKind.trackpad,
        );
        await drag.moveBy(const Offset(0, 260));
        await drag.up();
        await tester.pump();
        expect(find.byType(ScrollToLatestPill), findsOneWidget);
        final detachedPixels = pos.pixels;
        gw.emit(
          DeltaBatchEvent(
            threadId: chat.id,
            nodeId: 'live-anchor',
            textDelta: '\n\nMore tokens while user reads earlier messages.\n',
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(pos.pixels, closeTo(detachedPixels, 2.0));
        expect(pos.maxScrollExtent - pos.pixels, greaterThan(120.0));

        gw.emit(
          RunFinishedEvent(
            threadId: chat.id,
            nodeId: 'live-anchor',
            cancelled: false,
          ),
        );
        await tester.pumpAndSettle();
      });
    },
  );
  registerDraftCostTests();
}

ToolExecutionUpdatedEvent _toolExecEvent(
  String threadId,
  String id,
  String tool,
  String out,
) => ToolExecutionUpdatedEvent(
  threadId: threadId,
  runId: 'run-1',
  callId: id,
  toolName: tool,
  summary: '$tool $id',
  status: 'completed',
  riskTier: tool == 'read' ? 'tier0_read_only' : 'tier2_external_side_effect',
  outputText: out,
  durationMs: 1,
);
