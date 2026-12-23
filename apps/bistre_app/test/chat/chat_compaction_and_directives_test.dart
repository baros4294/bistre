import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'slash_dispatch_and_fork_test_cases.dart';

Finder _composerEditable() => find.descendant(
  of: find.byKey(const Key('composer_input')),
  matching: find.byType(EditableText),
);

TextEditingController _composerController(WidgetTester t) =>
    t.widget<EditableText>(_composerEditable()).controller;

(bool, String) _liveState(WidgetTester t, Finder finder) {
  final node = t.getSemantics(finder);
  return (node.getSemanticsData().flagsCollection.isLiveRegion, node.label);
}

Future<FolioController> _makeController({RecordingStubGateway? gateway}) async {
  final gw = gateway ?? RecordingStubGateway(seedConnectedOpenAi: true);
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
  await ctrl.bootstrap('memory');
  return ctrl;
}

const MediaQueryData _composerBaseMedia = MediaQueryData(
  size: Size(1000, 800),
  padding: EdgeInsets.only(top: 24, bottom: 16),
);

MediaQueryData _unrelatedMedia(MediaQueryData base) => base.copyWith(
  platformBrightness: Brightness.dark,
  highContrast: true,
  invertColors: true,
);

Widget _composerMqHost(
  MediaQueryData data,
  BistreLocalizationController l10n,
  Widget child,
) => MediaQuery(
  data: data,
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: BistreLocalizations(
      controller: l10n,
      child: BistreTheme(data: BistreThemeData.warmSepia, child: child),
    ),
  ),
);

List<Widget> _trackRebuilds() {
  final rebuilt = <Widget>[];
  final prev = debugOnRebuildDirtyWidget;
  debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
    rebuilt.add(e.widget);
    prev?.call(e, builtOnce);
  };
  addTearDown(() => debugOnRebuildDirtyWidget = prev);
  return rebuilt;
}

Future<FolioController> _bootTestController(
  BistreLocalizationController l10n,
) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    isDevEnvironment: true,
  );
  await ctrl.bootstrap('memory');
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
  return ctrl;
}

void main() {
  testWidgets('/goal, /btw, /summarize, goal-check note, and Turn details', (
    t,
  ) async {
    final gw = seedTripGateway(
      meta: const {'request_id': 'req-1', 'model_id': 'm'},
      raw: const {'req-1': kSampleRawExchange},
    );
    await openChatShell(t, gw, (s) async {
      await sendComposerText(t, '/goal Plan three days in Porto');
      expect(
        gw.callsTo('setThreadGoal').single.args['objective'],
        'Plan three days in Porto',
      );
      expect(gw.callsTo('sendAndStreamReply'), isEmpty);
      expect(
        find.text(
          s.t(L10nKey.composerGoalOpen, {'goal': 'Plan three days in Porto'}),
        ),
        findsOne,
      );
      await tapVisible(t, iconButtonByLabel(s.t(L10nKey.composerGoalClear)));
      expect(
        (
          s.controller.threadGoal,
          gw.callsTo('setThreadGoal').last.args['objective'],
        ),
        (null, ''),
      );
      final before = s.controller.visibleBranchNodes.length;
      await sendComposerText(t, '/btw how far is Braga?');
      expect(
        gw.callsTo('askSideQuestion').single.args['question'],
        'how far is Braga?',
      );
      expect(find.text(s.t(L10nKey.composerSideTitle)), findsOne);
      expect(
        find.textContaining('About 300 km.', findRichText: true),
        findsWidgets,
      );
      expect(s.controller.visibleBranchNodes.length, before);
      expect(gw.callsTo('sendAndStreamReply'), isEmpty);
      final dismiss = find.descendant(
        of: find.byType(ComposerAsides),
        matching: iconButtonByLabel(s.t(L10nKey.shellDismiss)),
      );
      await tapVisible(t, dismiss);
      expect(find.text(s.t(L10nKey.composerSideTitle)), findsNothing);
      await tapVisible(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await tapVisible(t, iconButtonByLabel(s.t(L10nKey.chatTurnDetails)));
      for (final k in const [
        L10nKey.chatTurnRawRequest,
        L10nKey.chatTurnRawResponse,
        L10nKey.chatTurnRawTruncated,
      ]) {
        expect(find.text(s.t(k)), findsOne);
      }
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpFrames(t, 6);
      final src = s.controller.activeThread!.id;
      await sendComposerText(t, '/summarize');
      expect(gw.callsTo('summarizeIntoNewChat').single.arg(0), src);
      expect(s.controller.activeThread!.id, isNot(src));
      expect(s.controller.visibleBranchNodes.single.role, 'compaction_summary');
    });

    final gw2 = seedTripGateway(
      meta: const {'request_id': 'req-gone', 'model_id': 'm'},
    );
    final gTh = gw2.seedThread(title: 'Goal', updatedAtMs: 3000);
    final ask = gw2.seedNode(threadId: gTh.id, role: 'user', content: 'Port');
    final rep = gw2.seedNode(
      threadId: gTh.id,
      parentId: ask.id,
      role: 'assistant',
      content: 'Ported.',
    );
    gw2.seedNode(
      threadId: gTh.id,
      parentId: rep.id,
      role: 'user',
      content: 'Check your work against the goal.',
      meta: const {'goal_check': true},
    );
    await openChatShell(t, gw2, threadId: gTh.id, (s) async {
      expect(find.text(s.t(L10nKey.chatGoalCheckNote)), findsOne);
      expect(find.text('Check your work against the goal.'), findsNothing);
      await s.controller.selectThread(gw2.threads.first.id);
      await pumpFrames(t, 6);
      await tapVisible(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await tapVisible(t, iconButtonByLabel(s.t(L10nKey.chatTurnDetails)));
      expect(find.text(s.t(L10nKey.chatTurnRawGone)), findsOne);
      expect(find.text(s.t(L10nKey.chatTurnRawRequest)), findsNothing);
    });
  });

  testWidgets('compaction summary edit/cancel and /compact instructions', (
    t,
  ) async {
    Finder btn(String l) => find.widgetWithText(EngravedButton, l);
    Finder field() {
      final ed = find.byWidgetPredicate(
        (w) =>
            w is EditableText &&
            w.controller.text == 'They chose the strict parser.',
      );
      final c = t.widget<EditableText>(ed).controller;
      return find.byWidgetPredicate(
        (w) => w is EditableText && w.controller == c,
      );
    }

    for (final cfg in const [
      (ShellLayout.desktop, 1.0, 'en'),
      (ShellLayout.phone, 2.0, 'en'),
      (ShellLayout.phone, 1.0, 'ar'),
      (ShellLayout.desktop, 2.0, 'ar'),
    ]) {
      final (gw, cid, sid) = await seedCondensedGateway();
      await openChatShell(
        t,
        gw,
        layout: cfg.$1,
        scale: cfg.$2,
        locale: cfg.$3,
        threadId: cid,
        (s) async {
          expect(find.text('They chose the strict parser.'), findsOne);
          await tapVisible(t, btn(s.t(L10nKey.chatActionEdit)));
          final f = field();
          await t.enterText(f, '   ');
          await t.pump();
          final save = btn(s.t(L10nKey.threadSave));
          expect(t.widget<EngravedButton>(save).onPressed, isNull);
          await t.enterText(f, 'Strict parser; tests first.');
          await t.pump();
          await tapVisible(t, save);
          final saved = gw.callsTo('rewriteCompactionSummary').single;
          expect(
            (saved.args['nodeId'], saved.args['content']),
            (sid, 'Strict parser; tests first.'),
          );
          expect(find.text('Strict parser; tests first.'), findsOne);
          expect(save, findsNothing);
          expect(t.takeException(), isNull);
        },
      );
    }

    final (gw, cid, _) = await seedCondensedGateway();
    await openChatShell(t, gw, layout: ShellLayout.desktop, threadId: cid, (
      s,
    ) async {
      await tapVisible(t, btn(s.t(L10nKey.chatActionEdit)));
      await t.enterText(field(), 'Thrown away');
      await tapVisible(t, btn(s.t(L10nKey.threadCancel)));
      expect(find.text('They chose the strict parser.'), findsOne);
      expect(gw.callsTo('rewriteCompactionSummary'), isEmpty);

      await sendComposerText(t, '/compact keep the parser decision');
      expect(
        gw.callsTo('compactThread').last.args['instructions'],
        'keep the parser decision',
      );
      expect(gw.callsTo('sendAndStreamReply'), isEmpty);
      expect(
        t.widget<EditableText>(find.byType(EditableText).last).controller.text,
        isEmpty,
      );
    });
  });

  testWidgets(
    'side answer card caps height safely on landscape phones with soft keyboard',
    (t) async {
      final gw = seedTripGateway()
        ..on<String>(
          'askSideQuestion',
          (_) => List<String>.filled(
            40,
            'Detailed side-answer paragraph line for small landscape viewport.',
          ).join('\n\n'),
        );
      await openChatShell(t, gw, (s) async {
        if (s.controller.sidebarOpen) s.controller.toggleSidebar();
        t.view.physicalSize = const Size(844, 390);
        t.view.viewInsets = const FakeViewPadding(bottom: 180);
        addTearDown(t.view.resetViewInsets);
        await t.pumpAndSettle();
        await sendComposerText(t, '/btw summarize this');
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(find.byType(ComposerAsides), findsOneWidget);
        expect(
          t.getSize(find.byType(ComposerAsides)).height,
          lessThanOrEqualTo((390.0 - 180.0) * 0.38 + 4.0),
        );

        for (final (size, insetBottom) in const [
          (Size(844, 390), 200.0),
          (Size(640, 360), 240.0),
        ]) {
          await pumpFresh(
            t,
            MediaQuery(
              data: MediaQueryData(
                size: size,
                viewInsets: EdgeInsets.only(bottom: insetBottom),
              ),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ComposerAsides(controller: s.controller),
              ),
            ),
            size: size,
            withOverlay: false,
            settle: true,
          );
          expect(t.takeException(), isNull);
          expect(
            t.getSize(find.byType(ComposerAsides)).height,
            lessThanOrEqualTo((size.height - insetBottom) * 0.38 + 4.0),
          );
        }
      });
    },
  );

  testWidgets('/ slash menu filters prompts and keeps /plan ranked first', (
    t,
  ) async {
    await withShell(t, (s) async {
      for (final p in const <EnginePromptTemplate>[
        EnginePromptTemplate(
          title: 'Plan Review',
          body: 'Review this architecture plan carefully.',
          tags: <String>['planning'],
        ),
        EnginePromptTemplate(
          title: 'Bug Triage',
          body: 'Find root cause for intermittent timeout.',
          tags: <String>['debug'],
        ),
      ]) {
        await s.controller.savePromptTemplate(p, showSavedToast: false);
      }
      await t.tap(_composerEditable());
      await t.enterText(_composerEditable(), '/plan');
      await t.pumpAndSettle();
      final menu = t.widget<ComposerTriggerMenu>(
        find.byType(ComposerTriggerMenu),
      );
      expect(menu.items.first.token, '/plan');
      expect(menu.items.any((i) => i.label == 'Plan Review'), isTrue);

      await t.enterText(_composerEditable(), '/debug');
      await t.pumpAndSettle();
      expect(find.text('Bug Triage'), findsOneWidget);

      await t.enterText(_composerEditable(), '/timeout');
      await t.pumpAndSettle();
      await t.tap(find.text('Bug Triage'));
      await t.pumpAndSettle();
      expect(
        _composerController(t).text,
        'Find root cause for intermittent timeout.',
      );
      final triage = s.controller.userPromptTemplates.firstWhere(
        (p) => p.title == 'Bug Triage',
      );
      expect(triage.usageCount, 1);
      await t.pump(const Duration(milliseconds: 500));
      expect(s.gateway.calls.any((c) => c.method == 'saveDraft'), isTrue);
    });
  });

  testWidgets('ModelPickerPopover ignores unrelated MediaQuery changes', (
    tester,
  ) async {
    final l10n = loadShellCatalogs();
    final ctrl = await _bootTestController(l10n);
    final link = LayerLink();
    final child = Overlay(
      initialEntries: [
        OverlayEntry(
          builder: (_) => Stack(
            children: [
              CompositedTransformTarget(
                link: link,
                child: const SizedBox(width: 240, height: 40),
              ),
              ModelPickerPopover(
                controller: ctrl,
                link: link,
                onDismiss: () {},
              ),
            ],
          ),
        ),
      ],
    );

    await tester.pumpWidget(_composerMqHost(_composerBaseMedia, l10n, child));
    await tester.pumpAndSettle();

    final rebuilt = _trackRebuilds();
    await tester.pumpWidget(
      _composerMqHost(_unrelatedMedia(_composerBaseMedia), l10n, child),
    );
    expect(rebuilt.whereType<ModelPickerPopover>(), isEmpty);

    rebuilt.clear();
    await tester.pumpWidget(
      _composerMqHost(
        _composerBaseMedia.copyWith(size: const Size(900, 640)),
        l10n,
        child,
      ),
    );
    expect(rebuilt.whereType<ModelPickerPopover>(), isNotEmpty);
  });

  testWidgets('ComposerTriggerMenu ignores unrelated MediaQuery changes', (
    tester,
  ) async {
    final l10n = loadShellCatalogs();
    final child = ComposerTriggerMenu(
      title: 'Commands',
      items: const [
        ComposerTriggerItem(
          token: '/goal',
          label: '/goal',
          description: 'Set a thread goal',
          icon: BistreUiIcon.think,
        ),
      ],
      selectedIndex: 0,
      onSelect: (_) {},
      onHoverIndex: (_) {},
      reduceMotionOverride: true,
    );

    await tester.pumpWidget(_composerMqHost(_composerBaseMedia, l10n, child));
    await tester.pumpAndSettle();

    final rebuilt = _trackRebuilds();
    await tester.pumpWidget(
      _composerMqHost(_unrelatedMedia(_composerBaseMedia), l10n, child),
    );
    expect(rebuilt.whereType<ComposerTriggerMenu>(), isEmpty);

    rebuilt.clear();
    await tester.pumpWidget(
      _composerMqHost(
        _composerBaseMedia.copyWith(
          viewInsets: const EdgeInsets.only(bottom: 200),
        ),
        l10n,
        child,
      ),
    );
    expect(rebuilt.whereType<ComposerTriggerMenu>(), isNotEmpty);
  });

  testWidgets(
    'ComposerAsides side answer ignores unrelated MediaQuery changes and reacts to textScaler',
    (tester) async {
      final l10n = loadShellCatalogs();
      final ctrl = await _bootTestController(l10n);
      ctrl.session.chatState
        ..sideQuestion = 'Why keep WAL synchronous = FULL?'
        ..sideAnswer = 'Prevents frame loss on abrupt power loss.';

      final child = Align(
        alignment: Alignment.bottomCenter,
        child: ComposerAsides(controller: ctrl),
      );

      await tester.pumpWidget(_composerMqHost(_composerBaseMedia, l10n, child));
      await tester.pumpAndSettle();

      final rebuilt = _trackRebuilds();
      await tester.pumpWidget(
        _composerMqHost(_unrelatedMedia(_composerBaseMedia), l10n, child),
      );
      expect(
        rebuilt.where((w) => w.runtimeType.toString() == '_SideAnswerCard'),
        isEmpty,
      );

      rebuilt.clear();
      await tester.pumpWidget(
        _composerMqHost(
          _composerBaseMedia.copyWith(textScaler: const TextScaler.linear(1.5)),
          l10n,
          child,
        ),
      );
      expect(
        rebuilt.where((w) => w.runtimeType.toString() == '_SideAnswerCard'),
        isNotEmpty,
      );
    },
  );

  testWidgets(
    'VerticalFuzzyPicker exposes debounced live status on zero matches without moving focus',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        final l10n = await pumpFresh(
          t,
          Center(
            child: SizedBox(
              width: 320,
              child: VerticalFuzzyPicker<String>(
                items: const <String>['Alpha', 'Beta'],
                labelOf: (s) => s,
                searchFieldsOf: (s) => <String>[s],
                isSelected: (_) => false,
                onSelected: (_) {},
                searchPlaceholder: 'Filter items',
              ),
            ),
          ),
        );
        final input = find.descendant(
          of: find.byType(VerticalFuzzyPicker<String>),
          matching: find.byType(EditableText),
        );
        await t.tap(input);
        await t.pump();
        final focusBefore = FocusManager.instance.primaryFocus;
        await t.enterText(input, 'zzzz_no_match');
        await t.pump();
        await t.pump(BistreLiveStatus.defaultDebounce);

        final live = find.descendant(
          of: find.byType(VerticalFuzzyPicker<String>),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, live), (true, l10n.t(L10nKey.commonNoMatches)));
        expect(FocusManager.instance.primaryFocus, same(focusBefore));
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'ModelPickerPopover exposes debounced live status for disconnected and zero-match queries',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        Widget host(FolioController ctrl) {
          final link = LayerLink();
          return Stack(
            children: [
              CompositedTransformTarget(
                link: link,
                child: const SizedBox(width: 40, height: 24),
              ),
              ModelPickerPopover(
                controller: ctrl,
                link: link,
                onDismiss: () {},
              ),
            ],
          );
        }

        final disconnectedGw = RecordingStubGateway()
          ..on<List<EngineProvider>>(
            'listProviders',
            (_) => const <EngineProvider>[],
          );
        final disconnected = await _makeController(gateway: disconnectedGw);
        final l10n = await pumpFresh(t, host(disconnected));
        final live = find.descendant(
          of: find.byType(ModelPickerPopover),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, live), (
          true,
          l10n.t(L10nKey.providerStatusNotConnected),
        ));

        final connectedGw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<List<EngineProviderModel>>(
            'fetchProviderModels',
            (_) => const <EngineProviderModel>[
              EngineProviderModel(id: kTestChatModel, displayName: 'Chat 1'),
              EngineProviderModel(id: kTestMiniModel, displayName: 'Mini 1'),
              EngineProviderModel(
                id: kTestReasoningModel,
                displayName: 'Reason 1',
              ),
              EngineProviderModel(id: kTestProModel, displayName: 'Pro 1'),
              EngineProviderModel(id: kTestLocalModel, displayName: 'Local 1'),
            ],
          );
        final connected = await _makeController(gateway: connectedGw);
        await connected.fetchModelsForProvider('openai');
        await pumpFresh(t, host(connected));
        final searchInput = find.descendant(
          of: find.byType(ModelPickerPopover),
          matching: find.byType(EditableText),
        );
        await t.tap(searchInput);
        await t.pump();
        final focusBefore = FocusManager.instance.primaryFocus;
        await t.enterText(searchInput, 'zzz1');
        await t.pump();
        final firstMsg = l10n.t(L10nKey.chatModelNoMatches, <String, Object?>{
          'query': 'zzz1',
        });
        expect(_liveState(t, live), (true, firstMsg));
        await t.enterText(searchInput, 'zzz2');
        await t.pump(const Duration(milliseconds: 150));
        expect(_liveState(t, live), (true, firstMsg));
        await t.pump(BistreLiveStatus.defaultDebounce);
        expect(_liveState(t, live), (
          true,
          l10n.t(L10nKey.chatModelNoMatches, <String, Object?>{
            'query': 'zzz2',
          }),
        ));
        expect(FocusManager.instance.primaryFocus, same(focusBefore));
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'SidebarEmptyListState and SidebarBulkActionBar expose live regions immediately',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        final l10n = await pumpFresh(
          t,
          const SidebarEmptyListState(
            icon: BistreUiIcon.pin,
            emptyText: 'No pinned chats yet',
          ),
        );
        expect(
          _liveState(
            t,
            find.descendant(
              of: find.byType(SidebarEmptyListState),
              matching: find.byType(BistreLiveStatus),
            ),
          ),
          (true, 'No pinned chats yet'),
        );

        var count = 1;
        var confirming = false;
        late StateSetter setHostState;
        await pumpFresh(
          t,
          StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return Center(
                child: SizedBox(
                  width: 320,
                  child: SidebarBulkActionBar(
                    selectedCount: count,
                    allVisibleSelected: false,
                    allSelectedPinned: false,
                    isConfirmingDelete: confirming,
                    hasVisibleThreads: true,
                    onToggleSelectAll: () {},
                    onMove: () {},
                    onTogglePin: () {},
                    onDelete: () => setState(() => confirming = true),
                    onCancel: () {},
                  ),
                ),
              );
            },
          ),
        );

        String countLabel(int n) => l10n.t(
          L10nKey.sidebarBulkSelectedCount,
          <String, Object?>{'count': n},
        );
        final barLive = find.descendant(
          of: find.byType(SidebarBulkActionBar),
          matching: find.byType(BistreLiveStatus),
        );
        expect(_liveState(t, barLive.first), (true, countLabel(1)));
        expect(_liveState(t, barLive.last), (true, ''));

        setHostState(() => count = 2);
        await t.pump();
        expect(_liveState(t, barLive.first), (true, countLabel(2)));

        await t.tap(find.text(l10n.t(L10nKey.sidebarBulkDelete)));
        await t.pump();
        expect(_liveState(t, barLive.last), (
          true,
          l10n.t(L10nKey.threadConfirmDelete),
        ));
      } finally {
        sem.dispose();
      }
    },
  );

  RecordingStubGateway seedMultiProviderTripGateway() {
    final gw = seedTripGateway();
    gw.providers.add(
      const EngineProvider(
        id: 'prov_anthropic',
        name: 'Anthropic',
        dialect: 'anthropic',
        baseUrl: 'https://api.anthropic.com',
        defaultModel: 'test-reasoning-model',
        keyHint: '••••8a1f',
        hasApiKey: true,
        isEnabled: true,
        isBuiltin: true,
        useServerStateCache: false,
        iconSlug: 'anthropic',
        createdAtMs: 2,
        updatedAtMs: 2,
      ),
    );
    return gw;
  }

  testWidgets(
    'inline regenerate-with-model picker sends ephemeral override and keeps thread model',
    (t) async {
      final gw = seedMultiProviderTripGateway();
      await openChatShell(t, gw, (s) async {
        final user = s.controller.visibleBranchNodes.first;
        final initialReply = s.controller.visibleBranchNodes.last;
        final initialModel = s.controller.activeModelId;
        await s.controller.saveUiPrefs(
          s.controller.uiPrefs.copyWith(confirmBeforeRegenerating: true),
          quiet: true,
        );
        await pumpFrames(t, 2);
        await tapVisible(
          t,
          iconButtonByLabel(s.t(L10nKey.chatActionRegenerateWithModel)).last,
        );
        expect(find.byType(ModelPickerPopover), findsOneWidget);
        await tapVisible(
          t,
          find.descendant(
            of: find.byType(ModelPickerPopover),
            matching: find.text('test-reasoning-model'),
          ),
        );
        final guided = gw.callsTo('regenerateReplyGuided').single;
        expect(
          (
            guided.args['userNodeId'],
            guided.args['guidance'],
            guided.args['providerId'],
            guided.args['modelId'],
          ),
          (user.id, '', 'prov_anthropic', 'test-reasoning-model'),
        );
        expect(
          (
            gw.callsTo('regenerateReply').length,
            gw.callsTo('updateThread').length,
            s.controller.activeModelId,
          ),
          (0, 0, initialModel),
        );
        await tapVisible(t, find.text(s.t(L10nKey.toastRegeneratedPrevious)));
        expect(s.controller.visibleBranchNodes.last.id, initialReply.id);
      });
    },
  );

  testWidgets('context menu and More actions open regenerate model picker', (
    t,
  ) async {
    final gw = seedMultiProviderTripGateway();
    await openChatShell(t, gw, (s) async {
      await t.tapAt(
        t.getCenter(find.text('Porto.')),
        buttons: kSecondaryMouseButton,
      );
      await pumpFrames(t, 2);
      await tapVisible(
        t,
        find.text(s.t(L10nKey.chatActionRegenerateWithModel)),
      );
      expect(find.byType(ModelPickerPopover), findsOneWidget);
      await t.tapAt(const Offset(4, 4));
      await pumpFrames(t, 2);
      await tapVisible(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      final pickerBtns = iconButtonByLabel(
        s.t(L10nKey.chatActionRegenerateWithModel),
      );
      expect(pickerBtns, findsNWidgets(2));
      await tapVisible(t, pickerBtns.last);
      expect(find.byType(ModelPickerPopover), findsOneWidget);
      await t.tapAt(const Offset(4, 4));
      await pumpFrames(t, 2);
      await tapVisible(
        t,
        iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)).last,
      );
      expect(gw.callsTo('regenerateReply'), hasLength(1));
      expect(gw.callsTo('regenerateReplyGuided'), isEmpty);
    });
  });

  registerSlashDispatchAndForkTests();
}
