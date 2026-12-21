import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/memory_skills_settings_view.dart';
import 'package:bistre_app/features/settings/agent/schedule_words.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
import 'package:bistre_app/features/settings/shell/android_setup_modals.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _k(String key) => find.byKey(ValueKey<String>(key));
Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _btn(String label) => find.widgetWithText(EngravedButton, label);
Finder _q(String label) =>
    find.byWidgetPredicate((w) => w is QuillInput && w.semanticsLabel == label);
Future<void> _type(WidgetTester t, Finder f, String v) =>
    t.enterText(_in(f, find.byType(EditableText)), v);

void main() {
  test('schedules read as words and engine metrics pluralize singulars', () {
    final l = loadShellCatalogs();
    String w(String s) => scheduleInWords(l, s);
    for (final (g, want) in [
      (w('every 30m'), l.t(L10nKey.automationsEveryMinutes, {'count': 30})),
      (w('0 9 * * *'), l.t(L10nKey.automationsDailyAt, {'time': '09:00'})),
      (w('*/15 * * * *'), l.t(L10nKey.automationsEveryMinutes, {'count': 15})),
      (w('0 9 * * 1'), '0 9 * * 1'),
      (scheduleStatusInWords(l, 'idle'), null),
      (
        scheduleStatusInWords(l, 'diag.provider.auth_failed'),
        l.t(L10nKey.automationsLastFailed),
      ),
    ]) {
      expect(g, want);
    }
    final m = l.t(L10nKey.settingsEngineMetrics, {
      'version': '2.5.0',
      'schema': 15,
      'threads': 1,
      'nodes': 1,
      'runs': 0,
    });
    expect(
      m,
      allOf(
        contains('1 chat'),
        isNot(contains('1 chats')),
        contains('1 message'),
        isNot(contains('1 messages')),
      ),
    );
  });

  testWidgets('Agent tools, MCP switch, and web search on desktop', (t) async {
    await withShell(t, (s) async {
      final c = s.controller;
      Finder f(L10nKey k) => find.text(s.t(k));
      await c.addMcpServer(kStdioLocalFilesMcp);
      await openSettingsTab(t, c, SettingsTab.agent);
      expect(
        find.text(s.t(L10nKey.settingsAgentToolReadFile), skipOffstage: false),
        findsOneWidget,
      );
      expect(find.text('read_file', skipOffstage: false), findsNothing);
      final rRow = _k('tool_perm_row_read_file');
      await t.ensureVisible(rRow);
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        _in(rRow, find.byType(BistreSegmentedControl<String>)),
        findsOneWidget,
      );
      expect(isControlStacked(t, rRow), isFalse);
      await scrollSettingsTo(t, f(L10nKey.settingsAgentMcpDiscover));
      expect(f(L10nKey.settingsAgentMcpDiscover), findsOneWidget);
      expect(f(L10nKey.providerActionLoadModels), findsNothing);
      await tapScrolled(t, _k('mcp_enabled_mcp_stdio_1'));
      expect(c.mcpServers.single.enabled, isFalse);
      final raw = (await s.gateway.getKvMeta('agent.mcp_servers'))!;
      expect(
        ((jsonDecode(raw) as List<dynamic>).single as Map)['enabled'],
        isFalse,
      );

      final wRow = _k('tool_perm_row_web_search');
      await scrollSettingsTo(t, wRow);
      await tapSettled(t, _in(wRow, f(L10nKey.settingsAgentPermOff)));
      expect(c.toolPermissions['web_search'], 'off');
      final wDd = _k('web_search_provider_dropdown');
      await pickDropdownOption(t, wDd, s.t(L10nKey.settingsAgentWebFree));
      expect(c.webSearchEndpoint, 'auto');
      await pickDropdownOption(t, wDd, s.t(L10nKey.settingsAgentWebSearxng));
      final card = find.byType(WebSearchSettingsCard);
      await t.enterText(
        _in(card, find.byType(EditableText)).first,
        'http://127.0.0.1:8080',
      );
      await tapSettled(t, _in(card, f(L10nKey.threadSave)).first);
      expect(c.webSearchEndpoint, 'searxng:http://127.0.0.1:8080');
    });
  });

  testWidgets('Agent tools on phone and Android setup modals', (t) async {
    await withShell(t, layout: ShellLayout.phone, (s) async {
      await openSettingsTab(t, s.controller, SettingsTab.agent);
      final pRow = _k('tool_perm_row_web_search');
      await t.ensureVisible(pRow);
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      final dd = _k('tool_perm_dropdown_read_file');
      expect(_in(find.byType(AgentToolsSettingsView), dd), findsOneWidget);
      expect(isControlStacked(t, pRow), isFalse);
      await pickDropdownOption(
        t,
        _k('tool_perm_dropdown_web_search'),
        s.t(L10nKey.settingsAgentPermOff),
      );
      expect(s.controller.toolPermissions['web_search'], 'off');
      await scrollSettingsTo(t, _k('agent_unattended_policy_dropdown'));
      expect(_k('agent_unattended_policy_dropdown'), findsOneWidget);
      final ph = _k('agent_phone_use_row');
      await scrollSettingsTo(t, ph);
      expect(isControlStacked(t, ph), isFalse);
      expect(
        t.getRect(_in(ph, find.byType(BistreSwitch))).right,
        greaterThan(t.getRect(ph).left + t.getRect(ph).width * 0.7),
      );
      for (final (lc, sc) in const [('en', 2.0), ('ar', 1.0)]) {
        t.platformDispatcher.textScaleFactorTestValue = sc;
        s.l10n.setLocale(lc);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        Finder f(L10nKey k) => find.text(s.t(k));
        await withNavigatorModal(
          t,
          (ctx) => showAndroidPhoneUseSetupModal(ctx, controller: s.controller),
          () {
            expect(f(L10nKey.settingsAgentPhoneUseModalTitle), findsOneWidget);
            expect(
              f(L10nKey.settingsAgentPhoneUseOpenSettings),
              findsOneWidget,
            );
          },
        );
        await withNavigatorModal(
          t,
          (ctx) => showAndroidTermuxSetupModal(
            ctx,
            controller: s.controller,
            showReinstallHint: true,
          ),
          () {
            expect(f(L10nKey.settingsAgentTermuxModalTitle), findsOneWidget);
            expect(f(L10nKey.settingsAgentTermuxCopyCmd), findsOneWidget);
          },
        );
        expect(t.takeException(), isNull);
      }
    });
  });

  testWidgets(
    'workspace hooks approve cleanly and MCP Registry reports errors',
    (t) async {
      for (final layout in ShellLayout.values) {
        final gw = wireWorkspaceHooksGateway();
        await withShell(t, layout: layout, gw: gw, (s) async {
          Finder f(L10nKey k) => find.text(s.t(k));
          await s.controller.setWorkspaceRootPath('C:/work/repo');
          await openSettingsTab(t, s.controller, SettingsTab.agent);
          await scrollSettingsTo(t, find.text('cargo fmt --check'));
          expect(find.text('cargo fmt --check'), findsOneWidget);
          expect(f(L10nKey.settingsAgentHooksPending), findsOneWidget);
          await tapScrolled(t, f(L10nKey.settingsAgentHooksAllow));
          final call = gw.callsTo('approveWorkspaceHooks').single;
          expect((call.arg(0), call.arg(1)), ('C:/work/repo', 'abc123'));
          final ok = f(L10nKey.settingsAgentHooksAllowed);
          await scrollSettingsTo(t, ok);
          expect(ok, findsOneWidget);
        });
      }

      await withShell(t, gw: wireMcpRegistryErrorGateway(), (s) async {
        await openSettingsTab(t, s.controller, SettingsTab.agent);
        await tapScrolled(
          t,
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentMcpRegistryOpen),
          ),
        );
        expect(
          find.text(s.t(L10nKey.settingsAgentMcpRegistryFailed)),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'SpendBreakdownSection switches ranges and groupings in Safety & Budget',
    (tester) async {
      final seenSince = <DateTime?>[];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineWalletSpendBreakdown>('getWalletSpendBreakdown', (call) {
          final since = call.arg(0) as DateTime?;
          seenSince.add(since);
          return since == null
              ? EngineWalletSpendBreakdown.empty
              : _kSampleBreakdown;
        });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_breakdown_test');

      final l10n = await pumpFresh(
        tester,
        BudgetSafetySettingsView(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );

      final section = find.byType(SpendBreakdownSection);
      expect(section, findsOneWidget);
      expect(find.text('test-reasoning-model'), findsOneWidget);
      expect(find.text('test-chat-model'), findsOneWidget);
      expect(_in(section, find.text(r'$1.25')), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('test-reasoning-model')).dy,
        lessThan(tester.getTopLeft(find.text('test-chat-model')).dy),
      );

      await _tapAndSettle(tester, _k('spend_group_provider'));
      expect(find.text('OpenAI'), findsOneWidget);

      await _tapAndSettle(tester, _k('spend_group_purpose'));
      expect(
        find.text(l10n.t(L10nKey.settingsDefaultModelsUsageChat)),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.settingsDefaultModelsUsageTitle)),
        findsOneWidget,
      );

      await _tapAndSettle(tester, _k('spend_range_today'));
      await _tapAndSettle(tester, _k('spend_range_7d'));
      await _tapAndSettle(tester, _k('spend_range_all'));
      expect(seenSince.last, isNull);
      expect(
        find.text(l10n.t(L10nKey.settingsBudgetBreakdownEmpty)),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('SpendBreakdownSection renders cleanly in RTL Arabic', (
    tester,
  ) async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true)
      ..on<EngineWalletSpendBreakdown>(
        'getWalletSpendBreakdown',
        (_) => _kSampleBreakdown,
      );
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.bootstrap('/tmp/bistre_breakdown_rtl');

    final l10n = await pumpFresh(
      tester,
      BudgetSafetySettingsView(controller: ctrl),
      size: const Size(390, 844),
      locale: 'ar',
      settle: true,
    );

    expect(
      find.text(l10n.t(L10nKey.settingsBudgetBreakdownHeading)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'ComposerNotice daily cap block bumps walletDailyCeilingMicros and retries',
    (tester) async {
      final (gw, ctrl, userNodeId) = await _bootedBudgetChat(
        dailyCapMicros: 2000000,
      );
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      final l10n = await pumpFresh(
        tester,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ComposerNotice(controller: ctrl),
        ),
        size: const Size(900, 300),
        settle: true,
      );
      gw.emit(const DiagnosticRaisedEvent(key: 'diag.wallet.ceiling_exceeded'));
      await tester.pumpAndSettle();

      expect(
        find.text(l10n.tRawKey('diag.wallet.ceiling_exceeded')),
        findsOneWidget,
      );
      await _tapAndSettle(tester, _k('wallet_bump_preset_1'));

      expect(ctrl.settings.walletDailyCeilingMicros, 3000000);
      expect(
        gw.callsTo('regenerateReply').single.args['userNodeId'],
        userNodeId,
      );
      expect(ctrl.lastDiagnosticKey, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ComposerNotice per-chat cap block bumps thread_spend_limit and retries',
    (tester) async {
      final (gw, ctrl, userNodeId) = await _bootedBudgetChat(
        dailyCapMicros: 10000000,
        chatCapMicros: 1000000,
      );
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      final l10n = await pumpFresh(
        tester,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ComposerNotice(controller: ctrl),
        ),
        size: const Size(900, 300),
        settle: true,
      );
      gw.emit(
        const DiagnosticRaisedEvent(
          key: 'diag.wallet.ceiling_exceeded',
          detailCode: 'thread_spend_limit',
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text(l10n.t(L10nKey.chatNoticeChatLimitExceeded)),
        findsOneWidget,
      );
      await tester.enterText(_k('wallet_bump_custom_input'), '4.50');
      await _tapAndSettle(tester, _k('wallet_bump_apply'));

      expect(ctrl.activeChatSpendLimitMicros, 4500000);
      expect(ctrl.settings.walletDailyCeilingMicros, 10000000);
      expect(
        gw.callsTo('regenerateReply').single.args['userNodeId'],
        userNodeId,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'WalletCapBumpBar rejects invalid and non-positive amounts without saving',
    (tester) async {
      final (gw, ctrl, _) = await _bootedBudgetChat(dailyCapMicros: 2000000);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      final l10n = await pumpFresh(
        tester,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ComposerNotice(controller: ctrl),
        ),
        size: const Size(900, 300),
        settle: true,
      );
      gw.emit(const DiagnosticRaisedEvent(key: 'diag.wallet.ceiling_exceeded'));
      await tester.pumpAndSettle();
      gw.calls.clear();

      for (final bad in const <String>['abc', '0', '-5.00']) {
        await tester.enterText(_k('wallet_bump_custom_input'), bad);
        await _tapAndSettle(tester, _k('wallet_bump_apply'));
        expect(
          find.text(l10n.t(L10nKey.settingsBudgetInvalidAmount)),
          findsOneWidget,
        );
      }

      expect(ctrl.settings.walletDailyCeilingMicros, 2000000);
      expect(gw.callsTo('saveSettings'), isEmpty);
      expect(gw.callsTo('setKvMeta'), isEmpty);
      expect(gw.callsTo('regenerateReply'), isEmpty);

      await _tapAndSettle(tester, _k('wallet_bump_open_settings'));
      expect(ctrl.settingsOpen, isTrue);
      expect(ctrl.settingsTab, SettingsTab.trust);
    },
  );

  test(
    'desktopNotifySound defaults to true in UiDisplayPrefs and fromJson',
    () {
      expect(const UiDisplayPrefs().desktopNotifySound, isTrue);
      expect(
        UiDisplayPrefs.fromJson(const <String, Object?>{}).desktopNotifySound,
        isTrue,
      );
      expect(
        UiDisplayPrefs.fromJson(const <String, Object?>{
          'desktopNotifySound': false,
        }).desktopNotifySound,
        isFalse,
      );
    },
  );

  testWidgets(
    'BistreSegmentedControl exposes group semantics labels on agent tools and MCP transport',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        await withShell(t, (s) async {
          await openSettingsTab(t, s.controller, SettingsTab.agent);
          const tools = <(String, L10nKey)>[
            ('read_file', L10nKey.settingsAgentToolReadFile),
            ('edit_file', L10nKey.settingsAgentToolEditFile),
            ('grep', L10nKey.settingsAgentToolGrep),
            ('glob', L10nKey.settingsAgentToolGlob),
            ('shell', L10nKey.settingsAgentToolShell),
            ('web_fetch', L10nKey.settingsAgentToolWebFetch),
            ('web_search', L10nKey.settingsAgentWebSearch),
            ('mcp', L10nKey.settingsAgentToolMcp),
            ('agent_delegate', L10nKey.settingsAgentToolAgentDelegate),
          ];
          for (final (toolId, nameKey) in tools) {
            final row = _k('tool_perm_row_$toolId');
            await scrollSettingsTo(t, row);
            final seg = _in(row, find.byType(BistreSegmentedControl<String>));
            expect(seg, findsOneWidget);
            expect(t.getSemantics(seg).label, s.t(nameKey));
          }

          final transportLabel = s.t(L10nKey.settingsAgentMcpTransport);
          final transportSeg = find.byWidgetPredicate(
            (w) =>
                w is BistreSegmentedControl<String> &&
                w.semanticsLabel == transportLabel,
          );
          await scrollSettingsTo(t, transportSeg);
          expect(transportSeg, findsOneWidget);
          expect(t.getSemantics(transportSeg).label, transportLabel);
        });
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets('MCP env editor remove button announces variable name', (
    t,
  ) async {
    final sem = t.ensureSemantics();
    try {
      await withShell(t, (s) async {
        await s.controller.addMcpServer(
          kStdioLocalFilesMcp.copyWith(envSecretKeys: const ['API_TOKEN']),
        );
        await openSettingsTab(t, s.controller, SettingsTab.agent);
        final editBtn = find.text(s.t(L10nKey.settingsAgentMcpEnvEdit));
        await scrollSettingsTo(t, editBtn);
        await tapSettled(t, editBtn);
        final removeLabel = s.l10n.t(L10nKey.settingsAgentMcpEnvRemove, {
          'name': 'API_TOKEN',
        });
        final removeBtn = iconButtonByLabel(removeLabel);
        await scrollSettingsTo(t, removeBtn);
        expect(removeBtn, findsOneWidget);
        expect(find.bySemanticsLabel(removeLabel), findsOneWidget);
      });
    } finally {
      sem.dispose();
    }
  });

  testWidgets(
    'MCP server add form and import dialog bind per-field errors, focus first invalid, and clear on edit',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.agent);
        final view = find.byType(AgentToolsSettingsView);
        final addBtn = _in(view, _btn(s.t(L10nKey.settingsAgentMcpAdd)));
        await scrollSettingsTo(t, addBtn);

        await tapSettled(t, addBtn);
        final nameInput = _q(s.t(L10nKey.settingsAgentMcpNameLabel));
        final urlInput = _q(s.t(L10nKey.settingsAgentMcpUrlLabel));
        expect(
          t.widget<QuillInput>(nameInput).errorText,
          s.t(L10nKey.settingsAgentMcpNameRequired),
        );
        expect(
          t.widget<QuillInput>(urlInput).errorText,
          s.t(L10nKey.settingsAgentInvalidUrl),
        );
        expect(t.widget<QuillInput>(nameInput).focusNode.hasFocus, isTrue);

        await _type(t, nameInput, 'Docs');
        await t.pumpAndSettle();
        expect(t.widget<QuillInput>(nameInput).errorText, isNull);
        expect(t.widget<QuillInput>(urlInput).errorText, isNotNull);

        await tapSettled(t, addBtn);
        expect(t.widget<QuillInput>(urlInput).focusNode.hasFocus, isTrue);
        await _type(t, urlInput, 'https://mcp.example.com/sse');
        await tapSettled(t, addBtn);
        expect(c.mcpServers.length, 1);

        await tapSettled(t, addBtn);
        await tapSettled(
          t,
          _in(view, find.text(s.t(L10nKey.settingsAgentTransportStdio))),
        );
        expect(t.widget<QuillInput>(nameInput).errorText, isNull);
        final cmdInput = _q(s.t(L10nKey.settingsAgentMcpCmdLabel));
        await _type(t, nameInput, 'Local');
        await _type(t, cmdInput, 'npx "unclosed');
        await tapSettled(t, addBtn);
        expect(
          t.widget<QuillInput>(cmdInput).errorText,
          s.t(L10nKey.settingsAgentMcpInvalidCmd),
        );
        expect(t.widget<QuillInput>(cmdInput).focusNode.hasFocus, isTrue);

        final importBtn = _in(
          view,
          _btn(s.t(L10nKey.settingsAgentImportMcpJson)),
        );
        await scrollSettingsTo(t, importBtn);
        await tapSettled(t, importBtn);
        final dlgInput = _q(s.t(L10nKey.settingsAgentImportMcpJson));
        await _type(t, dlgInput, '{bad');
        await tapSettled(t, _btn(s.t(L10nKey.settingsAgentMcpImportAction)));
        expect(t.widget<QuillInput>(dlgInput).errorText, isNotNull);
        await _type(t, dlgInput, '{}');
        await t.pump();
        expect(t.widget<QuillInput>(dlgInput).errorText, isNull);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'Scheduled tasks add form marks Schedule and Prompt per-field, focuses first invalid, and flags rejected schedules',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineCronJob>('upsertCronJob', (call) {
          final job = call.arg(0) as EngineCronJob;
          if (job.scheduleExpr == 'bad expr') {
            throw StateError('invalid schedule');
          }
          return job;
        });
      await withShell(t, gw: gw, (s) async {
        await openSettingsTab(t, s.controller, SettingsTab.agent);
        final memView = find.byType(MemorySkillsSettingsView);
        final schedAdd = _in(memView, _btn(s.t(L10nKey.automationsAddAction)));
        await scrollSettingsTo(t, schedAdd);
        await tapSettled(t, schedAdd);
        final schedInput = _q(s.t(L10nKey.automationsScheduleLabel));
        final promptInput = _q(s.t(L10nKey.automationsPromptLabel));
        expect(
          t.widget<QuillInput>(schedInput).errorText,
          s.t(L10nKey.automationsScheduleRequired),
        );
        expect(
          t.widget<QuillInput>(promptInput).errorText,
          s.t(L10nKey.automationsPromptRequired),
        );
        expect(t.widget<QuillInput>(schedInput).focusNode.hasFocus, isTrue);

        await _type(t, schedInput, 'bad expr');
        await t.pumpAndSettle();
        expect(t.widget<QuillInput>(schedInput).errorText, isNull);
        expect(t.widget<QuillInput>(promptInput).errorText, isNotNull);

        await _type(t, promptInput, 'Summarize');
        await tapSettled(t, schedAdd);
        expect(
          t.widget<QuillInput>(schedInput).errorText,
          s.t(L10nKey.automationsInvalidSchedule),
        );
        expect(t.widget<QuillInput>(schedInput).focusNode.hasFocus, isTrue);
      });
    },
  );
}

const EngineWalletSpendBreakdown _kSampleBreakdown = EngineWalletSpendBreakdown(
  totalRequests: 4,
  totalInputTokens: 1500,
  totalOutputTokens: 500,
  totalCostMicros: 1250000,
  byModel: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'test-reasoning-model',
      requests: 1,
      inputTokens: 900,
      outputTokens: 300,
      costMicros: 900000,
    ),
    EngineSpendBreakdownRow(
      key: 'test-chat-model',
      requests: 3,
      inputTokens: 600,
      outputTokens: 200,
      costMicros: 350000,
    ),
  ],
  byProvider: <EngineSpendBreakdownRow>[
    EngineSpendBreakdownRow(
      key: 'openai',
      requests: 4,
      inputTokens: 1500,
      outputTokens: 500,
      costMicros: 1250000,
    ),
  ],
  byPurpose: <EnginePurposeUsage>[
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.chat,
      requests: 3,
      costMicros: 1100000,
      inputTokens: 1300,
      outputTokens: 450,
    ),
    EnginePurposeUsage(
      purpose: EngineSpendPurpose.title,
      requests: 1,
      costMicros: 150000,
      inputTokens: 200,
      outputTokens: 50,
    ),
  ],
);

Future<void> _tapAndSettle(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<(RecordingStubGateway, FolioController, String)> _bootedBudgetChat({
  int? dailyCapMicros = 5000000,
  int? chatCapMicros,
}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.settings = gw.settings.copyWith(
    walletDailyCeilingMicros: dailyCapMicros,
    setWalletUnlimited: dailyCapMicros == null,
  );
  final thread = gw.seedThread(title: 'Budget chat');
  final user = gw.seedNode(
    threadId: thread.id,
    role: 'user',
    content: 'Please continue my draft.',
  );
  if (chatCapMicros != null) {
    gw.kvMeta['thread_spend_limit:${thread.id}'] = chatCapMicros.toString();
  }
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await ctrl.bootstrap('/tmp/bistre_budget_test');
  await ctrl.selectThread(thread.id);
  return (gw, ctrl, user.id);
}
