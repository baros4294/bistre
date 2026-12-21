import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/settings/agent/mcp_permission_helpers.dart';
import 'package:bistre_app/features/settings/agent/mcp_server_row.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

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
    await gw.setKvMeta('agent.mcp_servers', jsonEncode([srv.toJson()]));
    const cache =
        '[{"server_id":"srv1","name":"create_issue"},{"server_id":"srv1","name":"read_issue"}]';
    await gw.setKvMeta('mcp.tools_cache:srv1', cache);
    final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(c.dispose);
    await c.loadAgentWorkspaceConfig();
    String eff(String n) => effectiveMcpToolPermissionFor(c, 'srv1', n);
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
}
