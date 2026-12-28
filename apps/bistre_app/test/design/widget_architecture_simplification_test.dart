import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_plus_control.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/overlays/pinned_replies_ledger.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/store_routing.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../gallery_sheets.dart' show seedMultiKeyProvider;
import '../support/gallery_harness.dart';
import '../support/gallery_scenes.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedCenterY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final centers = rects.map(_centerY).toList();
  final minY = centers.reduce((a, b) => a < b ? a : b);
  final maxY = centers.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'Localized store subscriptions isolate BudgetSafetySettingsView and PinnedRepliesModal from unrelated notifications',
    (tester) async {
      resetGalleryView(tester);
      final (ctrl, _, _) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );

      await pumpFresh(
        tester,
        BudgetSafetySettingsView(controller: ctrl),
        settle: true,
      );

      final budgetBuilder = tester.widget<ListenableBuilder>(
        find
            .descendant(
              of: find.byType(BudgetSafetySettingsView),
              matching: find.byType(ListenableBuilder),
            )
            .first,
      );
      expect(budgetBuilder.listenable, same(ctrl.stores.modelPicker));

      var budgetFires = 0;
      void onBudget() => budgetFires++;
      budgetBuilder.listenable.addListener(onBudget);
      ctrl.notify(StoreMask.media);
      ctrl.notify(StoreMask.session);
      expect(budgetFires, 0);
      ctrl.notify(StoreMask.prefs);
      expect(budgetFires, 1);
      budgetBuilder.listenable.removeListener(onBudget);

      await pumpFresh(
        tester,
        PinnedRepliesModal(controller: ctrl, onClose: () {}),
        settle: true,
      );

      final pinnedBuilder = tester.widget<ListenableBuilder>(
        find
            .descendant(
              of: find.byType(PinnedRepliesModal),
              matching: find.byType(ListenableBuilder),
            )
            .first,
      );
      expect(pinnedBuilder.listenable, isNot(same(ctrl)));

      var pinnedFires = 0;
      void onPinned() => pinnedFires++;
      pinnedBuilder.listenable.addListener(onPinned);
      ctrl.notify(StoreMask.media);
      ctrl.notify(StoreMask.catalog);
      expect(pinnedFires, 0);
      ctrl.notify(StoreMask.thread);
      expect(pinnedFires, 1);
      pinnedBuilder.listenable.removeListener(onPinned);

      ctrl.dispose();
    },
  );

  test('resolveInkTextStyle handles every InkTextRole exhaustively across all theme presets', () {
    for (final preset in BistreThemePreset.presets) {
      final theme = preset.theme;
      for (final role in InkTextRole.values) {
        final style = resolveInkTextStyle(
          role,
          theme,
          color: null,
          boldText: false,
        );
        final expectedColor = switch (role) {
          InkTextRole.captionMeta ||
          InkTextRole.sectionEyebrow => theme.inkMuted,
          InkTextRole.labelStrong => theme.inkSecondary,
          InkTextRole.displayHero ||
          InkTextRole.titleLarge ||
          InkTextRole.titleMedium ||
          InkTextRole.bodyProse ||
          InkTextRole.bodyCompact ||
          InkTextRole.codeBlock ||
          InkTextRole.kbdKey => theme.inkPrimary,
        };
        expect(style.color, expectedColor);
        expect(style.fontSize, greaterThan(0));
      }
    }
  });

  testWidgets(
    'Static markdown rule and BudgetTodaySpendCard omit unnecessary resting RepaintBoundary layers',
    (tester) async {
      await pumpFresh(
        tester,
        Column(
          children: [
            MarkdownFolioView(
              markdown: 'First\n\n---\n\nSecond',
              onCopyCode: (_) {},
            ),
            const BudgetTodaySpendCard(
              spendBadgeLabel: r'$1.20 / $5.00',
              percentLabel: '24%',
              ratio: 0.24,
              isUnlimited: false,
              reduceMotionOverride: true,
            ),
          ],
        ),
        settle: true,
      );

      expect(
        find.descendant(
          of: find.byType(MarkdownFolioView),
          matching: find.byType(RepaintBoundary),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(BudgetTodaySpendCard),
          matching: find.ancestor(
            of: find.byKey(const Key('budget_spend_rubric')),
            matching: find.byType(RepaintBoundary),
          ),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'Desktop 1920x1080 and Mobile 1080x2340 preserve <= 1.5 dp alignment after widget simplification',
    (tester) async {
      resetGalleryView(tester);
      configureTestView(tester, const Size(1920, 1080));
      tester.view.devicePixelRatio = 1.5;

      final (ctrl, _, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );
      l10n.setLocale('en');

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      final desktopHeaderBtns = find.descendant(
        of: find.byType(ChatHeaderActions),
        matching: find.byType(BistreIconButton),
      );
      _expectAlignedCenterY([
        for (var i = 0; i < desktopHeaderBtns.evaluate().length; i++)
          tester.getRect(desktopHeaderBtns.at(i)),
      ]);
      _expectAlignedCenterY([
        tester.getRect(find.byType(ComposerPlusControl).first),
        tester.getRect(find.byType(ComposerModelPill).first),
        tester.getRect(find.byType(ComposerToolsControl).first),
        tester.getRect(find.byType(ContextGaugeRing).first),
        tester.getRect(find.byType(ComposerCircleAction).first),
      ]);

      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3.0;
      if (ctrl.sidebarOpen) ctrl.toggleSidebar();
      await tester.pumpAndSettle();

      final mobileHeaderBtns = find.descendant(
        of: find.byType(ChatHeaderActions),
        matching: find.byType(BistreIconButton),
      );
      _expectAlignedCenterY([
        for (var i = 0; i < mobileHeaderBtns.evaluate().length; i++)
          tester.getRect(mobileHeaderBtns.at(i)),
      ]);
      _expectAlignedCenterY([
        tester.getRect(find.byType(ComposerModelPill).first),
        tester.getRect(find.byType(ContextGaugeRing).first),
      ]);
      _expectAlignedCenterY([
        tester.getRect(find.byType(ComposerPlusControl).first),
        tester.getRect(find.byType(ComposerToolsControl).first),
        tester.getRect(find.byType(ComposerCircleAction).first),
      ]);
      expect(tester.takeException(), isNull);

      ctrl.dispose();
    },
  );
}
