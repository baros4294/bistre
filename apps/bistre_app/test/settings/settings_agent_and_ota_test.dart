import 'dart:convert';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/mcp_registry_browser.dart';
import 'package:bistre_app/features/settings/agent/schedule_words.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/providers/auto_compact_row.dart';
import 'package:bistre_app/features/settings/shell/android_setup_modals.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _k(String key) => find.byKey(ValueKey<String>(key));
Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);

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

  testWidgets(
    'Agent tools, MCP switch, web search, desktop/phone, Android modals',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        await c.addMcpServer(kStdioLocalFilesMcp);
        await openSettingsTab(t, c, SettingsTab.agent);
        expect(
          find.text(
            s.t(L10nKey.settingsAgentToolReadFile),
            skipOffstage: false,
          ),
          findsOneWidget,
        );
        expect(find.text('read_file', skipOffstage: false), findsNothing);
        final rRow = _k('tool_perm_row_read_file');
        await t.ensureVisible(rRow);
        await t.pumpAndSettle();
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

      await withShell(t, layout: ShellLayout.phone, (s) async {
        await openSettingsTab(t, s.controller, SettingsTab.agent);
        final pRow = _k('tool_perm_row_web_search');
        await t.ensureVisible(pRow);
        await t.pumpAndSettle();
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
      });

      for (final (lc, sc) in const [('en', 2.0), ('ar', 1.0)]) {
        await withShell(t, layout: ShellLayout.phone, locale: lc, scale: sc, (
          s,
        ) async {
          Finder f(L10nKey k) => find.text(s.t(k));
          await withNavigatorModal(
            t,
            (ctx) =>
                showAndroidPhoneUseSetupModal(ctx, controller: s.controller),
            () {
              expect(
                f(L10nKey.settingsAgentPhoneUseModalTitle),
                findsOneWidget,
              );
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
        });
      }
    },
  );

  testWidgets(
    'workspace hooks, MCP Registry, and auto-shorten across desktop/phone/RTL',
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

      for (final (lo, sc, lc) in const [
        (ShellLayout.desktop, 1.0, 'en'),
        (ShellLayout.phone, 2.0, 'en'),
        (ShellLayout.phone, 1.0, 'ar'),
      ]) {
        final gw = wireMcpRegistryGateway(makeMcpEntry);
        await withShell(t, layout: lo, scale: sc, locale: lc, gw: gw, (
          s,
        ) async {
          final c = s.controller;
          Finder f(L10nKey k) => find.text(s.t(k));
          await c.updateSettings(c.settings.copyWith(locale: lc), quiet: true);
          await openSettingsTab(t, c, SettingsTab.agent);
          final open = find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentMcpRegistryOpen),
          );
          await scrollSettingsTo(t, open);
          expect(find.byType(McpRegistryBrowser), findsNothing);
          await tapSettled(t, open);
          final br = find.byType(McpRegistryBrowser);
          expect(_in(br, find.text('notes')), findsOneWidget);
          await t.enterText(_in(br, find.byType(EditableText)), 'x');
          await tapSettled(t, f(L10nKey.settingsAgentMcpRegistryFind));
          expect(find.text('notes'), findsNothing);
          expect(find.text('notesx'), findsOneWidget);
          final more = f(L10nKey.settingsAgentMcpRegistryMore);
          await tapScrolled(t, more);
          expect(find.text('files'), findsOneWidget);
          expect(more, findsNothing);
          final add = f(L10nKey.settingsAgentMcpRegistryAdd);
          expect(add, findsNWidgets(2));
          await tapScrolled(t, add.first);
          expect(c.mcpServers.map((x) => (x.name, x.enabled)), [
            ('notesx', false),
          ]);
          expect(f(L10nKey.settingsAgentMcpRegistryAdded), findsOneWidget);
          expect(add, findsOneWidget);

          await openSettingsTab(t, c, SettingsTab.providers, reopen: true);
          final row = find.byType(AutoCompactRow);
          await scrollSettingsTo(t, row);
          expect(c.settings.autoCompactAtPercent, 85);
          final box = _in(row, find.byType(EditableText));
          for (final (typed, saved) in kAutoCompactCases) {
            await submitTextField(t, box, typed);
            expect(
              (
                c.settings.autoCompactAtPercent,
                t.widget<EditableText>(box).controller.text,
              ),
              (saved, '$saved'),
            );
          }
          final sl = _in(row, find.byType(BistreSlider));
          expect(t.widget<BistreSlider>(sl).value, 95);
          expect(
            Directionality.of(t.element(sl)),
            lc == 'ar' ? TextDirection.rtl : TextDirection.ltr,
          );
          final w = t.getSize(sl).width;
          await t.drag(sl, Offset(lc == 'ar' ? w : -w, 0));
          await t.pumpAndSettle();
          expect(
            (
              c.settings.autoCompactAtPercent,
              t.widget<EditableText>(box).controller.text,
            ),
            (kAutoCompactMinPercent, '$kAutoCompactMinPercent'),
          );
          final tr = t.getRect(sl);
          final tx = sliderThumbCenterX(t, sl);
          expect(
            lc == 'ar'
                ? tx > tr.right - 16 && tx <= tr.right
                : tx < tr.left + 16 && tx >= tr.left,
            isTrue,
          );
          expect(find.byType(QuillInput), findsWidgets);
          expect(t.takeException(), isNull);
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
    'OTA lifecycle, App log, errors, toast dismiss, and safety import',
    (t) async {
      final copied = mockClipboard(t);
      final (gw, readLog) = wireOtaLogGateway();
      await withShell(t, gw: gw, (s) async {
        Finder f(L10nKey k) => find.text(s.t(k));
        expect(gw.callsTo('checkForUpdates'), isEmpty);
        expect(
          (settingsSearchPrefixes[SettingsTab.updates] ?? const []).any(
            'settings.storage.app_log_title'.startsWith,
          ),
          isTrue,
        );
        await openSettingsTab(t, s.controller, SettingsTab.updates);
        await tapVisible(t, switchByLabel(s.t(L10nKey.settingsOtaAutoCheck)));
        expect(s.controller.settings.otaAutoCheck, isTrue);
        await s.controller.checkForUpdates();
        await t.pumpAndSettle();
        await tapVisible(t, f(L10nKey.settingsOtaReinstall));
        expect(gw.callsTo('reinstallUpdate'), hasLength(1));
        final lc = await scrollToDiagnosticLog(t);
        await tapVisible(t, _in(lc, f(L10nKey.settingsStorageAppLogCopy)));
        expect(
          copied.last,
          allOf(contains('Bistre app log'), contains('heal_gemini_step_list')),
        );
        await tapVisible(t, _in(lc, f(L10nKey.settingsStorageAppLogShow)));
        expect(
          _in(lc, find.textContaining('heal_gemini_step_list')),
          findsOneWidget,
        );
        await tapVisible(t, _in(lc, f(L10nKey.settingsStorageAppLogClear)));
        expect(readLog(), isEmpty);
        expect(
          _in(lc, find.textContaining('heal_gemini_step_list')),
          findsNothing,
        );
      });

      final liveGw = wireOtaCheckGateway(check: makeOtaCheck('1.2.0', '1.3.0'));
      await withShell(t, gw: liveGw, (s) async {
        Finder f(L10nKey k, [Map<String, Object?> a = const {}]) =>
            find.text(s.t(k, a));
        expect(liveGw.callsTo('checkForUpdates'), hasLength(1));
        liveGw.gate('stageUpdate');
        await t.tap(f(L10nKey.settingsUpdatesStage));
        await t.pump();
        liveGw.emit(makeOtaProgress(5, 'downloading'));
        await t.pump(const Duration(milliseconds: 200));
        for (final x in [
          find.byType(FolioProgressBar),
          find.textContaining('50%'),
          find.textContaining('5.0 MB'),
        ]) {
          expect(x, findsOneWidget);
        }
        liveGw.emit(makeOtaProgress(10, 'verifying'));
        await t.pump(const Duration(milliseconds: 50));
        expect(
          f(L10nKey.settingsOtaVerifying, {'version': '1.3.0'}),
          findsOneWidget,
        );
        liveGw.release('stageUpdate');
        await t.pumpAndSettle();
        expect(f(L10nKey.settingsOtaInstall), findsOneWidget);
        expect(s.controller.toastKey, isNull);
        expect(
          f(L10nKey.settingsOtaStagedReady, {'version': '1.3.0'}),
          findsOneWidget,
        );
      });

      final intGw = wireOtaCheckGateway(
        error: 'diag.ota.integrity_failed:asset_mismatch',
      );
      await withShell(t, gw: intGw, (s) async {
        final c = s.controller;
        await c.checkForUpdates();
        await t.pump();
        expect(
          (c.lastDiagnosticKey, c.lastOtaDiagnostic, c.lastOtaDetail),
          (null, 'diag.ota.integrity_failed', 'asset_mismatch'),
        );
        await openSettingsTab(t, c, SettingsTab.updates);
        final msg = s.l10n.tRawKey('diag.ota.integrity_failed');
        expect(find.text(msg), findsOneWidget);
        expect(find.textContaining('diag.ota.'), findsNothing);
        expect(find.text('asset_mismatch'), findsNothing);
        await tapVisible(
          t,
          find.text(s.t(L10nKey.settingsOtaTechnicalDetails)),
        );
        expect(find.textContaining('asset_mismatch'), findsOneWidget);
        c.showToast(L10nKey.toastCopied);
        await t.pump();
        final toast = t.widget<FolioToastBanner>(find.byType(FolioToastBanner));
        expect(toast.dismissLabel, s.t(L10nKey.shellDismiss));
      });

      final dlGw = wireOtaFailureGateway();
      await withShell(t, gw: dlGw, (s) async {
        final c = s.controller;
        Finder f(L10nKey k, [Map<String, Object?> a = const {}]) =>
            find.text(s.t(k, a));
        expect(c.pendingUpdateVersion, '9.0.0');
        await c.checkForUpdates();
        await c.stageAvailableUpdate();
        await t.pump();
        final tv = c.toast.value;
        expect(
          (c.lastDiagnosticKey, tv?.key, tv?.actionKey),
          (
            null,
            L10nKey.toastUpdateStageFailed,
            L10nKey.settingsOtaOpenUpdates,
          ),
        );
        await openSettingsTab(t, c, SettingsTab.updates);
        expect(
          f(L10nKey.settingsOtaStagedReady, {'version': '9.0.0'}),
          findsOneWidget,
        );
        await tapVisible(t, f(L10nKey.settingsOtaInstall));
        expect(dlGw.callsTo('installStagedUpdate'), hasLength(1));
        expect(f(L10nKey.diagOtaInstallFailed), findsOneWidget);
        expect(c.pendingUpdateVersion, '9.0.0');
      });

      for (final layout in ShellLayout.values) {
        final impGw = wireSafetyImportGateway();
        await withShell(t, layout: layout, gw: impGw, (s) async {
          expect(await s.controller.importSettingsJson('{}'), isFalse);
          await t.pump();
          expect(
            find.text(s.t(L10nKey.diagImportLoosensSafety)),
            findsOneWidget,
          );
          await tapSettled(t, find.text(s.t(L10nKey.settingsImportAnyway)));
          final allow = impGw
              .callsTo('importSettingsJson')
              .map((c) => c.args['allowLoosening']);
          expect(allow, [false, true]);
        });
      }
    },
  );
}
