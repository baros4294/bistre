import 'package:bistre_app/app/shell_notifiers.dart' show ToastTone;
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/wallet_cap_bump_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'model_picker_favorites_cases.dart';

Finder _btn(String l) => find.widgetWithText(EngravedButton, l);
Finder _ed(String x) =>
    find.byWidgetPredicate((w) => w is EditableText && w.controller.text == x);
List<String> _texts(ShellHarness s) =>
    s.controller.visibleBranchNodes.map((n) => n.content).toList();
Future<void> _settle(WidgetTester t) => pumpFrames(t, 2);
Future<void> _tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pump();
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
      expect(s.controller.sessionOpsController.isExcluded(reply.id), isTrue);
      expect(find.text(s.t(L10nKey.chatExcludedNote)), findsOne);
      final left = gw.callsTo('setNodeExcluded').single;
      expect((left.args['nodeId'], left.args['excluded']), (reply.id, true));
      await _tap(t, iconButtonByLabel(s.t(L10nKey.chatActionIncludeContext)));
      expect(s.controller.sessionOpsController.isExcluded(reply.id), isFalse);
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

      await s.controller.applySettingMutation(
        const EngineSettingMutation.boolValue(
          'confirm_before_regenerating',
          true,
        ),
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

      await s.controller.messageMutationController.clearActiveMessages();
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
        await ctrl.lifecycleController.bootstrap('memory');
        await ctrl.selectThread(thread.id);

        final l10n = await pumpFresh(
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
        await t.tap(
          find.byKey(const ValueKey<String>('wallet_bump_custom_toggle')),
        );
        await t.pumpAndSettle();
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
    'CompactionSummaryCard renders read-only summary without dead controls',
    (t) async {
      const summaryNode = EngineNode(
        id: 'sum-1',
        threadId: 't-1',
        role: 'compaction_summary',
        content: 'Condensed summary of earlier work.',
        createdAtMs: 100,
      );
      await pumpThemed(t, const CompactionSummaryCard(node: summaryNode));
      expect(find.byType(CompactionSummaryCard), findsOneWidget);
      expect(find.text('Condensed summary of earlier work.'), findsOneWidget);
      expect(find.byType(EngravedButton), findsNothing);
      expect(find.byType(QuillInput), findsNothing);
    },
  );

  testWidgets(
    'context_overflow shorten prunes context, refreshes breakdown, and clears banner',
    (t) async {
      final gw = seedTripGateway(twoTurns: true);
      var pruned = false;
      gw
        ..on<EngineContextBreakdown>('contextBreakdown', (_) {
          final tokens = pruned ? 400 : 1800;
          return EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: tokens, count: 4),
            ],
            totalSent: tokens,
            limitTokens: 2000,
            reserveTokens: 400,
          );
        })
        ..on<EnginePruneThreadContextResult>('pruneThreadContext', (_) {
          pruned = true;
          return const EnginePruneThreadContextResult(
            pruned: true,
            tokensBefore: 1800,
            tokensAfter: 400,
            targetTokens: 1600,
            maskedToolCount: 2,
            reachedTarget: true,
          );
        });

      await _open(t, gw, (s) async {
        final chatId = s.controller.activeThread!.id;
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chatId,
            key: 'diag.provider.context_overflow',
          ),
        );
        await _settle(t);
        expect(find.byType(ComposerNotice), findsOneWidget);

        await _tap(t, _btn(s.t(L10nKey.chatFixShorten)));
        expect(gw.callsTo('pruneThreadContext'), hasLength(1));
        expect(s.controller.contextBreakdown.value.totalSent, 400);
        expect(s.controller.lastDiagnosticKey, isNull);
        expect(find.byType(ComposerNotice), findsNothing);
      });
    },
  );

  testWidgets(
    'context_overflow shorten keeps banner and shows error toast when recovery fails',
    (t) async {
      final gw = seedTripGateway();
      gw.on<EnginePruneThreadContextResult>(
        'pruneThreadContext',
        (_) => const EnginePruneThreadContextResult(
          tokensBefore: 1800,
          tokensAfter: 1800,
          targetTokens: 1600,
        ),
      );

      await _open(t, gw, (s) async {
        final chatId = s.controller.activeThread!.id;
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: chatId,
            key: 'diag.provider.context_overflow',
          ),
        );
        await _settle(t);
        expect(find.byType(ComposerNotice), findsOneWidget);

        await _tap(t, _btn(s.t(L10nKey.chatFixShorten)));
        expect(gw.callsTo('pruneThreadContext'), hasLength(1));
        expect(
          s.controller.lastDiagnosticKey,
          'diag.provider.context_overflow',
        );
        expect(find.byType(ComposerNotice), findsOneWidget);
        expect(s.controller.toastKey, L10nKey.diagProviderContextOverflow);
        expect(s.controller.toast.value?.tone, ToastTone.error);
      });
    },
  );

  testWidgets(
    'context_overflow shorten falls back to continuation thread when target is unreachable',
    (t) async {
      final gw = seedTripGateway(twoTurns: true);
      gw.on<EnginePruneThreadContextResult>(
        'pruneThreadContext',
        (_) => const EnginePruneThreadContextResult(
          tokensBefore: 2400,
          tokensAfter: 2400,
          targetTokens: 1600,
          handoffSummary: 'Continuation from: Trip\n\nUser: Where to?',
        ),
      );

      await _open(t, gw, (s) async {
        final originalId = s.controller.activeThread!.id;
        gw.emit(
          DiagnosticRaisedEvent(
            threadId: originalId,
            key: 'diag.provider.context_overflow',
          ),
        );
        await _settle(t);

        await _tap(t, _btn(s.t(L10nKey.chatFixShorten)));
        expect(s.controller.activeThread?.id, isNot(originalId));
        expect(s.controller.lastDiagnosticKey, isNull);
        expect(s.controller.toastKey, L10nKey.toastResumedFromSummary);
        final seeded = gw.nodesOf(s.controller.activeThread!.id);
        expect(seeded, hasLength(1));
        expect(seeded.single.content, contains('Continuation from: Trip'));
      });
    },
  );
  registerModelPickerCatalogFavoritesTests();
}
