import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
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
    'ContextGaugeRing and ContextBreakdownPanel render pre-send cost when priced',
    (tester) async {
      await pumpFresh(
        tester,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 2000, count: 2),
            ],
            totalSent: 2000,
            limitTokens: 100000,
            estimatedRequestCostMicros: 4200,
          ),
        ),
      );
      expect(find.textContaining(r'$0.0042'), findsOneWidget);

      await pumpFresh(
        tester,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(totalSent: 2000, limitTokens: 100000),
        ),
      );
      expect(find.textContaining(r'$'), findsNothing);

      final l10n = await pumpFresh(
        tester,
        ContextBreakdownPanel(
          breakdown: const EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 1200, count: 2),
              EngineContextCategory(kind: 'draft', tokens: 300),
            ],
            totalSent: 1500,
            limitTokens: 128000,
            estimatedRequestCostMicros: 3500,
          ),
          limitTokens: 128000,
          sessionSpendMicros: 25000,
          uploadedFilesCount: 0,
          onClose: () {},
        ),
      );
      expect(
        find.textContaining(
          l10n.t(L10nKey.chatContextEstRequestCost, {'cost': r'$0.0035'}),
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          l10n.t(L10nKey.chatContextSessionCost, {'cost': r'$0.02'}),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'FolioComposer debounces draft breakdown updates and ignores out-of-order responses',
    (tester) async {
      final firstCompleter = Completer<EngineContextBreakdown>();
      final secondCompleter = Completer<EngineContextBreakdown>();
      final seenDrafts = <String>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineContextBreakdown>('contextBreakdown', (call) {
          final draft = (call.named['draft'] as String?) ?? '';
          if (draft.isEmpty) {
            return const EngineContextBreakdown(
              totalSent: 500,
              limitTokens: 100000,
            );
          }
          seenDrafts.add(draft);
          if (draft == 'first') return firstCompleter.future;
          if (draft == 'second') return secondCompleter.future;
          return const EngineContextBreakdown(
            totalSent: 700,
            limitTokens: 100000,
          );
        });
      await seedConversation(gw, title: 'Draft Cost', messages: 1);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final focus = FocusNode();
      addTearDown(() async {
        focus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_composer_debounce');

      await pumpFresh(
        tester,
        FolioComposer(controller: ctrl, focusNode: focus),
        size: const Size(1280, 800),
        settle: true,
      );
      final input = find.byType(EditableText);
      await tester.enterText(input, 'ignored');
      await tester.pump(const Duration(milliseconds: 100));
      await tester.enterText(input, 'first');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seenDrafts, const <String>['first']);

      await tester.enterText(input, 'second');
      await tester.pump(const Duration(milliseconds: 260));
      expect(seenDrafts, const <String>['first', 'second']);

      secondCompleter.complete(
        const EngineContextBreakdown(
          totalSent: 900,
          limitTokens: 100000,
          estimatedRequestCostMicros: 9000,
        ),
      );
      await pumpFrames(tester);
      firstCompleter.complete(
        const EngineContextBreakdown(
          totalSent: 600,
          limitTokens: 100000,
          estimatedRequestCostMicros: 1000,
        ),
      );
      await pumpFrames(tester);
      expect(ctrl.contextBreakdown.value.totalSent, 900);
      expect(ctrl.contextBreakdown.value.estimatedRequestCostMicros, 9000);
    },
  );
}
