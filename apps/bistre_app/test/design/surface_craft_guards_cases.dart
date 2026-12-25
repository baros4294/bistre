import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart'
    show ComposerCircleAction;
import 'package:bistre_app/features/chat/timeline/tool_approval_controls.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

const String _sampleDiff = '''
--- a/src/lib.rs
+++ b/src/lib.rs
@@ -1,3 +1,4 @@
 pub fn greet() {
-    println!("old");
+    println!("new");
+    println!("extra");
 }
''';

void registerSurfaceCraftGuards() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'First-run setup card centers cleanly without stray intro across sizes and RTL',
    (tester) async {
      final cases = <(Size, double, String)>[
        (const Size(1280, 820), 1.0, 'en'),
        (const Size(320, 640), 1.0, 'en'),
        (const Size(390, 844), 2.0, 'en'),
        (const Size(1280, 820), 1.0, 'ar'),
      ];
      for (final (size, scale, locale) in cases) {
        final gw = RecordingStubGateway();
        final shell = await ShellHarness.pump(
          tester,
          gateway: gw,
          layout: size.width < 720 ? ShellLayout.phone : ShellLayout.desktop,
          textScale: scale,
          locale: locale,
        );
        configureTestView(tester, size, textScale: scale);
        await tester.pumpAndSettle();

        final card = find.byKey(const ValueKey<String>('first_run_setup_card'));
        expect(card, findsOneWidget);
        expect(find.text(shell.t(L10nKey.chatEmptyIntro)), findsNothing);
        if (size.width >= 1200) {
          final rect = tester.getRect(card);
          expect(rect.width, lessThanOrEqualTo(620.5));
        }
        expect(tester.takeException(), isNull);
        await shell.dispose();
      }
    },
  );

  testWidgets(
    'Quick Ask uses plain General scope copy and elevated circular composer',
    (tester) async {
      final l10n = loadShellCatalogs();
      for (final locale in const <String>['en', 'vi', 'ar']) {
        l10n.setLocale(locale);
        final scopeLabel = l10n.t(L10nKey.quickAskContextLoose);
        expect(scopeLabel, isNotEmpty);
        expect(scopeLabel.toLowerCase(), isNot('loose'));
        expect(scopeLabel, isNot(contains('&')));
      }
      l10n.setLocale('en');
      expect(l10n.t(L10nKey.quickAskContextLoose), 'General');

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
        isDevEnvironment: true,
      );
      await ctrl.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpFresh(
        tester,
        QuickAskScreen(controller: ctrl),
        size: const Size(680, 480),
        settle: true,
      );
      expect(
        find.byKey(const ValueKey<String>('quick_ask_composer_sheet')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('quick_ask_send_button')),
        findsOneWidget,
      );
      expect(find.byType(ComposerCircleAction), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Tool approval bar stays single-row on desktop and wraps cleanly on narrow',
    (tester) async {
      final l10n = loadShellCatalogs();
      const entry = ToolActivityEntry(
        id: 'call-1',
        toolName: 'edit_file',
        summary: 'Edit src/lib.rs',
        argumentsJson: '{"path":"src/lib.rs"}',
        status: 'awaiting_approval',
      );
      Widget buildBar() => ToolApprovalControls(
        entry: entry,
        onApproveOnce: (_) {},
        onApproveChat: (_) {},
        onDeny: (_) {},
        onStop: (_) {},
      );

      await pumpFresh(
        tester,
        Center(child: SizedBox(width: 760, child: buildBar())),
        size: const Size(1280, 400),
        settle: true,
      );
      final labels = <String>[
        l10n.t(L10nKey.toolApproveOnce),
        l10n.t(L10nKey.toolApproveChat),
        l10n.t(L10nKey.toolComment),
        l10n.t(L10nKey.toolDeny),
        l10n.t(L10nKey.toolStop),
      ];
      final tops = labels.map((l) => tester.getTopLeft(find.text(l)).dy);
      final firstTop = tops.first;
      for (final y in tops) {
        expect((y - firstTop).abs(), lessThanOrEqualTo(1.5));
      }

      await pumpFresh(
        tester,
        Center(child: SizedBox(width: 280, child: buildBar())),
        size: const Size(320, 640),
        textScale: 2.0,
        settle: true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Shared ToolDiffViewer header places mode toggle inline without overlap',
    (tester) async {
      await pumpFresh(
        tester,
        const Center(
          child: SizedBox(
            width: 680,
            child: ToolDiffViewer(diffText: _sampleDiff, callId: 'diff-1'),
          ),
        ),
        size: const Size(900, 500),
        settle: true,
      );

      final header = find.byKey(const ValueKey<String>('tool_diff_header'));
      final toggle = find.byKey(
        const ValueKey<String>('tool_diff_mode_toggle'),
      );
      expect(header, findsOneWidget);
      expect(find.descendant(of: header, matching: toggle), findsOneWidget);
      final headerRect = tester.getRect(header);
      final toggleRect = tester.getRect(toggle);
      expect(toggleRect.top, greaterThanOrEqualTo(headerRect.top));
      expect(toggleRect.bottom, lessThanOrEqualTo(headerRect.bottom));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Spending limit recovery bar hides custom input until toggled and omits copy details',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final l10n = loadShellCatalogs();
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
        isDevEnvironment: true,
      );
      await ctrl.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpFresh(
        tester,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ComposerNotice(controller: ctrl),
        ),
        size: const Size(900, 320),
        settle: true,
      );
      gw.emit(const DiagnosticRaisedEvent(key: 'diag.wallet.ceiling_exceeded'));
      await tester.pumpAndSettle();

      expect(find.text(l10n.t(L10nKey.chatFixCopyDetails)), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('wallet_bump_preset_1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('wallet_bump_custom_toggle')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('wallet_bump_custom_input')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('wallet_bump_custom_toggle')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('wallet_bump_custom_input')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('wallet_bump_apply')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Subagent copy removes jargon and conflict sheet integrates diff header',
    (tester) async {
      final l10n = loadShellCatalogs();
      for (final locale in const <String>['en', 'vi', 'ar']) {
        l10n.setLocale(locale);
        expect(
          l10n.t(L10nKey.subagentHeldByOrchestrator).toLowerCase(),
          isNot(contains('orchestrator')),
        );
        expect(
          l10n.t(L10nKey.subagentConflictWorktreePath).toLowerCase(),
          isNot(contains('worktree')),
        );
        expect(l10n.t(L10nKey.subagentConflictTitle), isNot(contains('&')));
      }

      const details = SubagentConflictDetails(
        subRunId: 'run-1',
        unifiedDiff: _sampleDiff,
        filesChanged: <String>['src/lib.rs'],
        testStatus: 'passed',
        worktreePath: '/repo/.bistre/wt/run-1',
      );
      await pumpFresh(
        tester,
        SubagentConflictSheet(
          details: details,
          onApply: () async => const EngineWorktreeConflictResult(
            subRunId: 'run-1',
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
        find.byKey(const ValueKey<String>('tool_diff_header')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('tool_diff_mode_toggle')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
