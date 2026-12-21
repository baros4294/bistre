import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/features/chat/composer/prompt_template_variables.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _composerEditable() => find.descendant(
  of: find.byKey(const Key('composer_input')),
  matching: find.byType(EditableText),
);

TextEditingController _composerController(WidgetTester t) =>
    t.widget<EditableText>(_composerEditable()).controller;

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

  test('extractPromptVariables and renderPromptTemplate handle defaults', () {
    const body =
        'Explain {{topic}} to {{audience|general readers}} about {{ topic }}.';
    final vars = extractPromptVariables(body);
    expect(vars.map((v) => v.name).toList(), <String>['topic', 'audience']);
    expect(vars[0].defaultValue, isEmpty);
    expect(vars[1].defaultValue, 'general readers');
    expect(
      renderPromptTemplate(body, const <String, String>{'topic': 'SQLite'}),
      'Explain SQLite to general readers about SQLite.',
    );
    expect(
      renderPromptTemplate(body, const <String, String>{
        'topic': 'WAL',
        'audience': 'engineers',
      }),
      'Explain WAL to engineers about WAL.',
    );
    expect(extractPromptVariables('Plain prompt without vars'), isEmpty);
    const sample = EnginePromptTemplate(
      id: 'p1',
      title: 'Architecture Review',
      body: 'Audit lock contention and tail latency',
      tags: <String>['rust', 'perf'],
    );
    expect(promptMatchesQuery(sample, ''), isTrue);
    expect(promptMatchesQuery(sample, 'arch'), isTrue);
    expect(promptMatchesQuery(sample, 'rust'), isTrue);
    expect(promptMatchesQuery(sample, 'latency'), isTrue);
    expect(promptMatchesQuery(sample, 'python'), isFalse);
  });

  testWidgets('/ slash menu filters prompts and keeps /plan ranked first', (
    t,
  ) async {
    await withShell(t, (s) async {
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Plan Review',
          body: 'Review this architecture plan carefully.',
          tags: <String>['planning'],
        ),
        showSavedToast: false,
      );
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Bug Triage',
          body: 'Find root cause for intermittent timeout.',
          tags: <String>['debug'],
        ),
        showSavedToast: false,
      );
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

  testWidgets('variable fill dialog previews, substitutes, and honors IME', (
    t,
  ) async {
    await withShell(t, (s) async {
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Explain Topic',
          body: 'Explain {{topic}} for {{audience|beginners}} clearly.',
          tags: <String>['learn'],
        ),
        showSavedToast: false,
      );
      await t.tap(_composerEditable());
      await t.enterText(_composerEditable(), '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();
      expect(
        find.byKey(const Key('prompt_variable_fill_dialog')),
        findsOneWidget,
      );
      expect(find.text('Explain  for beginners clearly.'), findsOneWidget);

      final topicField = find.descendant(
        of: find.byKey(const Key('prompt_var_input_topic')),
        matching: find.byType(EditableText),
      );
      await t.enterText(topicField, 'B-trees');
      await t.pump();
      expect(
        find.text('Explain B-trees for beginners clearly.'),
        findsOneWidget,
      );

      final composerCtrl = _composerController(t);
      composerCtrl.value = const TextEditingValue(
        text: '/explain',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 0, end: 8),
      );
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();
      expect(composerCtrl.text, '/explain');

      composerCtrl.value = const TextEditingValue(
        text: '/ex',
        selection: TextSelection.collapsed(offset: 3),
      );
      await t.enterText(_composerEditable(), '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();
      await t.enterText(topicField, 'B-trees');
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();
      expect(
        _composerController(t).text,
        'Explain B-trees for beginners clearly.',
      );
    });
  });

  testWidgets('quick-picker saves draft, filters tags, and syncs presets', (
    t,
  ) async {
    await withShell(t, (s) async {
      await t.tap(_composerEditable());
      await t.enterText(_composerEditable(), 'Summarize {{doc}} in 3 bullets');
      await t.pump();
      await t.tap(find.byKey(const Key('composer_prompts_button')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('composer_prompts_popover')), findsOneWidget);
      await t.tap(find.byKey(const Key('composer_prompts_save_draft_btn')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('prompt_editor_dialog')), findsOneWidget);

      final titleInput = find.descendant(
        of: find.byKey(const Key('prompt_editor_title_input')),
        matching: find.byType(EditableText),
      );
      final tagsInput = find.descendant(
        of: find.byKey(const Key('prompt_editor_tags_input')),
        matching: find.byType(EditableText),
      );
      await t.enterText(titleInput, 'Three Bullets');
      await t.enterText(tagsInput, 'summary, quick');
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
      final savedPreset = s.controller.promptPresets.firstWhere(
        (p) => p.name == 'Strict Reviewer',
      );
      expect(savedPreset.text, 'Strict Reviewer\nBe concise and direct.');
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
      await s.controller.deletePromptPreset(savedPreset);
      await t.pumpAndSettle();
      expect(
        s.controller.promptPresets.any((p) => p.name == 'Strict Reviewer'),
        isFalse,
      );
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
}
