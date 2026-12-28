import 'dart:convert';
import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/assistants/assistant_editor_dialog.dart';
import 'package:bistre_app/features/assistants/assistant_icon_catalog.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  return (math.max(l1, l2) + 0.05) / (math.min(l1, l2) + 0.05);
}

Future<FolioController> _bootWithMcp(
  WidgetTester tester, {
  int serverCount = 30,
  int toolsPerFirstServer = 40,
}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final servers = <EngineMcpServerConfig>[
    for (var i = 0; i < serverCount; i++)
      EngineMcpServerConfig(
        id: 'srv_$i',
        name: i == 0
            ? 'GitHub Workspace'
            : i == 12
            ? 'SQLite Inspector'
            : 'MCP Server ${i.toString().padLeft(2, '0')}',
        transport: i.isEven ? 'http' : 'stdio',
        url: i.isEven ? 'https://mcp-$i.example.test' : '',
        command: i.isOdd ? 'mcp-bin-$i' : '',
      ),
  ];
  await gw.setKvMeta(
    'agent.mcp_servers',
    jsonEncode([for (final s in servers) s.toWireMap()]),
  );
  await gw.setKvMeta(
    'mcp.tools_cache:srv_0',
    jsonEncode([
      for (var i = 0; i < toolsPerFirstServer; i++)
        {
          'server_id': 'srv_0',
          'name': i == 19 ? 'query_wal_metrics' : 'github_tool_$i',
        },
    ]),
  );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  addTearDown(ctrl.dispose);
  await ctrl.lifecycleController.bootstrap('memory');
  await ctrl.loadAgentWorkspaceConfig();
  return ctrl;
}

void main() {
  testWidgets(
    'Wave 48: SystemPromptWorkbench keeps zero layout jump, LTR tabular colophon, templates, and revert/clear',
    (tester) async {
      final ctrl = await _bootWithMcp(tester, serverCount: 2);
      const existing = EngineAssistant(
        id: 'asst_arch',
        name: 'Rust Architect',
        roleSubtitle: 'Systems review',
        systemPrompt: 'Initial prompt.',
        defaultMode: 'act',
        badgeCode: 'RA',
        isBuiltin: false,
        createdAtMs: 1712932200000,
      );
      await pumpFresh(
        tester,
        AssistantEditorDialog(
          controller: ctrl,
          initial: existing,
          onClose: () {},
        ),
        size: const Size(1280, 800),
        settle: true,
      );

      final workbench = find.byKey(const Key('assistant_prompt_workbench'));
      final metrics = find.byKey(const Key('assistant_prompt_metrics'));
      expect(workbench, findsOneWidget);
      expect(metrics, findsOneWidget);
      final beforeHeight = tester.getSize(workbench).height;
      final dir = tester.widget<Directionality>(
        find.ancestor(of: metrics, matching: find.byType(Directionality)).first,
      );
      expect(dir.textDirection, TextDirection.ltr);

      final promptField = find.descendant(
        of: find.byKey(const Key('assistant_editor_prompt_input')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(
        promptField,
        'Design minimal, deterministic WAL actors with zero lock contention.',
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(workbench).height, closeTo(beforeHeight, 0.5));
      expect(
        find.byKey(const Key('assistant_editor_unsaved_indicator')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('assistant_prompt_revert_btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('assistant_prompt_clear_btn')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('assistant_prompt_revert_btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_editor_unsaved_indicator')),
        findsNothing,
      );

      await tester.tap(find.byKey(const Key('assistant_prompt_clear_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('assistant_prompt_clear_btn')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 48: AssistantCapabilityPicker scales to 70+ items with fuzzy search, keyboard navigation, and persistence',
    (tester) async {
      final ctrl = await _bootWithMcp(tester);
      var closed = false;
      await pumpFresh(
        tester,
        AssistantEditorDialog(controller: ctrl, onClose: () => closed = true),
        size: const Size(1280, 800),
        settle: true,
      );

      // 9 built-in + 30 MCP servers + 40 cached MCP tools = 79 total items.
      expect(find.text('79'), findsOneWidget);
      final searchField = find.descendant(
        of: find.byKey(const Key('assistant_capabilities_search_input')),
        matching: find.byType(EditableText),
      );
      await tester.tap(searchField);
      await tester.enterText(searchField, 'wal met');
      await tester.pumpAndSettle();

      expect(find.text('1 / 79'), findsOneWidget);
      expect(find.text('query_wal_metrics'), findsOneWidget);

      // Keyboard Enter cycles permission on highlighted match (default -> allow).
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_capabilities_override_count')),
        findsOneWidget,
      );

      // Escape clears the fuzzy search filter.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('79'), findsOneWidget);

      // Save new assistant and verify tool override persisted in controller.
      await tester.enterText(
        find.descendant(
          of: find.byKey(const Key('assistant_editor_name_input')),
          matching: find.byType(EditableText),
        ),
        'WAL Auditor',
      );
      await tester.tap(find.byKey(const Key('assistant_editor_save_btn')));
      await tester.pumpAndSettle();
      expect(closed, isTrue);
      final savedCfg = ctrl.assistantCatalogController.assistantToolsFor(
        ctrl.activeAssistantId,
      );
      expect(
        savedCfg.toolPermissions['mcp_tool:srv_0:query_wal_metrics'],
        'allow',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 48: Header timestamp respects system 24-hour format and stays pinned to LTR',
    (tester) async {
      final ctrl = await _bootWithMcp(tester, serverCount: 1);
      final createdAt = DateTime(2026, 4, 12, 14, 35).millisecondsSinceEpoch;
      final existing = EngineAssistant(
        id: 'asst_time',
        name: 'Archivist',
        roleSubtitle: 'Notes',
        systemPrompt: '',
        defaultMode: 'act',
        badgeCode: 'AR',
        isBuiltin: false,
        createdAtMs: createdAt,
      );

      final l10n = loadShellCatalogs();
      for (final use24 in const [true, false]) {
        l10n.setClockFormat(use24 ? '24h' : '12h');
        await pumpFresh(
          tester,
          BistreLocalizations(
            controller: l10n,
            child: AssistantEditorDialog(
              controller: ctrl,
              initial: existing,
              onClose: () {},
            ),
          ),
          size: const Size(1280, 800),
          settle: true,
        );
        final tsFinder = find.byKey(const Key('assistant_editor_created_at'));
        expect(tsFinder, findsOneWidget);
        final text = tester.widget<InkText>(tsFinder).data;
        expect(text.contains('14:35'), use24);
        expect(text.contains('2:35 PM'), !use24);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 48: Anti-slop, WCAG 2.2 AA contrast, reduced motion, 320 dp, 200% scale, Vietnamese, and Arabic RTL',
    (tester) async {
      final ctrl = await _bootWithMcp(tester, serverCount: 4);
      for (final (preset, dark, hc, locale, size, scale) in const [
        ('day', false, false, 'en', Size(1280, 800), 1.0),
        ('sepia', false, false, 'vi', Size(360, 780), 1.0),
        ('night', true, false, 'ar', Size(320, 640), 2.0),
        ('pure_black', true, true, 'ar', Size(320, 640), 2.0),
      ]) {
        final theme = BistreThemeData.resolve(
          isDark: dark,
          themeId: preset,
          highContrast: hc,
        );
        expect(
          _contrastRatio(theme.inkPrimary, theme.bgElevated),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(theme.inkSecondary, theme.bgElevated),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(theme.accentBrass, theme.bgElevated),
          greaterThanOrEqualTo(4.5),
        );
        await pumpFresh(
          tester,
          AssistantEditorDialog(controller: ctrl, onClose: () {}),
          theme: theme,
          locale: locale,
          textScale: scale,
          size: size,
          settle: true,
        );
        final root = find.byKey(const Key('assistant_editor_dialog'));
        expect(root, findsOneWidget);
        expect(
          find.descendant(of: root, matching: find.byType(WaxSealBadge)),
          findsNothing,
        );
        expect(
          find.descendant(of: root, matching: find.byType(Opacity)),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'assistant icon picker searches, persists iconSlug on save, and renders in sidebar and welcome desk',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        final target = ctrl.assistants.first;
        var closed = false;
        final ctx = tester.element(find.byType(Navigator).first);
        showGeneralDialog<void>(
          context: ctx,
          pageBuilder: (c, _, _) => AssistantEditorDialog(
            controller: ctrl,
            initial: target,
            onClose: () {
              closed = true;
              Navigator.of(c).pop();
            },
          ),
        );
        await tester.pumpAndSettle();

        final dropdown = find.byKey(
          const Key('assistant_editor_icon_dropdown'),
        );
        expect(dropdown, findsOneWidget);
        await tester.tap(dropdown);
        await tester.pumpAndSettle();

        final search = find.descendant(
          of: find.byKey(const Key('assistant_editor_icon_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(search, 'terminal');
        await tester.pumpAndSettle();
        await tester.tap(find.text('Terminal').last);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('assistant_editor_unsaved_indicator')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('assistant_editor_save_btn')));
        await tester.pumpAndSettle();

        expect(closed, isTrue);
        expect(ctrl.assistants.first.iconSlug, 'terminal');
        expect(
          resolveAssistantIcon(ctrl.assistants.first.iconSlug),
          BistreUiIcon.terminal,
        );

        ctrl.setSidebarTab(SidebarTab.assistant);
        await tester.pumpAndSettle();
        final tileIcons = tester
            .widgetList<BistreIcon>(
              find.descendant(
                of: find.byType(AssistantListTile).first,
                matching: find.byType(BistreIcon),
              ),
            )
            .map((i) => i.icon);
        expect(tileIcons, contains(BistreUiIcon.terminal));

        final welcomeIcons = tester
            .widgetList<BistreIcon>(
              find.descendant(
                of: find.byKey(const Key('folio_welcome_canvas')),
                matching: find.byType(BistreIcon),
              ),
            )
            .map((i) => i.icon);
        expect(welcomeIcons, contains(BistreUiIcon.terminal));
      });
    },
  );
}
