import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/shared_memory_section.dart';
import 'package:bistre_app/features/settings/agent/shared_schedule_section.dart';
import 'package:bistre_app/features/settings/shell/updates_storage_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

const String _wave8SampleDiff = '''
--- a/src/wal.rs
+++ b/src/wal.rs
@@ -1,3 +1,4 @@
 pub fn configure_wal() {
-    let mode = "NORMAL";
+    let mode = "FULL";
+    let checkpoint = 1000;
 }
''';

void registerWave8SettingsConflictToastCraftCases() {
  testWidgets(
    'Wave 8 Agent MCP empty state renders in LTR and RTL and aligns CTA to trailing end',
    (tester) async {
      for (final locale in const <String>['en', 'ar']) {
        final shell = await ShellHarness.pump(tester, locale: locale);
        shell.controller.openSettingsAt(SettingsTab.agent, sectionKey: 'mcp');
        await tester.pumpAndSettle();

        expect(find.byType(AgentToolsSettingsView), findsOneWidget);
        expect(
          find.byKey(const Key('mcp_servers_empty_state')),
          findsOneWidget,
        );
        expect(
          find.text(shell.t(L10nKey.settingsAgentMcpEmptyTitle)),
          findsOneWidget,
        );

        final viewRect = tester.getRect(find.byType(AgentToolsSettingsView));
        final addRect = tester.getRect(
          find.byKey(const Key('mcp_add_open_btn')),
        );
        if (locale == 'en') {
          expect(addRect.center.dx, lessThan(viewRect.center.dx));
        } else {
          expect(addRect.center.dx, greaterThan(viewRect.center.dx));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await shell.dispose();
      }
    },
  );

  testWidgets(
    'Wave 8 Schedules searchable vertical preset dropdown filters with fuzzy search, populates schedule field, and aligns Add schedule to trailing end',
    (tester) async {
      for (final locale in const <String>['en', 'ar']) {
        final shell = await ShellHarness.pump(tester, locale: locale);
        shell.controller.openSettingsAt(
          SettingsTab.agent,
          sectionKey: 'schedules',
        );
        await tester.pumpAndSettle();

        expect(find.byType(SharedScheduleList), findsOneWidget);
        expect(find.byKey(const Key('schedule_preset_dropdown')), findsNothing);
        await tester.tap(find.byKey(const Key('schedule_add_open_btn')));
        await tester.pumpAndSettle();
        expect(
          find.text(shell.t(L10nKey.automationsScheduleHint)),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('schedule_preset_dropdown')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('schedule_preset_dropdown')));
        await tester.pumpAndSettle();

        final searchInput = find.byKey(
          const Key('schedule_preset_search_input'),
        );
        expect(searchInput, findsOneWidget);
        await tester.enterText(searchInput, '1-5');
        await tester.pumpAndSettle();
        await tester.tap(find.text(shell.t(L10nKey.automationsPresetWeekdays)));
        await tester.pumpAndSettle();
        expect(find.text('0 9 * * 1-5'), findsOneWidget);

        final listRect = tester.getRect(find.byType(SharedScheduleList));
        final addRect = tester.getRect(
          find.byKey(const Key('schedule_add_btn')),
        );
        if (locale == 'en') {
          expect(addRect.center.dx, greaterThan(listRect.center.dx));
        } else {
          expect(addRect.center.dx, lessThan(listRect.center.dx));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await shell.dispose();
      }
    },
  );

  testWidgets(
    'Wave 8 Saved memory shows crafted empty state when empty and count header + pinned badge when populated',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      await pumpThemed(
        tester,
        SharedMemoryList(
          controller: shell.controller,
          entries: const <EngineMemoryEntry>[],
          placeholder: shell.t(L10nKey.memoryAddPlaceholder),
          emptyMessage: shell.t(L10nKey.memoryEmpty),
          withDividers: true,
          divideInput: true,
        ),
        withOverlay: false,
        settle: true,
      );
      expect(find.byKey(const Key('memory_empty_state')), findsOneWidget);
      expect(find.text(shell.t(L10nKey.memoryEmptyHint)), findsOneWidget);

      await pumpThemed(
        tester,
        SharedMemoryList(
          controller: shell.controller,
          entries: const <EngineMemoryEntry>[
            EngineMemoryEntry(
              id: 'm1',
              key: 'pref_rust',
              content: 'Prefer concise Rust solutions.',
              scope: 'global',
              scopeId: 'default',
              pinned: true,
              updatedAtMs: 1,
            ),
          ],
          placeholder: shell.t(L10nKey.memoryAddPlaceholder),
          emptyMessage: shell.t(L10nKey.memoryEmpty),
          withDividers: true,
          divideInput: true,
        ),
        withOverlay: false,
        settle: true,
      );
      expect(find.byKey(const Key('memory_saved_count')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('memory_pinned_row_m1')),
        findsOneWidget,
      );
      expect(find.text(shell.t(L10nKey.memoryPinnedBadge)), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await shell.dispose();
    },
  );

  testWidgets(
    'Wave 8 Data/Storage renders inset monospace path pill with copy button and dangerHint destructive controls',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      shell.controller.openSettingsAt(SettingsTab.data, sectionKey: 'storage');
      await tester.pumpAndSettle();

      expect(find.byType(UpdatesStorageSettingsView), findsOneWidget);
      expect(find.byKey(const Key('storage_data_dir_pill')), findsOneWidget);
      expect(find.byKey(const Key('storage_data_dir_copy')), findsOneWidget);

      final dangerButtons = tester
          .widgetList<BistreTwoPressConfirmButton>(
            find.byType(BistreTwoPressConfirmButton),
          )
          .where((b) => b.dangerHint)
          .toList();
      expect(dangerButtons.length, greaterThanOrEqualTo(2));

      String? copiedText;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map?)?['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final copyBtn = find.byKey(const Key('storage_data_dir_copy'));
      await tester.ensureVisible(copyBtn);
      await tester.pump();
      await tester.tap(copyBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(copiedText, isNotNull);
      expect(copiedText, isNotEmpty);
      expect(shell.controller.toast.value?.key, L10nKey.toastCopied);
      expect(find.byType(FolioToastBanner), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpWidget(const SizedBox.shrink());
      await shell.dispose();
    },
  );

  testWidgets(
    'Wave 8 SubagentConflictSheet renders inside borderless DiffReviewWorkbench without nested cards or raw /tmp path',
    (tester) async {
      const details = SubagentConflictDetails(
        subRunId: 'run-w8',
        unifiedDiff: _wave8SampleDiff,
        filesChanged: <String>['src/wal.rs'],
        testStatus: 'conflict_preserved',
        worktreePath: '/tmp/bistre-wt-w8',
      );
      await pumpThemed(
        tester,
        SubagentConflictSheet(
          details: details,
          onApply: () async => const EngineWorktreeConflictResult(
            subRunId: 'run-w8',
            status: 'applied',
            applied: true,
            discarded: false,
            message: '',
          ),
          onInspect: () {},
          onContinueToResolve: () async {},
          onDiscardAndGc: () async {},
          onClose: () {},
        ),
        settle: true,
      );

      expect(
        find.byKey(const Key('subagent_conflict_summary_card')),
        findsNothing,
      );
      expect(find.textContaining('/tmp/bistre-wt-w8'), findsNothing);
      expect(
        find.byKey(const Key('subagent_conflict_copy_diag')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('subagent_conflict_file_rail')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(SubagentConflictSheet),
          matching: find.byType(FolioSurface),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('workbench_header_meta')),
          matching: find.text('\u00B7'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('workbench_header_utilities')),
          matching: find.byKey(const Key('subagent_conflict_inspect')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('workbench_header_utilities')),
          matching: find.byKey(const Key('subagent_conflict_copy_diag')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('workbench_footer_leading')),
          matching: find.byKey(const Key('subagent_conflict_discard')),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey<String>('workbench_footer_trailing')),
          matching: find.byKey(const Key('subagent_conflict_inspect')),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 8 FolioToastBanner anchors at bottom-center with GPU Slide+Fade entrance/exit and honors disableAnimations',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      shell.controller.showToast(
        L10nKey.toastSettingsSaved,
        tone: ToastTone.ok,
        duration: const Duration(seconds: 30),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 64));

      expect(find.byType(FolioToastBanner), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(FolioToastBanner),
          matching: find.byType(SlideTransition),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(FolioToastBanner),
          matching: find.byType(FadeTransition),
        ),
        findsOneWidget,
      );
      expect(find.byType(Opacity), findsNothing);

      await tester.pump(const Duration(milliseconds: 120));
      final toastRect = tester.getRect(
        find.byKey(const Key('folio_toast_surface')),
      );
      expect(toastRect.top, greaterThan(400));

      shell.controller.dismissToast();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      expect(find.byType(FolioToastBanner), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byType(FolioToastBanner), findsNothing);

      await pumpThemed(
        tester,
        const MediaQuery(
          data: MediaQueryData(size: Size(320, 640), disableAnimations: true),
          child: FolioToastBanner(message: 'Settings saved'),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        locale: 'vi',
        theme: BistreThemeData.resolve(isDark: false, highContrast: true),
        withOverlay: false,
      );
      expect(find.byKey(const Key('folio_toast_surface')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await shell.dispose();
    },
  );
}
