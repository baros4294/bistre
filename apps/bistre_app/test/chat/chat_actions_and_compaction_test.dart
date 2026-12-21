import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/wallet_cap_bump_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/features/studio/chat_inspector_drawer.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_fixtures.dart' show pumpAct;
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
List<String> _texts(ShellHarness s) =>
    s.controller.visibleBranchNodes.map((n) => n.content).toList();
Future<void> _settle(WidgetTester t) => pumpFrames(t, 6);
const _tap = tapVisible;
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

      await s.controller.rewindLastTurn();
      await _settle(t);
      expect(_texts(s), ['Where to?', 'Lisbon.']);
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
        await pumpFrames(tester, 4);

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
          await pumpFrames(tester, 4);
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
        await pumpFrames(tester, 4);

        final globalBefore = (
          s.controller.settings.activeProviderId,
          s.controller.settings.activeModelId,
        );
        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 4);
        expect(find.byType(ModelPickerPopover), findsOneWidget);

        await tester.tap(find.text('test-reasoning-model'));
        await pumpFrames(tester, 6);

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
        await pumpFrames(tester, 4);

        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 4);
        await tester.tap(find.text('test-reasoning-model'));
        await pumpFrames(tester, 6);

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
        await pumpFrames(tester, 4);

        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 4);
        await tester.tap(find.text('test-unconfigured-model'));
        await pumpFrames(tester, 6);

        expect(s.controller.settingsOpen, isTrue);
        expect(s.controller.settingsTab, SettingsTab.providers);
        expect(gw.callsTo('updateThread'), isEmpty);
        expect(gw.callsTo('regenerateReply'), isEmpty);
      });
    },
  );

  testWidgets(
    'Copy details copies secret-redacted diagnostic metadata and is hidden on healed notices',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map<Object?, Object?>)['text']
                ?.toString();
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final gw = _multiProviderGateway();
      final chat = gw.seedThread(title: 'DiagCopy', updatedAtMs: 1000);
      gw.seedNode(threadId: chat.id, role: 'user', content: 'Secret prose');

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chat.id,
            key: 'diag.provider.rate_limited',
            detailCode: 'http_429;retry_after_ms=12000;reason=Bearer sk-secret1234567890abcd rejected',
          ),
        );
        await pumpFrames(tester, 4);

        await tester.tap(_btn(s.t(L10nKey.chatFixCopyDetails)));
        await pumpFrames(tester, 4);

        expect(copied, isNotNull);
        expect(copied, contains('diagnostic=diag.provider.rate_limited'));
        expect(copied, contains('http_429;retry_after_ms=12000'));
        expect(copied, contains('provider_dialect=openai'));
        expect(copied, contains('model='));
        expect(copied, isNot(contains('sk-secret1234567890abcd')));
        expect(copied, isNot(contains('Secret prose')));
        expect(s.controller.toastKey, L10nKey.toastCopied);

        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chat.id,
            key: 'diag.provider.request_healed',
            detailCode: 'heal_drop_tools',
          ),
        );
        await pumpFrames(tester, 4);
        expect(_btn(s.t(L10nKey.chatFixCopyDetails)), findsNothing);
        expect(_btn(s.t(L10nKey.chatFixSwitchModel)), findsNothing);
      });
    },
  );

  testWidgets(
    'ComposerNotice wraps action buttons cleanly on phone 200% text scale and RTL with localized semantics',
    (tester) async {
      for (final (layout, scale, loc) in const [
        (ShellLayout.phone, 2.0, 'en'),
        (ShellLayout.phone, 1.0, 'ar'),
        (ShellLayout.desktop, 1.0, 'vi'),
      ]) {
        final gw = _multiProviderGateway();
        final chat = gw.seedThread(title: 'Responsive', updatedAtMs: 1000);
        gw.seedNode(threadId: chat.id, role: 'user', content: 'Check layout');

        await withShell(
          tester,
          layout: layout,
          scale: scale,
          locale: loc,
          gw: gw,
          (s) async {
            await s.controller.selectThread(chat.id);
            gw.emit(
              DiagnosticRaisedEvent(
                threadId: chat.id,
                key: 'diag.provider.rate_limited',
                detailCode: 'http_429;retry_after_ms=15000',
              ),
            );
            await pumpFrames(tester, 4);

            expect(find.byType(ComposerNotice), findsOneWidget);
            expect(
              find.bySemanticsLabel(
                RegExp(RegExp.escape(s.t(L10nKey.chatFixSwitchModelA11y))),
              ),
              findsOneWidget,
            );
            expect(
              find.bySemanticsLabel(
                RegExp(RegExp.escape(s.t(L10nKey.chatFixCopyDetailsA11y))),
              ),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'interrupted run offers Switch model without Copy details and retries interrupted run on pick',
    (tester) async {
      final gw = _multiProviderGateway();
      final chat = gw.seedThread(title: 'Interrupted', updatedAtMs: 1000);
      final user = gw.seedNode(
        threadId: chat.id,
        role: 'user',
        content: 'Continue draft',
      );
      wireAgentRuns(gw, <EngineAgentRun>[
        makeAgentRun(chat.id, 'failed', err: 'diag.run.interrupted'),
      ]);

      await withShell(tester, gw: gw, (s) async {
        await s.controller.selectThread(chat.id);
        await pumpFrames(tester, 4);

        expect(find.byType(ComposerNotice), findsOneWidget);
        expect(_btn(s.t(L10nKey.chatFixSwitchModel)), findsOneWidget);
        expect(_btn(s.t(L10nKey.chatFixCopyDetails)), findsNothing);

        await tester.tap(_btn(s.t(L10nKey.chatFixSwitchModel)));
        await pumpFrames(tester, 4);
        await tester.tap(find.text('test-reasoning-model'));
        await pumpFrames(tester, 6);

        expect(find.byType(ComposerNotice), findsNothing);
        expect(s.controller.activeThread?.providerIdOverride, 'prov_anthropic');
        expect(
          s.controller.activeThread?.modelIdOverride,
          'test-reasoning-model',
        );
        expect(
          gw.callsTo('regenerateReply').single.args['userNodeId'],
          user.id,
        );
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

  testWidgets(
    'sidebar row overflow popover lists 6 actions, supports keys, Escape focus restore, and delete confirm',
    (t) async {
      final (gw, _) = seedProjectGateway();
      final target = gw.seedThread(
        title: 'WAL Actor Design',
        updatedAtMs: 5000,
      );
      await withShell(t, gw: gw, (s) async {
        await s.controller.saveUiPrefs(
          const UiDisplayPrefs(confirmBeforeDeletingChat: true),
          quiet: true,
        );
        await s.controller.selectThread(target.id);
        await t.pumpAndSettle();
        final row = find.ancestor(
          of: find.descendant(
            of: find.byType(FolioSidebar),
            matching: find.text(target.title),
          ),
          matching: find.byType(ThreadListTile),
        );
        final trigger = find.descendant(
          of: row,
          matching: find.bySemanticsLabel(s.t(L10nKey.shellHeaderChatActions)),
        );
        final triggerFocus = Focus.of(
          t.element(
            find.descendant(of: trigger, matching: find.byType(Center)),
          ),
        )..requestFocus();
        await t.pumpAndSettle();
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.enter));
        final pop = find.byType(BistreAnchoredPopover);
        expect(pop, findsOneWidget);
        expect(
          find.descendant(of: pop, matching: find.byType(ContextMenuRow)),
          findsNWidgets(6),
        );
        final firstFocus = FocusManager.instance.primaryFocus;
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.arrowDown));
        expect(FocusManager.instance.primaryFocus, isNot(firstFocus));
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.arrowUp));
        expect(FocusManager.instance.primaryFocus, firstFocus);
        await tapSettled(t, find.text(s.t(L10nKey.threadDelete)));
        expect(find.text(s.t(L10nKey.threadConfirmDelete)), findsOneWidget);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        expect(pop, findsNothing);
        expect(triggerFocus.hasFocus, isTrue);
        expect(s.controller.threads.any((x) => x.id == target.id), isTrue);
        await tapSettled(t, trigger);
        await tapSettled(t, find.text(s.t(L10nKey.threadDelete)));
        await tapSettled(t, find.text(s.t(L10nKey.threadConfirmDelete)));
        expect(s.controller.threads.any((x) => x.id == target.id), isFalse);
      });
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
}
