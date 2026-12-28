import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/mcp_server_row.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/mcp_permission_helpers.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

void registerMcpServerRowPermissionTests() {
  testWidgets('Hierarchical MCP permissions in McpServerRow', (t) async {
    const srv = EngineMcpServerConfig(
      id: 'srv1',
      name: 'GitHub',
      transport: 'http',
      url: 'https://mcp.test',
    );
    final gw = RecordingStubGateway();
    await gw.setKvMeta('agent.mcp_servers', jsonEncode([srv.toWireMap()]));
    const cache =
        '[{"server_id":"srv1","name":"create_issue"},{"server_id":"srv1","name":"read_issue"}]';
    await gw.setKvMeta('mcp.tools_cache:srv1', cache);
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(c.dispose);
    await c.loadAgentWorkspaceConfig();
    String eff(String n) =>
        c.threadStore.toolPermissions[mcpToolPermissionKey('srv1', n)] ??
        effectiveMcpServerPermissionFor(c, 'srv1');
    expect(cachedMcpToolsFor(c, 'srv1'), ['create_issue', 'read_issue']);
    expect(eff('read_issue'), 'ask');
    final w = AnimatedBuilder(
      animation: c,
      builder: (_, _) => McpServerRow(
        controller: c,
        server: srv,
        report: null,
        onDiscover: () {},
      ),
    );
    await pumpFresh(
      t,
      SizedBox(width: 360, child: w),
      size: const Size(360, 900),
      textScale: 2.0,
      settle: true,
    );
    await tapSettled(t, find.byKey(const ValueKey('mcp_tools_toggle_srv1')));
    expect(find.text('read_issue'), findsOneWidget);
    expect(find.text('create_issue'), findsOneWidget);
    Future<void> pick(String k, String v) async {
      t.widget<BistreDropdown<String>>(find.byKey(ValueKey(k))).onSelected(v);
      await t.pumpAndSettle();
    }

    await pick('mcp_server_perm_srv1', 'allow');
    expect(find.text('Inherit (Allow)'), findsNWidgets(2));
    await pick('mcp_tool_perm_srv1_create_issue', 'ask');
    await setMcpToolEnabledFromContext(c, 'srv1', 'read_issue', false);
    final off = eff('read_issue');
    await setMcpToolEnabledFromContext(c, 'srv1', 'read_issue', true);
    final raw = (await gw.getKvMeta('agent.tool_permissions'))!;
    expect((off, eff('read_issue'), t.takeException()), ('off', 'allow', null));
    expect(jsonDecode(raw), {
      'mcp_server:srv1': 'allow',
      'mcp_tool:srv1:create_issue': 'ask',
    });
  });

  testWidgets(
    'ContextBreakdownPanel MCP page toggles tools and updates tokens',
    (tester) async {
      var off = false;
      final calls = <(String, String, bool)>[];
      EngineContextBreakdown snap() => EngineContextBreakdown(
        categories: [
          EngineContextCategory(
            kind: 'mcp_tools',
            tokens: off ? 120 : 300,
            count: off ? 1 : 2,
          ),
        ],
        totalSent: off ? 120 : 300,
        limitTokens: 8000,
        mcp: [
          EngineMcpServerUsage(
            serverId: 'srv1',
            label: 'GitHub',
            tools: [
              const EngineMcpToolUsage(
                name: 'read_issue',
                tokens: 120,
                deferred: false,
              ),
              EngineMcpToolUsage(
                name: 'create_issue',
                tokens: off ? 0 : 180,
                deferred: false,
                disabled: off,
              ),
            ],
          ),
        ],
      );
      await pumpFresh(
        tester,
        SizedBox(
          width: 320,
          child: StatefulBuilder(
            builder: (_, setState) => ContextBreakdownPanel(
              breakdown: snap(),
              limitTokens: 8000,
              sessionSpendMicros: 0,
              uploadedFilesCount: 0,
              onClose: () {},
              onToggleMcpTool: (s, t, on) async {
                calls.add((s, t, on));
                setState(() => off = !on);
              },
            ),
          ),
        ),
        size: const Size(360, 900),
        textScale: 2.0,
        settle: true,
      );
      await tester.tap(find.textContaining('MCP tools'));
      await tester.pumpAndSettle();
      expect(find.textContaining('300'), findsOneWidget);
      const key = ValueKey('context_mcp_toggle_srv1_create_issue');
      await tester.tap(find.byKey(key));
      await tester.pumpAndSettle();
      expect(calls, [('srv1', 'create_issue', false)]);
      expect(tester.widget<BistreSwitch>(find.byKey(key)).value, isFalse);
      expect(find.textContaining('300'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'Settings > Agent shows inline MCP discovery error with Retry and redacted Copy details without mutating chat diagnostics',
    (t) async {
      final gw = _ScriptedMcpGateway(), writes = mockClipboard(t);
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        Finder btn(L10nKey k, [Finder? of]) {
          final m = find.widgetWithText(EngravedButton, s.t(k));
          return of == null ? m : find.descendant(of: of, matching: m);
        }

        await ctrl.addMcpServer(
          const EngineMcpServerConfig(
            id: 'mcp_docs',
            name: 'Docs MCP',
            transport: 'http',
            url: 'https://user:pass@mcp.example.invalid/rpc',
          ),
        );
        ctrl.session.setDiagnosticFor(null, 'diag.provider.rate_limited');
        ctrl
          ..notify()
          ..openSettingsAt(SettingsTab.agent, anchorKey: 'agent.mcp');
        await t.pumpAndSettle();
        final serverRow = find.byKey(
          const ValueKey<String>('mcp_list_row_mcp_docs'),
        );
        await t.scrollUntilVisible(
          serverRow,
          300,
          scrollable: find
              .descendant(
                of: find.byType(AgentToolsSettingsView),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await t.tap(serverRow);
        await t.pumpAndSettle();
        final discover = btn(L10nKey.settingsAgentMcpDiscover);
        await t.ensureVisible(discover);
        await t.tap(discover);
        await t.pump();
        final errBox = find.byKey(const ValueKey<String>('mcp_error_mcp_docs'));
        expect(errBox, findsOneWidget);
        expect(ctrl.lastDiagnosticKey, 'diag.provider.rate_limited');
        final copy = btn(L10nKey.chatFixCopyDetails, errBox);
        await t.ensureVisible(copy);
        await t.tap(copy);
        await t.pump();
        expect(
          writes.last,
          allOf(
            contains('diagnostic=diag.mcp.request_failed'),
            contains('[REDACTED]'),
            isNot(contains('sk-proj-secret1234567890')),
            isNot(contains('user:pass@')),
          ),
        );
        gw.failNextDiscover = false;
        await t.tap(btn(L10nKey.settingsAgentMcpRetry, errBox));
        await t.pump();
        expect(gw.discoverCalls, 2);
        expect(errBox, findsNothing);
        expect(ctrl.lastDiagnosticKey, 'diag.provider.rate_limited');
      });
    },
  );
}

class _ScriptedMcpGateway extends RecordingStubGateway {
  _ScriptedMcpGateway() : super(seedConnectedOpenAi: true);
  int discoverCalls = 0;
  bool failNextDiscover = true;
  @override
  Future<EngineMcpDiscoveryReport> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async => (++discoverCalls > 0 && failNextDiscover)
      ? throw StateError(
          'diag.mcp.request_failed (mcp_http_502;reason=bad_gateway bearer sk-proj-secret1234567890)',
        )
      : const EngineMcpDiscoveryReport(
          negotiatedProtocol: '2026-07-28',
          toolNames: <String>['search_docs'],
        );
}
