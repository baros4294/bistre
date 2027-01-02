import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart'
    show RunStartedEvent, ToolExecutionUpdatedEvent;
import 'package:bistre_app/design/theme/bistre_theme.dart'
    show ViewportLayoutScope;
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart'
    show ComposerTriggerMenu;
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/timeline/live_run_status_bar.dart'
    show InlineLiveRunStatus;
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/live_turn_notifier.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_screen.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

EditableText _composerEditable(WidgetTester tester) =>
    tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const Key('composer_input')),
        matching: find.byType(EditableText),
      ),
    );

List<ListenableBuilder> _composerListenableBuilders(WidgetTester tester) =>
    tester
        .widgetList<ListenableBuilder>(
          find.descendant(
            of: find.byType(FolioComposer),
            matching: find.byType(ListenableBuilder),
          ),
        )
        .toList();

void main() {
  testWidgets('mobile shell skips ready rebuild on unrelated session notify', (
    tester,
  ) async {
    final l10n = loadShellCatalogs();
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
      onLocaleSynced: l10n.setLocale,
      onClockFormatSynced: l10n.setClockFormat,
      isDevEnvironment: true,
    );
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('memory');

    await pumpThemed(
      tester,
      FolioShellScreen(controller: ctrl),
      size: ShellLayout.phone.size,
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 250));

    final beforeScope = tester.widget<ViewportLayoutScope>(
      find.byType(ViewportLayoutScope),
    );

    ctrl.session.notify();
    await tester.pump();
    ctrl.session.notify();
    await tester.pump();

    final afterScope = tester.widget<ViewportLayoutScope>(
      find.byType(ViewportLayoutScope),
    );
    expect(identical(beforeScope, afterScope), isTrue);
  });

  testWidgets('live turn uses single timer during scroll throttle window', (
    tester,
  ) async {
    var createdTimers = 0;
    final notifier = LiveTurnNotifier()..coalescePerVsync = true;
    addTearDown(notifier.dispose);

    await runZoned(
      () async {
        notifier.start('t1', 'n1');
        notifier.appendText('t1', 'hello');
        await tester.pump(const Duration(milliseconds: 16));
        expect(notifier.value?.text, 'hello');

        notifier.setUserScrolling(true);
        notifier.appendText('t1', ' world');
        await tester.pump(const Duration(milliseconds: 16));

        expect(createdTimers, 1);
        expect(SchedulerBinding.instance.transientCallbackCount, 0);
        expect(notifier.value?.text, 'hello');

        for (var i = 0; i < 6; i++) {
          notifier.appendText('t1', ' $i');
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(createdTimers, 1);
        expect(SchedulerBinding.instance.transientCallbackCount, 0);
        expect(notifier.value?.text, 'hello');

        await tester.pump(const Duration(milliseconds: 220));
        await tester.pump(const Duration(milliseconds: 16));
        expect(notifier.value?.text, 'hello world 0 1 2 3 4 5');
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, f) {
          createdTimers++;
          return parent.createTimer(zone, duration, f);
        },
      ),
    );
  });

  testWidgets('scroll end cancels throttle timer for immediate flush', (
    tester,
  ) async {
    final notifier = LiveTurnNotifier()..coalescePerVsync = true;
    addTearDown(notifier.dispose);

    notifier.start('t1', 'n1');
    notifier.appendText('t1', 'a');
    await tester.pump(const Duration(milliseconds: 16));

    notifier.setUserScrolling(true);
    notifier.appendText('t1', 'b');
    await tester.pump(const Duration(milliseconds: 16));
    expect(notifier.value?.text, 'a');

    notifier.setUserScrolling(false);
    await tester.pump(const Duration(milliseconds: 16));
    expect(notifier.value?.text, 'ab');

    await tester.pump(const Duration(milliseconds: 400));
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
  });

  testWidgets('flush or dispose cancels pending throttle timer cleanly', (
    tester,
  ) async {
    final flushed = LiveTurnNotifier()..coalescePerVsync = true;
    addTearDown(flushed.dispose);
    flushed.start('t1', 'n1');
    flushed.appendText('t1', 'x');
    await tester.pump(const Duration(milliseconds: 16));
    flushed.setUserScrolling(true);
    flushed.appendText('t1', 'y');
    await tester.pump(const Duration(milliseconds: 16));
    flushed.flush();
    expect(flushed.value?.text, 'xy');

    final disposed = LiveTurnNotifier()..coalescePerVsync = true;
    disposed.start('t2', 'n2');
    disposed.appendText('t2', 'p');
    await tester.pump(const Duration(milliseconds: 16));
    disposed.setUserScrolling(true);
    disposed.appendText('t2', 'q');
    await tester.pump(const Duration(milliseconds: 16));
    disposed.dispose();

    await tester.pump(const Duration(milliseconds: 400));
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
  });

  testWidgets('live turn preserves paced reveal under low-memory interval', (
    tester,
  ) async {
    final notifier = LiveTurnNotifier()
      ..minInterval = const Duration(milliseconds: 33)
      ..shouldPace = () => true;
    addTearDown(notifier.dispose);

    notifier.start('t1', 'n1');
    notifier.appendText('t1', 'one two three four five six seven');
    await tester.pump(const Duration(milliseconds: 16));
    final first = notifier.value!.text;
    expect(first.isNotEmpty, isTrue);
    expect(first.length, lessThan('one two three four five six seven'.length));

    await tester.pump(const Duration(milliseconds: 16));
    expect(notifier.value!.text, first);

    await tester.pump(const Duration(milliseconds: 20));
    await tester.pump(const Duration(milliseconds: 16));
    expect(notifier.value!.text.length, greaterThan(first.length));

    notifier.flush();
    expect(notifier.value!.text, 'one two three four five six seven');
  });

  testWidgets('composer skips store listeners for plain text typing', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);

    final ts = h.controller.threadStore;
    ts.workspaceEntriesRoot = h.controller.workspaceRootPath.trim();
    ts.workspaceEntries = const <(String, bool)>[('alpha.md', false)];
    ts.notify();
    await tester.pump();

    await tester.tap(find.byKey(const Key('composer_input')));
    await tester.pump();

    final ctrl = _composerEditable(tester).controller;
    ctrl.value = const TextEditingValue(
      text: 'plain message without triggers',
      selection: TextSelection.collapsed(offset: 30),
    );
    await tester.pump();
    expect(_composerListenableBuilders(tester).length, 1);

    ctrl.value = const TextEditingValue(
      text: '@file:al',
      selection: TextSelection.collapsed(offset: 8),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(find.byType(ComposerTriggerMenu), findsOneWidget);

    final openBuilders = _composerListenableBuilders(tester);
    expect(openBuilders.length, 2);
    final triggerListenable = openBuilders.first.listenable;

    ctrl.value = const TextEditingValue(
      text: '@file:alp',
      selection: TextSelection.collapsed(offset: 9),
    );
    await tester.pump();
    final updatedBuilders = _composerListenableBuilders(tester);
    expect(updatedBuilders.length, 2);
    expect(
      identical(updatedBuilders.first.listenable, triggerListenable),
      isTrue,
    );

    ts.workspaceEntries = const <(String, bool)>[
      ('alpha.md', false),
      ('alpine_notes.md', false),
    ];
    ts.notify();
    await tester.pump();
    expect(find.textContaining('alpine_notes.md'), findsOneWidget);

    ctrl.value = const TextEditingValue(
      text: 'back to plain text',
      selection: TextSelection.collapsed(offset: 18),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(_composerListenableBuilders(tester).length, 1);
  });

  testWidgets(
    'live turn and inline status elapsed counter obey injected clock',
    (tester) async {
      var fakeNow = DateTime.utc(2020, 1, 1, 12);
      final notifier = LiveTurnNotifier(clock: () => fakeNow);
      addTearDown(notifier.dispose);
      notifier.start('t1', 'n1');
      expect(notifier.value?.runStartedAtMs, fakeNow.millisecondsSinceEpoch);
      fakeNow = fakeNow.add(const Duration(seconds: 3));
      notifier.appendThinking('t1', 'plan');
      expect(
        notifier.value?.thinkingStartedAtMs,
        fakeNow.millisecondsSinceEpoch,
      );

      var shellNow = DateTime.utc(2020, 1, 1, 12);
      final l10n = loadShellCatalogs();
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
        onLocaleSynced: l10n.setLocale,
        onClockFormatSynced: l10n.setClockFormat,
        isDevEnvironment: true,
        clock: () => shellNow,
      );
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      final threadId = ctrl.activeThread!.id;

      gw.emit(RunStartedEvent(threadId: threadId, nodeId: 'live-clock'));
      gw.emit(
        ToolExecutionUpdatedEvent(
          threadId: threadId,
          runId: 'run-clock',
          callId: 'c1',
          toolName: 'shell',
          riskTier: 'tier2_side_effect',
          status: 'running',
          summary: 'cargo check',
          outputText: '',
        ),
      );
      await tester.pump();
      await pumpThemed(tester, InlineLiveRunStatus(controller: ctrl));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('0s'), findsOneWidget);

      shellNow = shellNow.add(const Duration(seconds: 7));
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('7s'), findsOneWidget);
    },
  );
}
