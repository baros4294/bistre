import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/wallet_cap_bump_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_fixtures.dart' show isNavRailVisible;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'reading_primitives_cases.dart';
import 'slash_dispatch_and_fork_test_cases.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
List<String> _texts(ShellHarness s) =>
    s.controller.visibleBranchNodes.map((n) => n.content).toList();
Future<void> _settle(WidgetTester t) => pumpFrames(t, 2);
Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await pumpFrames(t, 2);
  await t.tap(f);
  await pumpFrames(t, 2);
}

const _open = openChatShell;

RecordingStubGateway _multiProviderGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.providers.addAll(<EngineProvider>[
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
    const EngineProvider(
      id: 'prov_unconfigured',
      name: 'Backup Cloud',
      dialect: 'openai',
      baseUrl: 'https://api.example.invalid/v1',
      defaultModel: 'test-unconfigured-model',
      keyHint: '',
      hasApiKey: false,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      createdAtMs: 3,
      updatedAtMs: 3,
    ),
  ]);
  return gw;
}

void main() {
  test('plain text drops Markdown marks and keeps lines, lists, and code', () {
    expect(
      markdownToPlainText(
        '# Plan\n> **Bold** and *soft* with `code`\n- see [docs](https://x.y)\n'
        '```dart\nfinal a_b = 2 * 3;\n```\nsnake_case_name stays, `__init__` too',
      ),
      'Plan\nBold and soft with code\n- see docs\nfinal a_b = 2 * 3;\n'
      'snake_case_name stays, __init__ too',
    );
  });

  testWidgets('exclude context, edit reply, confirm regen, history limit', (
    t,
  ) async {
    final gw = seedTripGateway();
    await _open(t, gw, (s) async {
      final reply = s.controller.visibleBranchNodes.last;
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionExcludeContext)));
      expect(s.controller.isExcluded(reply.id), isTrue);
      expect(find.text(s.t(L10nKey.chatExcludedNote)), findsOne);
      final left = gw.callsTo('setNodeExcluded').single;
      expect((left.args['nodeId'], left.args['excluded']), (reply.id, true));
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionIncludeContext)));
      expect(s.controller.isExcluded(reply.id), isFalse);
      expect(find.text(s.t(L10nKey.chatExcludedNote)), findsNothing);

      final editBtn = iconButtonByLabel(s.t(L10nKey.chatActionEditReply));
      if (editBtn.evaluate().isEmpty) {
        await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      }
      await _tap(t, editBtn);
      await t.enterText(_ed('Porto.'), 'Porto, then Braga.');
      await _tap(t, _btn(s.t(L10nKey.chatActionSaveVersion)));
      expect(gw.callsTo('editReply').single.args['nodeId'], reply.id);
      final shown = s.controller.visibleBranchNodes.last;
      expect(
        (shown.content, shown.usageMeta?.editedFrom, shown.parentId),
        ('Porto, then Braga.', reply.id, reply.parentId),
      );

      await s.controller.saveUiPrefs(
        s.controller.uiPrefs.copyWith(confirmBeforeRegenerating: true),
        quiet: true,
      );
      await _settle(t);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)).last);
      expect(gw.callsTo('regenerateReply'), isEmpty);
      await _tap(
        t,
        iconButtonByLabel(s.t(L10nKey.chatActionRegenerateConfirm)).last,
      );
      expect(gw.callsTo('regenerateReply'), hasLength(1));

      await s.controller.setHistoryMessageLimit(20);
      expect(
        (
          s.controller.historyMessageLimit,
          await gw.getKvMeta(kHistoryLimitKvKey),
        ),
        (20, '20'),
      );
      await s.controller.setHistoryMessageLimit(7);
      expect(await gw.getKvMeta(kHistoryLimitKvKey), '20');
    });
  });

  testWidgets('branch, rewind, clear, and long user message Show more', (
    t,
  ) async {
    final gw = seedTripGateway(twoTurns: true);
    await _open(t, gw, (s) async {
      final src = s.controller.activeThread?.id;
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionBranchNewChat)));
      expect(gw.callsTo('forkThread').single.args['threadId'], src);
      expect(s.controller.activeThread?.id, isNot(src));
      expect(_texts(s), ['Where to?', 'Lisbon.', 'And then?', 'Porto.']);
      expect(s.controller.toastKey, L10nKey.toastBranched);

      await s.controller.clearActiveMessages();
      await _settle(t);
      expect(_texts(s), isEmpty);
      expect(
        (s.controller.activeThread?.title, s.controller.toastKey),
        ('Trip', L10nKey.toastMessagesCleared),
      );
    });

    final long = List<String>.generate(400, (i) => 'line $i').join('\n');
    await _open(t, seedTripGateway(twoTurns: true, secondQ: long), (s) async {
      final more = _btn(s.t(L10nKey.chatActionShowMore));
      expect(more, findsOne);
      expect(find.textContaining('line 399', findRichText: true), findsOne);
      final text = find.textContaining('line 0', findRichText: true);
      final clip = find
          .ancestor(of: text, matching: find.byType(ClipRect))
          .first;
      expect(
        t.getSize(clip).height,
        lessThanOrEqualTo(kCollapsedMessageHeight + 1),
      );
      await _tap(t, more);
      expect(_btn(s.t(L10nKey.chatActionShowLess)), findsOne);
      expect(t.getSize(text).height, greaterThan(kCollapsedMessageHeight * 4));
    });
  });

  testWidgets(
    'ComposerNotice shows primary fix, Switch model, and Copy details on recoverable failures',
    (tester) async {
      final gw = _multiProviderGateway();
      final chat = gw.seedThread(title: 'Recovery', updatedAtMs: 1000);
      gw.seedNode(threadId: chat.id, role: 'user', content: 'Explain WAL');

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        await pumpFrames(tester, 2);

        final expectedFixes = <(String, L10nKey)>[
          ('diag.provider.rate_limited', L10nKey.chatActionRegenerate),
          ('diag.provider.request_failed', L10nKey.chatActionRegenerate),
          ('diag.provider.quota_exhausted', L10nKey.settingsTabProviders),
          ('diag.provider.auth_failed', L10nKey.settingsTabProviders),
          ('diag.provider.reply_refused', L10nKey.settingsTabProviders),
          ('diag.provider.context_overflow', L10nKey.chatFixShorten),
          ('diag.provider.pinned_unavailable', L10nKey.settingsTabProviders),
          ('diag.provider.model_required', L10nKey.settingsTabProviders),
        ];

        for (final (diagKey, primaryKey) in expectedFixes) {
          gw.emit(
            DiagnosticRaisedEvent(
              threadId: chat.id,
              key: diagKey,
              detailCode: 'http_429;retry_after_ms=5000',
            ),
          );
          await pumpFrames(tester, 2);
          expect(find.byType(ComposerNotice), findsOneWidget);
          expect(_btn(s.t(primaryKey)), findsOneWidget);
          expect(_btn(s.t(L10nKey.chatFixSwitchModel)), findsOneWidget);
          expect(_btn(s.t(L10nKey.chatFixCopyDetails)), findsOneWidget);
        }
      });
    },
  );

  testWidgets(
    'inline model switch updates open chat override, clears banner, and regenerates without changing global defaults',
    (tester) async {
      final gw = _multiProviderGateway();
      final chat = gw.seedThread(title: 'Retry', updatedAtMs: 1000);
      final user = gw.seedNode(
        threadId: chat.id,
        role: 'user',
        content: 'Draft a changelog',
      );

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chat.id,
            key: 'diag.provider.rate_limited',
            detailCode: 'http_429;retry_after_ms=30000',
          ),
        );
        await pumpFrames(tester, 2);

        final globalBefore = (
          s.controller.settings.activeProviderId,
          s.controller.settings.activeModelId,
        );
        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 2);
        expect(find.byType(ModelPickerPopover), findsOneWidget);

        await tester.tap(find.text('test-reasoning-model'));
        await pumpFrames(tester, 2);

        expect(find.byType(ModelPickerPopover), findsNothing);
        expect(find.byType(ComposerNotice), findsNothing);
        expect(s.controller.activeThread?.providerIdOverride, 'prov_anthropic');
        expect(
          s.controller.activeThread?.modelIdOverride,
          'test-reasoning-model',
        );
        expect((
          s.controller.settings.activeProviderId,
          s.controller.settings.activeModelId,
        ), globalBefore);
        expect(
          gw.callsTo('regenerateReply').single.args['userNodeId'],
          user.id,
        );
      });
    },
  );

  testWidgets(
    'failed thread model update keeps error banner visible and does not regenerate',
    (tester) async {
      final gw = _multiProviderGateway()
        ..on<EngineThread>(
          'updateThread',
          (_) => throw Exception('diag.storage.write_failed'),
        );
      final chat = gw.seedThread(title: 'FailUpdate', updatedAtMs: 1000);
      gw.seedNode(threadId: chat.id, role: 'user', content: 'Hello');

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chat.id,
            key: 'diag.provider.quota_exhausted',
            detailCode: 'http_402',
          ),
        );
        await pumpFrames(tester, 2);

        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 2);
        await tester.tap(find.text('test-reasoning-model'));
        await pumpFrames(tester, 2);

        expect(find.byType(ComposerNotice), findsOneWidget);
        expect(s.controller.lastDiagnosticKey, 'diag.storage.write_failed');
        expect(gw.callsTo('regenerateReply'), isEmpty);
      });
    },
  );

  testWidgets(
    'picking an unconfigured provider in ModelPickerPopover opens Providers settings without retrying',
    (tester) async {
      final gw = _multiProviderGateway();
      final chat = gw.seedThread(title: 'Unconfigured', updatedAtMs: 1000);
      gw.seedNode(threadId: chat.id, role: 'user', content: 'Hello');

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chat.id,
            key: 'diag.provider.auth_failed',
            detailCode: 'http_401',
          ),
        );
        await pumpFrames(tester, 2);

        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 4);
        expect(find.text('test-unconfigured-model'), findsNothing);
        await tapVisible(
          tester,
          find.byKey(const Key('model_picker_unconfigured_toggle')),
        );
        await tester.pumpAndSettle();
        await tapVisible(
          tester,
          find.byKey(
            const ValueKey('model_picker_unconfigured_prov_unconfigured'),
          ),
        );
        await pumpFrames(tester, 6);

        expect(s.controller.settingsOpen, isTrue);
        expect(s.controller.settingsTab, SettingsTab.providers);
        expect(s.controller.prefs.pendingSettingsProviderId, isNull);
        expect(find.text('Backup Cloud'), findsWidgets);
        expect(gw.callsTo('updateThread'), isEmpty);
        expect(gw.callsTo('regenerateReply'), isEmpty);
      });
    },
  );

  testWidgets(
    'ChatInspectorDrawer and WalletCapBumpBar announce confirmation and invalid amount immediately',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        (bool, String) liveState(Finder f) {
          final n = t.getSemantics(f);
          return (n.getSemanticsData().flagsCollection.isLiveRegion, n.label);
        }

        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = await seedConversation(gw, title: 'Notes');
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: 'New chat',
        );
        addTearDown(() async {
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.bootstrap('memory');
        await ctrl.selectThread(thread.id);
        final l10n = await pumpFresh(
          t,
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: ChatInspectorDrawer(controller: ctrl),
          ),
        );
        final actionsToggle = find.text(
          l10n.t(L10nKey.chatInspectorConversationActions),
        );
        await t.ensureVisible(actionsToggle);
        await t.tap(actionsToggle);
        await t.pumpAndSettle();

        final clearBtn = find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.chatInspectorClearMessages),
        );
        final drawerLive = find.descendant(
          of: find.byType(ChatInspectorDrawer),
          matching: find.byType(BistreLiveStatus),
        );
        expect(liveState(drawerLive), (true, ''));
        await t.ensureVisible(clearBtn);
        await t.tap(clearBtn);
        await t.pump();
        expect(liveState(drawerLive), (
          true,
          l10n.t(L10nKey.chatInspectorClearConfirm),
        ));

        await pumpFresh(
          t,
          Center(
            child: SizedBox(
              width: 480,
              child: WalletCapBumpBar(controller: ctrl, isChatCap: false),
            ),
          ),
        );
        final bumpLive = find.descendant(
          of: find.byType(WalletCapBumpBar),
          matching: find.byType(BistreLiveStatus),
        );
        expect(liveState(bumpLive), (true, ''));
        final input = find.descendant(
          of: find.byKey(const ValueKey<String>('wallet_bump_custom_input')),
          matching: find.byType(EditableText),
        );
        await t.tap(input);
        await t.pump();
        final focusBefore = FocusManager.instance.primaryFocus;
        await t.enterText(input, 'not-a-number');
        await t.tap(find.byKey(const ValueKey<String>('wallet_bump_apply')));
        await t.pump();
        expect(liveState(bumpLive), (
          true,
          l10n.t(L10nKey.settingsBudgetInvalidAmount),
        ));
        expect(FocusManager.instance.primaryFocus, same(focusBefore));
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'ComposerTriggerMenu scrolls long lists and announces highlighted option',
    (tester) async {
      final items = <ComposerTriggerItem>[
        for (var i = 0; i < 14; i++)
          ComposerTriggerItem(
            token: '/cmd$i',
            label: '/cmd$i',
            description: 'Command $i',
            icon: BistreUiIcon.chat,
          ),
      ];
      var selectedIndex = 0;
      late StateSetter rebuild;
      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.bottomCenter,
          child: StatefulBuilder(
            builder: (_, setState) {
              rebuild = setState;
              return ComposerTriggerMenu(
                title: 'Commands',
                items: items,
                selectedIndex: selectedIndex,
                reduceMotionOverride: true,
                onHoverIndex: (_) {},
                onSelect: (_) {},
              );
            },
          ),
        ),
        settle: true,
      );
      final liveFinder = find.descendant(
        of: find.byType(BistreListboxLiveAnnouncement),
        matching: find.byType(BistreLiveStatus),
      );
      expect(
        tester.widget<BistreLiveStatus>(liveFinder).debounce,
        Duration.zero,
      );
      expect(
        tester.widget<BistreLiveStatus>(liveFinder).announcement,
        '/cmd0 Command 0',
      );
      rebuild(() => selectedIndex = 12);
      await tester.pumpAndSettle();
      expect(
        tester.widget<BistreLiveStatus>(liveFinder).announcement,
        '/cmd12 Command 12',
      );
      final pos = tester
          .state<ScrollableState>(
            find.descendant(
              of: find.byType(ComposerTriggerMenu),
              matching: find.byType(Scrollable),
            ),
          )
          .position;
      expect(pos.pixels, greaterThan(0));
      rebuild(() => selectedIndex = 0);
      await tester.pumpAndSettle();
      expect(pos.pixels, 0);
    },
  );

  testWidgets('ChatInspectorDrawer title and section labels expose isHeader', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final gw = seedProjectGateway().$1;
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.bootstrap('/tmp/bistre_inspector_headers');
    final l10n = loadShellCatalogs();
    try {
      await pumpFresh(
        tester,
        ChatInspectorDrawer(controller: ctrl),
        size: const Size(340, 1400),
        settle: true,
      );
      for (final key in <L10nKey>[
        L10nKey.chatInspectorTitle,
        L10nKey.chatInspectorProject,
        L10nKey.chatInspectorOverridePrompt,
        L10nKey.chatInspectorUsageSpendLimit,
      ]) {
        final label = l10n.t(key);
        final finder = find
            .byWidgetPredicate((w) => w is InkText && w.data == label)
            .first;
        await tester.ensureVisible(finder);
        await tester.pump();
        expect(
          tester
              .getSemantics(finder)
              .getSemanticsData()
              .flagsCollection
              .isHeader,
          isTrue,
          reason: 'Missing header: $label',
        );
      }
    } finally {
      handle.dispose();
    }
  });

  testWidgets('empty prompt library renders empty state without tag bar', (
    t,
  ) async {
    await withShell(t, (s) async {
      await t.tap(find.byKey(const Key('composer_prompts_button')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('composer_prompts_popover')), findsOneWidget);
      expect(find.text('No saved prompts yet.'), findsOneWidget);
      expect(find.widgetWithText(InkChip, 'All'), findsNothing);
    });
  });

  testWidgets(
    'inline regenerate-with-model picker sends ephemeral override and keeps thread model',
    (t) async {
      final gw = seedTripGateway();
      gw.providers.add(
        _multiProviderGateway().providers.firstWhere(
          (p) => p.id == 'prov_anthropic',
        ),
      );
      await _open(t, gw, (s) async {
        final user = s.controller.visibleBranchNodes.first;
        final initialReply = s.controller.visibleBranchNodes.last;
        final initialModel = s.controller.activeModelId;
        await s.controller.saveUiPrefs(
          s.controller.uiPrefs.copyWith(confirmBeforeRegenerating: true),
          quiet: true,
        );
        await _settle(t);
        await _tap(
          t,
          iconButtonByLabel(s.t(L10nKey.chatActionRegenerateWithModel)).last,
        );
        expect(find.byType(ModelPickerPopover), findsOneWidget);
        await _tap(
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
        await _tap(t, find.text(s.t(L10nKey.toastRegeneratedPrevious)));
        expect(s.controller.visibleBranchNodes.last.id, initialReply.id);
      });
    },
  );

  testWidgets('context menu and More actions open regenerate model picker', (
    t,
  ) async {
    final gw = seedTripGateway();
    gw.providers.add(
      _multiProviderGateway().providers.firstWhere(
        (p) => p.id == 'prov_anthropic',
      ),
    );
    await _open(t, gw, (s) async {
      await t.tapAt(
        t.getCenter(find.text('Porto.')),
        buttons: kSecondaryMouseButton,
      );
      await _settle(t);
      await _tap(t, find.text(s.t(L10nKey.chatActionRegenerateWithModel)));
      expect(find.byType(ModelPickerPopover), findsOneWidget);
      await t.tapAt(const Offset(4, 4));
      await _settle(t);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionMore)).last);
      final pickerBtns = iconButtonByLabel(
        s.t(L10nKey.chatActionRegenerateWithModel),
      );
      expect(pickerBtns, findsNWidgets(2));
      await _tap(t, pickerBtns.last);
      expect(find.byType(ModelPickerPopover), findsOneWidget);
      await t.tapAt(const Offset(4, 4));
      await _settle(t);
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionRegenerate)).last);
      expect(gw.callsTo('regenerateReply'), hasLength(1));
      expect(gw.callsTo('regenerateReplyGuided'), isEmpty);
    });
  });

  testWidgets(
    'while_scrolling MessageNavRail reveals on focus, pauses 5s cooldown, and hides cleanly on hidden',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await seedConversation(
        gw,
        title: 'Keyboard rail thread',
        messages: 16,
        updatedAtMs: 2000,
        body: (i) =>
            'Turn $i with enough text to fill vertical viewport space.\nSecond line of turn $i.',
      );
      await withShell(t, gw: gw, (s) async {
        Future<void> ms(int d) => t.pump(Duration(milliseconds: d));
        Future<void> setVis(String v) async {
          await s.controller.saveUiPrefs(
            s.controller.uiPrefs.copyWith(messageNavVisibility: v),
            quiet: true,
          );
          await t.pumpAndSettle();
        }

        FocusNode firstRailButtonFocus() => Focus.of(
          t.element(
            find
                .descendant(
                  of: find.byType(MessageNavRail),
                  matching: find.byType(BistreIcon),
                )
                .first,
          ),
        );

        await setVis('while_scrolling');
        expect(isNavRailVisible(t), isFalse);

        // Idle rail reveals on keyboard focus and stays open past 5 s.
        final railFocus = firstRailButtonFocus();
        railFocus.requestFocus();
        await t.pumpAndSettle();
        expect(isNavRailVisible(t), isTrue);
        await ms(6000);
        expect(isNavRailVisible(t), isTrue);
        expect(railFocus.hasFocus, isTrue);

        // Leaving focus hides the idle rail immediately.
        railFocus.unfocus();
        await t.pumpAndSettle();
        expect(isNavRailVisible(t), isFalse);

        // Scroll reveals the rail; focusing pauses the 5 s cooldown until blur.
        await t.drag(find.byType(CustomScrollView), const Offset(0, 240));
        await t.pump();
        await ms(250);
        expect(isNavRailVisible(t), isTrue);

        firstRailButtonFocus().requestFocus();
        await t.pump();
        await ms(6000);
        expect(isNavRailVisible(t), isTrue);

        firstRailButtonFocus().unfocus();
        await ms(4600);
        expect(isNavRailVisible(t), isTrue);
        await ms(800);
        expect(isNavRailVisible(t), isFalse);

        // Switching to hidden while focused re-enables ExcludeFocus and drops focus.
        firstRailButtonFocus().requestFocus();
        await t.pumpAndSettle();
        expect(isNavRailVisible(t), isTrue);
        await setVis('hidden');
        expect(isNavRailVisible(t), isFalse);
        expect(firstRailButtonFocus().hasFocus, isFalse);
      });
    },
  );

  registerSlashDispatchAndForkTests();
  registerReadingPrimitivesTests();
}
