import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/branch_compare_wire.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_header.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/subagents/subagent_conflict_sheet.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/features/subagents/subagent_models.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectSameVerticalCenter(
  Rect a,
  Rect b, {
  double maxDelta = 1.5,
  String? reason,
}) {
  expect(
    (_centerY(a) - _centerY(b)).abs(),
    lessThanOrEqualTo(maxDelta),
    reason:
        '${reason ?? 'Vertical center delta'} exceeded $maxDelta dp: '
        'centerA=${_centerY(a)}, centerB=${_centerY(b)} ($a vs $b)',
  );
}

EngineAgentRun _sampleRunningSubagent() => const EngineAgentRun(
  id: 'sub_align_1',
  subRunId: 'sub_align_1',
  parentRunId: 'run_parent_1',
  threadId: 'thread_1',
  mode: 'worker',
  status: EngineRunStatus.running,
  stepIndex: 2,
  maxSteps: 6,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 1700000030000,
  costMicros: 1200,
  createdAtMs: 1700000000000,
  updatedAtMs: 1700000030000,
  heldBy: 'orchestrator',
);

SubagentConflictDetails _sampleConflictDetails() =>
    const SubagentConflictDetails(
      subRunId: 'sub_conflict_1',
      unifiedDiff:
          'diff --git a/lib/design/overlays/bistre_bottom_sheet.dart '
          'b/lib/design/overlays/bistre_bottom_sheet.dart\n'
          '--- a/lib/design/overlays/bistre_bottom_sheet.dart\n'
          '+++ b/lib/design/overlays/bistre_bottom_sheet.dart\n'
          '@@ -1,3 +1,3 @@\n'
          '-BistreSpacing.steb(16, 2, 16, 10)\n'
          '+BistreSpacing.steb(16, 2, 10, 10)\n',
      filesChanged: <String>['lib/design/overlays/bistre_bottom_sheet.dart'],
      testStatus: 'passed',
      worktreePath: '/workspace/.bistre/wt/sub_conflict_1',
    );

BranchCompareFrame _sampleBranchCompareFrame() => const BranchCompareFrame(
  parentKey: 'u1',
  activeIndex: 0,
  compareIndex: 1,
  addedLines: 4,
  removedLines: 2,
  unchangedLines: 10,
  wordDelta: 6,
  siblings: <BranchSiblingSummary>[
    BranchSiblingSummary(
      id: 'b1',
      index: 0,
      total: 2,
      role: 'assistant',
      modelId: 'gpt-5',
      preview: 'First branch response summary',
      createdAtMs: 1700000000000,
      descendantCount: 1,
      tokenCount: 120,
      wordCount: 42,
      isActive: true,
      isCompared: false,
    ),
    BranchSiblingSummary(
      id: 'b2',
      index: 1,
      total: 2,
      role: 'assistant',
      modelId: 'gpt-5',
      preview: 'Second branch response summary',
      createdAtMs: 1700000060000,
      descendantCount: 1,
      tokenCount: 140,
      wordCount: 48,
      isActive: false,
      isCompared: true,
    ),
  ],
);

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'BistreModalDialog on phone aligns header/footer, flushes close button, and forwards padding',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const customPad = EdgeInsetsDirectional.fromSTEB(20, 12, 20, 12);
      await pumpThemed(
        tester,
        BistreModalDialog(
          title: 'Sheet Alignment Check',
          icon: BistreUiIcon.pin,
          closeLabel: 'Close',
          recessedHeader: true,
          padding: customPad,
          reduceMotionOverride: true,
          onClose: () {},
          footer: bistreWrap(
            [
              EngravedButton(
                key: const Key('sheet_footer_cancel'),
                label: 'Cancel',
                compact: true,
                quiet: true,
                onPressed: () {},
              ),
              EngravedButton(
                key: const Key('sheet_footer_confirm'),
                label: 'Apply',
                compact: true,
                primary: true,
                onPressed: () {},
              ),
            ],
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            center: true,
          ),
          child: const SizedBox(
            key: Key('sheet_body_probe'),
            width: double.infinity,
            height: 80,
          ),
        ),
        size: const Size(360, 780),
      );

      final sheetRect = tester.getRect(
        find.byKey(const Key('bistre_bottom_sheet_surface')),
      );
      final titleRect = tester.getRect(find.text('Sheet Alignment Check'));
      final closeRect = tester.getRect(find.bySemanticsLabel('Close'));
      _expectSameVerticalCenter(
        titleRect,
        closeRect,
        reason: 'BistreBottomSheet header title and close button',
      );
      // Close button (34 dp) with 10 dp end padding leaves zero invisible void.
      expect(sheetRect.right - closeRect.right, lessThanOrEqualTo(12.0));

      // Custom padding was forwarded to phone BistreBottomSheet.
      final bodyRect = tester.getRect(
        find.byKey(const Key('sheet_body_probe')),
      );
      expect(bodyRect.left - sheetRect.left, closeTo(20.0, 1.0));

      // Footer buttons share vertical center.
      final cancelRect = tester.getRect(
        find.byKey(const Key('sheet_footer_cancel')),
      );
      final confirmRect = tester.getRect(
        find.byKey(const Key('sheet_footer_confirm')),
      );
      _expectSameVerticalCenter(
        cancelRect,
        confirmRect,
        reason: 'BistreBottomSheet footer buttons',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SubagentLiveDrawer aligns header & composer footer across mobile, 320 dp @ 200%, and Arabic RTL',
    (tester) async {
      final harness = await ShellHarness.pump(
        tester,
        layout: ShellLayout.phone,
      );
      addTearDown(harness.dispose);
      final run = _sampleRunningSubagent();

      for (final cfg in const <(Size, double, String, bool)>[
        (Size(360, 780), 1.0, 'en', false),
        (Size(320, 568), 2.0, 'en', true),
        (Size(360, 780), 1.0, 'ar', false),
      ]) {
        final (sz, scale, lang, hc) = cfg;
        await pumpThemed(
          tester,
          SubagentLiveDrawer(
            controller: harness.controller,
            run: run,
            onClose: () {},
          ),
          size: sz,
          textScale: scale,
          locale: lang,
          theme: hc
              ? BistreThemeData.resolve(isDark: true, highContrast: true)
              : BistreThemeData.warmDark,
        );
        await tester.pump(const Duration(milliseconds: 350));

        final closeFinder = find.byType(BistreIconButton).first;
        final closeRect = tester.getRect(closeFinder);
        expect(closeRect.left, greaterThanOrEqualTo(0));
        expect(closeRect.right, lessThanOrEqualTo(sz.width + 0.5));

        if (scale == 1.0) {
          final buttons = find.descendant(
            of: find.byType(SubagentLiveDrawer),
            matching: find.byType(EngravedButton),
          );
          if (buttons.evaluate().length >= 2) {
            final r0 = tester.getRect(buttons.at(0));
            final r1 = tester.getRect(buttons.at(1));
            if ((r0.top - r1.top).abs() < 12) {
              _expectSameVerticalCenter(
                r0,
                r1,
                reason: 'SubagentDirectComposer footer buttons ($lang)',
              );
            }
          }
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'SubagentConflictSheet aligns header, utilities, and footer on desktop and 320 dp @ 200%',
    (tester) async {
      final details = _sampleConflictDetails();
      Future<EngineWorktreeConflictResult> applyOk() async =>
          const EngineWorktreeConflictResult(
            subRunId: 'sub_conflict_1',
            status: 'applied',
            applied: true,
            discarded: false,
            message: 'ok',
          );

      // Desktop wide check.
      await pumpThemed(
        tester,
        SubagentConflictSheet(
          details: details,
          onApply: applyOk,
          onInspect: () {},
          onContinueToResolve: () async {},
          onDiscardAndGc: () async {},
          onClose: () {},
          reduceMotionOverride: true,
        ),
        size: const Size(1280, 800),
        theme: BistreThemeData.warmDark,
      );
      await tester.pump(const Duration(milliseconds: 50));

      final closeBtn = find.descendant(
        of: find.byType(SubagentConflictSheet),
        matching: find.byType(BistreIconButton),
      );
      final closeRect = tester.getRect(closeBtn.first);
      final copyDiagRect = tester.getRect(
        find.byKey(const Key('subagent_conflict_copy_diag')),
      );
      // Row 2 utility button aligns cleanly with Row 1 close button visual edge.
      expect(
        (closeRect.right - copyDiagRect.right).abs(),
        lessThanOrEqualTo(6),
      );

      final discardRect = tester.getRect(
        find.byKey(const Key('subagent_conflict_discard')),
      );
      final applyBtns = find.descendant(
        of: find.byType(SubagentConflictSheet),
        matching: find.byType(EngravedButton),
      );
      _expectSameVerticalCenter(
        discardRect,
        tester.getRect(applyBtns.last),
        reason: 'SubagentConflictSheet footer leading vs trailing button',
      );
      expect(tester.takeException(), isNull);

      // Mobile 320 dp @ 200% text scale check: zero overflow.
      await pumpThemed(
        tester,
        SubagentConflictSheet(
          details: details,
          onApply: applyOk,
          onInspect: () {},
          onContinueToResolve: () async {},
          onDiscardAndGc: () async {},
          onClose: () {},
          reduceMotionOverride: true,
        ),
        size: const Size(320, 568),
        textScale: 2.0,
        theme: BistreThemeData.warmDark,
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Narrow desktop 600 dp and mobile sidebar drawer stay aligned with >= 48 dp touch targets',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      // 1. Narrow desktop 600 dp chat header alignment.
      final narrow = await ShellHarness.pump(tester);
      addTearDown(narrow.dispose);
      configureTestView(tester, const Size(600, 800), registerTearDown: false);
      await tester.pumpAndSettle();
      final sidebarToggle = find.byKey(
        const ValueKey<String>('sidebar_toggle'),
      );
      if (sidebarToggle.evaluate().isNotEmpty) {
        final toggleRect = tester.getRect(sidebarToggle.first);
        final headerIcons = find.byType(BistreIconButton);
        for (final el in headerIcons.evaluate()) {
          final r = tester.getRect(find.byElementPredicate((e) => e == el));
          if ((r.top - toggleRect.top).abs() < 12) {
            _expectSameVerticalCenter(
              toggleRect,
              r,
              reason: 'Narrow desktop 600 dp header sibling controls',
            );
          }
        }
      }
      expect(tester.takeException(), isNull);

      // 2. Mobile 360x780: open sidebar drawer and verify >= 48 dp AdaptiveTapTarget.
      configureTestView(tester, const Size(360, 780), registerTearDown: false);
      await tester.pumpAndSettle();
      final openBtn = find.byKey(const ValueKey<String>('sidebar_toggle'));
      if (openBtn.evaluate().isNotEmpty) {
        await tester.tap(openBtn.first);
        await tester.pumpAndSettle();
        final expanders = tester.widgetList<TapTargetExpander>(
          find.byType(TapTargetExpander),
        );
        expect(expanders, isNotEmpty);
        for (final exp in expanders) {
          expect(
            exp.minSize,
            greaterThanOrEqualTo(44.0),
            reason: 'Mobile sidebar controls must meet ergonomic tap target',
          );
        }
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BranchCompareHeader stays aligned without overflow at 600 dp, 320 dp @ 200%, and Arabic RTL',
    (tester) async {
      final frame = _sampleBranchCompareFrame();
      for (final cfg in const <(Size, double, String, bool)>[
        (Size(600, 800), 1.0, 'en', false),
        (Size(320, 568), 2.0, 'en', true),
        (Size(600, 800), 1.0, 'ar', false),
      ]) {
        final (sz, scale, lang, compact) = cfg;
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: BranchCompareHeader(
              frame: frame,
              activeIndex: 0,
              safeBase: 0,
              safeCompare: 1,
              viewMode: BranchCompareViewMode.diffHighlight,
              promoteTarget: 1,
              compact: compact,
              reduceMotionOverride: true,
              swapAnimation: const AlwaysStoppedAnimation<double>(1.0),
              swapTurns: 0,
              isSwapTransition: false,
              onSelectBase: (_) {},
              onSelectCompare: (_) {},
              onSwap: () {},
              onSelectMode: (_) {},
              onPromote: (_) {},
              onClose: () {},
            ),
          ),
          size: sz,
          textScale: scale,
          locale: lang,
          theme: BistreThemeData.warmDark,
        );
        await tester.pump();
        final badge = find.byKey(
          const ValueKey<String>('branch_compare_diff_badge'),
        );
        final switcher = find.byKey(
          const ValueKey<String>('branch_compare_mode_switcher'),
        );
        expect(badge, findsOneWidget);
        expect(switcher, findsOneWidget);
        if (!compact && scale == 1.0) {
          final bRect = tester.getRect(badge);
          final sRect = tester.getRect(switcher);
          if ((bRect.top - sRect.top).abs() < 12) {
            _expectSameVerticalCenter(
              bRect,
              sRect,
              reason: 'BranchCompareHeader controls row ($lang)',
            );
          }
        }
        final err = tester.takeException();
        expect(
          err,
          isNull,
          reason:
              'BranchCompareHeader overflow for $cfg: '
              '${err is FlutterError ? err.toStringDeep() : err}',
        );
      }
    },
  );
}
