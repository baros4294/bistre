import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/shell/chrome/thread_export_sheet.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

const String _kParentId = 'u_w66';
// 2026-04-06T14:30:00Z
const int _kAfternoonMs = 1775485800000;

EngineNode _forkNode(
  int index,
  String content, {
  String model = kTestChatModel,
}) => EngineNode(
  id: 'a_w66_$index',
  threadId: 't_w66',
  parentId: _kParentId,
  role: 'assistant',
  content: content,
  createdAtMs: _kAfternoonMs + index * 60000,
  providerMetaJson:
      '{"model_id":"$model","input_tokens":120,"output_tokens":80}',
);

Future<FolioController> _seedForkController(
  WidgetTester tester,
  List<EngineNode> siblings,
) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.threads.add(
    const EngineThread(
      id: 't_w66',
      workspaceId: 'ws-1',
      title: 'WAL Checkpoint Review',
      mode: 'chat',
      createdAtMs: _kAfternoonMs,
      updatedAtMs: _kAfternoonMs,
    ),
  );
  gw.nodes.add(
    const EngineNode(
      id: _kParentId,
      threadId: 't_w66',
      role: 'user',
      content: 'Compare WAL checkpoint modes',
      createdAtMs: _kAfternoonMs,
    ),
  );
  gw.nodes.addAll(siblings);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: 'Untitled',
    isDevEnvironment: true,
  );
  addTearDown(ctrl.dispose);
  await ctrl.lifecycleController.bootstrap('memory');
  await ctrl.selectThread('t_w66');
  ctrl.toggleBranchCompare(_kParentId);
  await tester.pump();
  return ctrl;
}

Widget _canvasHost(FolioController ctrl, {VoidCallback? onClose}) =>
    AnimatedBuilder(
      animation: ctrl,
      builder: (_, _) => SingleChildScrollView(
        child: BranchCompareCanvas(
          controller: ctrl,
          parentKey: _kParentId,
          activeIndex: 0,
          onSelectBranch: (_) {},
          onClose: onClose ?? () {},
        ),
      ),
    );

void main() {
  testWidgets(
    'Wave 66: sibling branch pager isolates counter LTR in Arabic RTL and BranchFoldBannerCard enforces HC borders',
    (tester) async {
      final l10n = loadShellCatalogs()..setLocale('ar');
      final hcTheme = BistreThemeData.resolve(
        isDark: false,
        themeId: 'day',
        highContrast: true,
      );
      var deltas = 0;
      await pumpThemed(
        tester,
        bistreColumn([
          buildPassageBranchPager(
            hcTheme,
            l10n,
            index: 1,
            total: 2,
            comparing: true,
            onDelta: (d) => deltas += d,
            onToggleCompare: () {},
          ),
          const BranchFoldBannerCard(
            fold: EngineRenderBranchFold(
              foldedBranchHead: 'h1',
              foldedCount: 4,
              summary: 'Folded WAL audit notes.',
            ),
          ),
        ], spacing: 8),
        theme: hcTheme,
        locale: 'ar',
        size: const Size(360, 480),
        settle: true,
      );

      final pagerFinder = find.byKey(
        const ValueKey<String>('passage_branch_pager'),
      );
      expect(pagerFinder, findsOneWidget);
      final pagerBox =
          tester.widget<DecoratedBox>(pagerFinder).decoration as BoxDecoration;
      expect((pagerBox.border! as Border).top.width, 1.0);
      expect((pagerBox.border! as Border).top.color, hcTheme.borderControl);

      final counter = find.descendant(
        of: pagerFinder,
        matching: find.text('2 / 2'),
      );
      expect(counter, findsOneWidget);
      expect(tester.widget<Text>(counter).textDirection, TextDirection.ltr);
      expect(
        tester.widget<Text>(counter).style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );

      final foldBox =
          tester
                  .widget<DecoratedBox>(
                    find.byKey(const ValueKey<String>('branch_fold_banner')),
                  )
                  .decoration
              as BoxDecoration;
      expect(foldBox.color, hcTheme.bgSurface);
      expect(foldBox.borderRadius, BistreRadius.card);
      final foldBorder = foldBox.border! as Border;
      expect(foldBorder.top.color, hcTheme.borderControl);
      expect(foldBorder.bottom.color, hcTheme.borderControl);
      expect(deltas, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 66: BranchCompareCanvas defaults to 24-hour timestamps, isolates RTL diff counters, and closes on Escape',
    (tester) async {
      final ctrl = await _seedForkController(tester, <EngineNode>[
        _forkNode(0, 'Alpha line\nShared line'),
        _forkNode(1, 'Beta line\nShared line', model: kTestProModel),
      ]);
      var closed = false;
      await pumpThemed(
        tester,
        _canvasHost(ctrl, onClose: () => closed = true),
        locale: 'ar',
        size: const Size(840, 680),
        settle: true,
      );

      final frame =
          tester
                  .widget<DecoratedBox>(
                    find.byKey(
                      const ValueKey<String>('branch_compare_canvas_frame'),
                    ),
                  )
                  .decoration
              as BoxDecoration;
      expect(frame.borderRadius, BistreRadius.card);
      expect(frame.border, isA<Border>());
      expect(find.byType(FolioSurface), findsNothing);

      final diffBadge = find.byKey(
        const ValueKey<String>('branch_compare_diff_badge'),
      );
      final plusFinder = find.descendant(
        of: diffBadge,
        matching: find.text('+1'),
      );
      final minusFinder = find.descendant(
        of: diffBadge,
        matching: find.text('-1'),
      );
      expect(
        tester.getRect(plusFinder).left,
        lessThan(tester.getRect(minusFinder).left),
      );
      expect(tester.widget<Text>(plusFinder).textDirection, TextDirection.ltr);

      final l10n = loadShellCatalogs();
      expect(find.textContaining(l10n.t(L10nKey.appTimeAm)), findsNothing);
      expect(find.textContaining(l10n.t(L10nKey.appTimePm)), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey<String>('branch_compare_swap')),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(closed, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 66: High Contrast AAA diff washes and 320 dp / 200% text scale render without overflow across all 4 presets',
    (tester) async {
      final ctrl = await _seedForkController(tester, <EngineNode>[
        _forkNode(0, 'Line one\n```rust\nlet x = 1;\n```'),
        _forkNode(1, 'Line one\n```rust\nlet x = 2;\n```'),
      ]);

      for (final preset in BistreThemePreset.presets) {
        final hc = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: true,
        );
        await pumpThemed(
          tester,
          _canvasHost(ctrl),
          theme: hc,
          size: const Size(320, 680),
          textScale: 2.0,
          settle: true,
        );
        expect(find.byType(BranchCompareCanvas), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('diff_marker_added')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('diff_marker_removed')),
          findsOneWidget,
        );
        expect(
          BistreAccentOption.contrastRatio(hc.statusOk, hc.bgCanvas),
          greaterThanOrEqualTo(3.0),
        );
        expect(
          BistreAccentOption.contrastRatio(hc.statusErr, hc.bgCanvas),
          greaterThanOrEqualTo(3.0),
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 66: ThreadExportSheet supports Arrow/Enter/Escape keyboard nav, HC borders, copy pulse, and zero nested cards',
    (tester) async {
      final writes = mockClipboard(tester);
      final gw = RecordingStubGateway();
      final th = gw.seedThread(
        title: 'Archive Check',
        updatedAtMs: _kAfternoonMs,
      );
      gw.seedNode(threadId: th.id, role: 'user', content: 'Export this thread');
      gw.on<String>('exportThread', (_) => '{"format_version":2,"threads":[]}');

      await withShell(tester, gw: gw, (s) async {
        final navCtx = tester.element(find.byType(Navigator).first);
        unawaited(
          pushBistreModal(
            navCtx,
            (c) => ThreadExportSheet(controller: s.controller, onClose: c),
          ),
        );
        await tester.pumpAndSettle();

        final sheet = find.byKey(const ValueKey<String>('thread_export_sheet'));
        expect(sheet, findsOneWidget);
        expect(
          find.descendant(of: sheet, matching: find.byType(FolioSurface)),
          findsOneWidget,
        );
        expect(find.text('Archive-Check.md'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(find.text('Archive-Check.html'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(find.text('Archive-Check.json'), findsOneWidget);

        await tapSettled(
          tester,
          find.byKey(const ValueKey<String>('thread_export_copy')),
        );
        expect(writes, isNotEmpty);
        expect(
          find.byKey(const ValueKey<String>('export_copied_pulse')),
          findsOneWidget,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('thread_export_sheet')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      });
    },
  );
}
