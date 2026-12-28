import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/tap_target_expander.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_controls.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/mcp_directory_workspace.dart';
import 'package:bistre_app/features/settings/agent/shell_prefix_allowlist_card.dart';
import 'package:bistre_app/features/settings/agent/workspace_hooks_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';
import '../support/test_helpers.dart';

Future<void> _seedMcpAndSandbox(FolioController ctrl) async {
  ctrl.catalog.mcpServers = const [
    EngineMcpServerConfig(
      id: 'srv_fs',
      name: 'Filesystem Local',
      transport: 'stdio',
      command: 'npx -y @modelcontextprotocol/server-filesystem /workspace',
    ),
    EngineMcpServerConfig(
      id: 'srv_git',
      name: 'GitHub Enterprise',
      transport: 'http',
      url: 'https://mcp.internal.example/v1/github',
    ),
    EngineMcpServerConfig(
      id: 'srv_ci',
      name: 'Buildkite CI',
      transport: 'http',
      url: 'https://ci.internal.example/mcp',
    ),
  ];
  ctrl.threadStore.workspaceFolders = const ['/home/dev/bistre'];
  ctrl.threadStore.workspaceHooks = const EngineWorkspaceHooksStatus(
    approved: false,
    digest: 'sha256:9f86d081',
    hooks: <EngineWorkspaceHook>[
      EngineWorkspaceHook(
        event: 'PreToolUse',
        toolFilter: 'shell',
        command: './scripts/verify_sandbox_env.sh',
      ),
    ],
  );
  await ctrl.threadWorkspaceController.refreshShellPrefixAllowlist();
  for (final (k, v) in const [
    ('read_file', 'allow'),
    ('edit_file', 'ask'),
    ('shell', 'ask'),
    ('web_fetch', 'off'),
    ('mcp', 'ask'),
    ('mcp_tool:srv_fs:read_file', 'allow'),
    ('mcp_tool:srv_fs:write_file', 'ask'),
    ('mcp_tool:srv_fs:delete_file', 'off'),
  ]) {
    await ctrl.threadWorkspaceController.setToolPermission(k, v);
  }
}

Map<String, McpDiscoveryOutcome> _sampleOutcomes() => const {
  'srv_fs': (
    report: EngineMcpDiscoveryReport(
      negotiatedProtocol: '2025-03-26',
      toolNames: <String>['read_file', 'write_file', 'delete_file'],
    ),
    failure: null,
  ),
  'srv_ci': (
    report: null,
    failure: (
      diagnosticKey: 'diag.mcp.request_failed',
      reason: 'HTTP 503 upstream gateway timeout',
      detail: null,
    ),
  ),
};

Widget _wrapEnv(
  WidgetTester tester,
  BistreLocalizationController l10n,
  Widget child, {
  BistreThemeData? theme,
  TextDirection direction = TextDirection.ltr,
  double textScale = 1.0,
  bool disableAnimations = false,
}) {
  final t = theme ?? BistreThemeData.resolve(isDark: false);
  final viewData = MediaQueryData.fromView(tester.view).copyWith(
    textScaler: TextScaler.linear(textScale),
    disableAnimations: disableAnimations,
  );
  return MediaQuery(
    data: viewData,
    child: Directionality(
      textDirection: direction,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: t,
          child: WidgetsApp(
            color: t.accentWax,
            debugShowCheckedModeBanner: false,
            pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
              settings: settings,
              pageBuilder: (context, _, _) => builder(context),
            ),
            home: ColoredBox(
              color: t.bgCanvas,
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: child,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'Wave 83: McpDirectoryWorkspace and McpServerRow render flush rails, tabular 24h metadata, and hover actions',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        await _seedMcpAndSandbox(s.controller);
        final focus = FocusNode();
        addTearDown(focus.dispose);
        final checkedAt = DateTime(2026, 6, 15, 14, 35).millisecondsSinceEpoch;
        tester.view
          ..physicalSize = const Size(1280, 900)
          ..devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _wrapEnv(
            tester,
            s.l10n,
            McpDirectoryWorkspace(
              controller: s.controller,
              outcomes: _sampleOutcomes(),
              checkedAtMs: {'srv_fs': checkedAt, 'srv_ci': checkedAt},
              discoveringBusy: false,
              registryOpen: false,
              addBtnFocus: focus,
              onOpenAdd: () {},
              onToggleRegistry: () {},
              onDiscoverServer: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('mcp_server_rail_srv_fs')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('mcp_checked_at_srv_fs')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey<String>('mcp_checked_at_srv_fs')),
            matching: find.text('14:35'),
          ),
          findsOneWidget,
        );

        // Tap server list row to drill into single-column server detail subpage.
        await tester.tap(
          find.byKey(const ValueKey<String>('mcp_list_row_srv_fs')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(
            const ValueKey<String>('mcp_server_subpage_header_srv_fs'),
          ),
          findsOneWidget,
        );

        // Header controls share the same vertical center (<= 1.5 dp) and align
        // flush with the Default permission dropdown right edge (<= 2.0 dp).
        final switchRect = tester.getRect(
          find.byKey(const ValueKey('mcp_enabled_srv_fs')),
        );
        final refreshRect = tester.getRect(
          find.text(s.l10n.t(L10nKey.settingsAgentMcpDiscover)).first,
        );
        final copyRect = tester.getRect(
          find.byKey(const ValueKey('mcp_copy_endpoint_srv_fs')),
        );
        final removeRect = tester.getRect(
          find.byKey(const ValueKey('mcp_remove_srv_fs')),
        );
        final permRect = tester.getRect(
          find.byKey(const ValueKey('mcp_server_perm_srv_fs')),
        );
        final headerRects = [switchRect, refreshRect, copyRect, removeRect];
        for (final r in headerRects.skip(1)) {
          expect(
            (headerRects.first.center.dy - r.center.dy).abs(),
            lessThanOrEqualTo(1.5),
          );
        }
        expect(
          (removeRect.left - copyRect.right).abs(),
          lessThanOrEqualTo(4.0),
        );
        expect(
          (removeRect.right - permRect.right).abs(),
          lessThanOrEqualTo(2.0),
        );

        // Tools and Environment disclosure toggles share the exact flush-left start axis
        // and place their chevrons on the same leading (left) side of their labels.
        final toolsToggle = find.byKey(
          const ValueKey('mcp_tools_toggle_srv_fs'),
        );
        final envToggle = find.byKey(const ValueKey('mcp_env_toggle_srv_fs'));
        final toolsToggleRect = tester.getRect(toolsToggle);
        final envToggleRect = tester.getRect(envToggle);
        expect(
          (toolsToggleRect.left - envToggleRect.left).abs(),
          lessThanOrEqualTo(1.0),
        );
        final toolsChevronRect = tester.getRect(
          find.descendant(
            of: toolsToggle,
            matching: find.byType(VSyncDisclosureChevron),
          ),
        );
        final toolsLabelRect = tester.getRect(
          find.descendant(of: toolsToggle, matching: find.byType(InkText)),
        );
        final envChevronRect = tester.getRect(
          find.descendant(
            of: envToggle,
            matching: find.byType(VSyncDisclosureChevron),
          ),
        );
        final envLabelRect = tester.getRect(
          find.descendant(of: envToggle, matching: find.byType(InkText)),
        );
        expect(toolsChevronRect.center.dx, lessThan(toolsLabelRect.center.dx));
        expect(envChevronRect.center.dx, lessThan(envLabelRect.center.dx));

        await tester.tap(toolsToggle);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('mcp_tool_rail_srv_fs_read_file')),
          findsOneWidget,
        );
        expect(find.text('read_file'), findsOneWidget);
        expect(find.text('write_file'), findsOneWidget);
        expect(find.text('delete_file'), findsOneWidget);

        // All visible tool permission dropdowns (Allow, Ask, Off) form a uniform column.
        final toolDropdownRects = [
          for (final t in const ['read_file', 'write_file', 'delete_file'])
            tester.getRect(find.byKey(ValueKey('mcp_tool_perm_srv_fs_$t'))),
        ];
        for (final r in toolDropdownRects.skip(1)) {
          expect(
            (toolDropdownRects.first.width - r.width).abs(),
            lessThanOrEqualTo(1.0),
          );
          expect(
            (toolDropdownRects.first.right - r.right).abs(),
            lessThanOrEqualTo(1.0),
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 83: Mobile (360x780) McpServerRow keeps header controls vertically centered and tool dropdowns uniform',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        await _seedMcpAndSandbox(s.controller);
        final focus = FocusNode();
        addTearDown(focus.dispose);
        final checkedAt = DateTime(2026, 6, 15, 14, 35).millisecondsSinceEpoch;
        tester.view
          ..physicalSize = const Size(360, 780)
          ..devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _wrapEnv(
            tester,
            s.l10n,
            McpDirectoryWorkspace(
              controller: s.controller,
              outcomes: _sampleOutcomes(),
              checkedAtMs: {'srv_fs': checkedAt, 'srv_ci': checkedAt},
              discoveringBusy: false,
              registryOpen: false,
              addBtnFocus: focus,
              onOpenAdd: () {},
              onToggleRegistry: () {},
              onDiscoverServer: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('mcp_list_row_srv_fs')),
        );
        await tester.pumpAndSettle();

        final rowScope = find.byKey(const ValueKey<String>('mcp_row_srv_fs'));
        final switchRect = tester.getRect(
          find.byKey(const ValueKey('mcp_enabled_srv_fs')),
        );
        final refreshRect = tester.getRect(
          find.descendant(
            of: rowScope,
            matching: find.text(s.l10n.t(L10nKey.settingsAgentMcpDiscover)),
          ),
        );
        final copyRect = tester.getRect(
          find.byKey(const ValueKey('mcp_copy_endpoint_srv_fs')),
        );
        final removeRect = tester.getRect(
          find.byKey(const ValueKey('mcp_remove_srv_fs')),
        );
        for (final r in [refreshRect, copyRect, removeRect]) {
          expect(
            (switchRect.center.dy - r.center.dy).abs(),
            lessThanOrEqualTo(1.5),
          );
        }

        final toolsToggle = find.byKey(
          const ValueKey('mcp_tools_toggle_srv_fs'),
        );
        final envToggle = find.byKey(const ValueKey('mcp_env_toggle_srv_fs'));
        expect(
          tester
              .getRect(
                find.descendant(
                  of: toolsToggle,
                  matching: find.byType(VSyncDisclosureChevron),
                ),
              )
              .center
              .dx,
          lessThan(
            tester
                .getRect(
                  find.descendant(
                    of: toolsToggle,
                    matching: find.byType(InkText),
                  ),
                )
                .center
                .dx,
          ),
        );
        expect(
          tester
              .getRect(
                find.descendant(
                  of: envToggle,
                  matching: find.byType(VSyncDisclosureChevron),
                ),
              )
              .center
              .dx,
          lessThan(
            tester
                .getRect(
                  find.descendant(
                    of: envToggle,
                    matching: find.byType(InkText),
                  ),
                )
                .center
                .dx,
          ),
        );

        await tester.ensureVisible(toolsToggle);
        await tester.tap(toolsToggle);
        await tester.pumpAndSettle();
        final toolDropdownRects = [
          for (final t in const ['read_file', 'write_file', 'delete_file'])
            tester.getRect(find.byKey(ValueKey('mcp_tool_perm_srv_fs_$t'))),
        ];
        for (final r in toolDropdownRects.skip(1)) {
          expect(
            (toolDropdownRects.first.width - r.width).abs(),
            lessThanOrEqualTo(1.0),
          );
          expect(
            (toolDropdownRects.first.right - r.right).abs(),
            lessThanOrEqualTo(1.0),
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 83: ToolApprovalPreview and ToolApprovalControls render risk rails, AdaptiveTapTarget, and scope menu',
    (tester) async {
      const destructive = ToolActivityEntry(
        id: 'call_1',
        toolName: 'shell',
        summary: 'Run workspace tests',
        status: 'awaiting_approval',
        riskTier: 'tier2_destructive',
        argumentsJson: '{"command":"cargo test -p bistre-core"}',
        allowlistPrefix: 'cargo test -p bistre-core',
      );
      const writeEntry = ToolActivityEntry(
        id: 'call_2',
        toolName: 'edit_file',
        summary: 'Edit configuration',
        status: 'awaiting_approval',
        riskTier: 'tier1_workspace_write',
        argumentsJson: '{"path":"pubspec.yaml"}',
      );

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      await withShell(tester, gw: gw, (s) async {
        tester.view
          ..physicalSize = const Size(360, 780)
          ..devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _wrapEnv(
            tester,
            s.l10n,
            bistreColumn([
              const ToolApprovalPreview(entry: destructive, compact: true),
              ToolApprovalControls(
                entry: destructive,
                onToolApproval: (id, d, {feedback, saveAllowlist = false}) {},
              ),
              const ToolApprovalPreview(entry: writeEntry, compact: true),
            ], spacing: 12),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ToolApprovalPreview), findsNWidgets(2));
        expect(find.byType(AdaptiveTapTarget), findsWidgets);

        expect(
          find.ancestor(
            of: find.byKey(const Key('tool_approval_primary_btn')),
            matching: find.byType(AdaptiveTapTarget),
          ),
          findsOneWidget,
        );

        // Open scope menu via split chevron.
        await tester.tap(find.byKey(const Key('tool_approval_scope_trigger')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('tool_approval_scope_menu')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 83: ShellPrefixAllowlistCard fuzzy filters >4 prefixes and WorkspaceHooksCard uses AdaptiveTapTarget',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..kvMeta['agent.shell_prefix_allowlist'] = jsonEncode({
          '/home/dev/bistre': [
            'cargo test -p bistre-core',
            'dart analyze apps/bistre_app',
            'git status',
            'git diff --stat',
            'flutter test test/shards/shard_3_test.dart',
          ],
        });
      await withShell(tester, gw: gw, (s) async {
        await _seedMcpAndSandbox(s.controller);
        tester.view
          ..physicalSize = const Size(900, 800)
          ..devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        var allowed = false;
        await tester.pumpWidget(
          _wrapEnv(
            tester,
            s.l10n,
            bistreColumn([
              ShellPrefixAllowlistCard(controller: s.controller),
              KeyedSubtree(
                key: const Key('test_hooks_card'),
                child: buildWorkspaceHooksCard(
                  s.l10n,
                  hooks: s.controller.threadWorkspaceController.workspaceHooks!,
                  onAllow: () => allowed = true,
                ),
              ),
              AgentToolsSettingsView(controller: s.controller),
            ], spacing: 16),
          ),
        );
        await tester.pumpAndSettle();

        final searchInput = find.byKey(
          const Key('shell_allowlist_search_input'),
        );
        expect(searchInput, findsWidgets);
        await tester.enterText(searchInput.first, 'cargo');
        await tester.pumpAndSettle();
        expect(find.text('cargo test -p bistre-core'), findsWidgets);
        expect(find.text('git status'), findsOneWidget);

        expect(
          find.byKey(const Key('workspace_hooks_status_rail')),
          findsWidgets,
        );
        final allowBtn = find
            .descendant(
              of: find.byKey(const Key('test_hooks_card')),
              matching: find.byType(EngravedButton),
            )
            .last;
        await tester.ensureVisible(allowBtn);
        await tester.tap(allowBtn);
        await tester.pumpAndSettle();
        expect(allowed, isTrue);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 83: All 4 presets, High Contrast, Arabic RTL, Vietnamese, 320dp, 200% scale, and Reduced Motion pass',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..kvMeta['agent.shell_prefix_allowlist'] = jsonEncode({
          '/home/dev/bistre': ['cargo test -p bistre-core', 'git status'],
        });
      await withShell(tester, gw: gw, (s) async {
        await _seedMcpAndSandbox(s.controller);
        final focus = FocusNode();
        addTearDown(focus.dispose);
        const approval = ToolActivityEntry(
          id: 'call_a11y',
          toolName: 'shell',
          summary: 'Run tests',
          status: 'awaiting_approval',
          riskTier: 'tier2_destructive',
          argumentsJson: '{"command":"git status"}',
        );

        final matrix = <(String, BistreThemeData, TextDirection, double, bool)>[
          (
            'day',
            BistreThemeData.resolve(isDark: false),
            TextDirection.ltr,
            1.0,
            false,
          ),
          (
            'sepia',
            BistreThemeData.resolve(isDark: false, themeId: 'deep_sepia'),
            TextDirection.ltr,
            1.0,
            false,
          ),
          (
            'night',
            BistreThemeData.resolve(isDark: true, themeId: 'night'),
            TextDirection.ltr,
            1.0,
            false,
          ),
          (
            'oled',
            BistreThemeData.resolve(isDark: true, themeId: 'pure_black'),
            TextDirection.ltr,
            1.0,
            false,
          ),
          (
            'hc_ar_200',
            BistreThemeData.resolve(
              isDark: false,
              highContrast: true,
              reducedEffects: true,
            ),
            TextDirection.rtl,
            2.0,
            true,
          ),
        ];

        tester.view
          ..physicalSize = const Size(320, 740)
          ..devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        for (final (_, theme, dir, scale, reduceMotion) in matrix) {
          s.l10n.setLocale(dir == TextDirection.rtl ? 'ar' : 'vi');
          await tester.pumpWidget(
            _wrapEnv(
              tester,
              s.l10n,
              bistreColumn([
                McpDirectoryWorkspace(
                  controller: s.controller,
                  outcomes: _sampleOutcomes(),
                  discoveringBusy: false,
                  registryOpen: false,
                  addBtnFocus: focus,
                  onOpenAdd: () {},
                  onToggleRegistry: () {},
                  onDiscoverServer: (_) {},
                ),
                const ToolApprovalPreview(entry: approval, compact: true),
                ToolApprovalControls(
                  entry: approval,
                  onToolApproval: (id, d, {feedback, saveAllowlist = false}) {},
                ),
                ShellPrefixAllowlistCard(controller: s.controller),
              ], spacing: 12),
              theme: theme,
              direction: dir,
              textScale: scale,
              disableAnimations: reduceMotion,
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }
      });
    },
  );

  testWidgets(
    'MCP inspector desktop permission dropdowns share uniform width and left/right edges alongside centered header controls',
    (tester) => _assertMcpDropdownAndHeaderAlignment(
      tester,
      physicalSize: const Size(1920, 1080),
      dpr: 1.5,
      expectCopyVisibleAtRest: false,
    ),
  );

  testWidgets(
    'MCP inspector mobile permission dropdowns share uniform width and left/right edges alongside centered header controls',
    (tester) => _assertMcpDropdownAndHeaderAlignment(
      tester,
      physicalSize: const Size(1080, 2340),
      dpr: 3.0,
      expectCopyVisibleAtRest: true,
    ),
  );
}

Future<void> _assertMcpDropdownAndHeaderAlignment(
  WidgetTester tester, {
  required Size physicalSize,
  required double dpr,
  required bool expectCopyVisibleAtRest,
}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  await withShell(tester, gw: gw, (s) async {
    await _seedMcpAndSandbox(s.controller);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    tester.view
      ..physicalSize = physicalSize
      ..devicePixelRatio = dpr;
    addTearDown(tester.view.reset);

    const outcomes = <String, McpDiscoveryOutcome>{
      'srv_fs': (
        report: EngineMcpDiscoveryReport(
          negotiatedProtocol: '2025-03-26',
          toolNames: <String>[
            'read_file',
            'write_file',
            'delete_file',
            'list_dir',
          ],
        ),
        failure: null,
      ),
    };

    await tester.pumpWidget(
      _wrapEnv(
        tester,
        s.l10n,
        ViewportLayoutScope(
          child: McpDirectoryWorkspace(
            controller: s.controller,
            outcomes: outcomes,
            discoveringBusy: false,
            registryOpen: false,
            addBtnFocus: focus,
            onOpenAdd: () {},
            onToggleRegistry: () {},
            onDiscoverServer: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('mcp_list_row_srv_fs')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mcp_tools_toggle_srv_fs')));
    await tester.pumpAndSettle();

    final swRect = tester.getRect(
      find.byKey(const ValueKey('mcp_enabled_srv_fs')),
    );
    final refreshRect = tester.getRect(
      find.widgetWithText(EngravedButton, 'Refresh tools').first,
    );
    final removeRect = tester.getRect(
      find.byKey(const ValueKey<String>('mcp_remove_srv_fs')),
    );
    expect(
      (swRect.center.dy - refreshRect.center.dy).abs(),
      lessThanOrEqualTo(1.5),
    );
    expect(
      (swRect.center.dy - removeRect.center.dy).abs(),
      lessThanOrEqualTo(1.5),
    );
    if (expectCopyVisibleAtRest) {
      final copyRect = tester.getRect(
        find.byKey(const ValueKey<String>('mcp_copy_endpoint_srv_fs')),
      );
      expect(
        (swRect.center.dy - copyRect.center.dy).abs(),
        lessThanOrEqualTo(1.5),
      );
    }

    // Default permission (`Inherit (Ask)`) and all four tool states (`Allow`,
    // `Ask`, `Off`, `Inherit (Ask)`) form one crisp vertical column.
    final serverPermRect = tester.getRect(
      find.byKey(const ValueKey('mcp_server_perm_srv_fs')),
    );
    for (final tool in const [
      'read_file',
      'write_file',
      'delete_file',
      'list_dir',
    ]) {
      final rect = tester.getRect(
        find.byKey(ValueKey('mcp_tool_perm_srv_fs_$tool')),
      );
      expect((rect.width - serverPermRect.width).abs(), lessThanOrEqualTo(1.0));
      expect((rect.left - serverPermRect.left).abs(), lessThanOrEqualTo(1.0));
      expect((rect.right - serverPermRect.right).abs(), lessThanOrEqualTo(1.0));
    }
    expect(tester.takeException(), isNull);
  });
}
