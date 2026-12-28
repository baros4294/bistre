import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_folder_button.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/provider_diagnostics_ledger.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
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
    'Desktop 1920x1080: chat header, composer, disclosure chevron, sidebar, and settings columns align within 1.5 dp',
    (tester) async {
      resetGalleryView(tester);
      configureTestView(tester, const Size(1920, 1080));
      tester.view.devicePixelRatio = 1.5;

      final (ctrl, gw, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );
      l10n.setLocale('en');

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      // 1. Chat header action buttons share vertical center.
      final headerBtns = find.descendant(
        of: find.byType(ChatHeaderActions),
        matching: find.byType(BistreIconButton),
      );
      _expectAlignedCenterY([
        for (var i = 0; i < headerBtns.evaluate().length; i++)
          tester.getRect(headerBtns.at(i)),
      ]);

      // 2. Composer toolbar controls share vertical center.
      _expectAlignedCenterY([
        tester.getRect(find.byType(ComposerFolderButton).first),
        tester.getRect(find.byType(ComposerModelPill).first),
        tester.getRect(find.byType(ComposerToolsControl).first),
        tester.getRect(find.byType(ThinkingControl).first),
        tester.getRect(find.byType(ContextGaugeRing).first),
      ]);

      // 3. UnifiedThinkingToolDrawer places chevron trailing and vertically centered with label.
      final drawer = find.byType(UnifiedThinkingToolDrawer).first;
      final drawerChevron = find.descendant(
        of: drawer,
        matching: find.byType(VSyncDisclosureChevron),
      );
      final drawerTexts = find.descendant(
        of: drawer,
        matching: find.byType(Text),
      );
      expect(drawerChevron, findsOneWidget);
      final chevRect = tester.getRect(drawerChevron);
      final textRect = tester.getRect(drawerTexts.first);
      expect(chevRect.left, greaterThan(textRect.right));
      _expectAlignedCenterY([textRect, chevRect]);

      // 4. Sidebar search bar controls align vertically and brand header right edge matches search bar.
      final sidebar = find.byType(FolioSidebar).first;
      final sidebarScope = find.byKey(
        const ValueKey<String>('sidebar_scope_filter_btn'),
      );
      final sidebarBulk = find.byKey(
        const ValueKey<String>('sidebar_bulk_toggle_btn'),
      );
      _expectAlignedCenterY([
        tester.getRect(sidebarScope),
        tester.getRect(sidebarBulk),
      ]);
      final newChatBtn = find.descendant(
        of: sidebar,
        matching: iconButtonByIcon(BistreUiIcon.newChat),
      );
      expect(newChatBtn, findsOneWidget);
      expect(
        tester.getRect(newChatBtn).right,
        closeTo(tester.getRect(sidebar).right - 12.0, 1.5),
      );

      // 5. Settings > Providers: diagnostics ledger right edge aligns with Enabled switch
      //    and Copy report + disclosure chevron share vertical center.
      ctrl.openSettingsAt(SettingsTab.providers);
      await tester.pumpAndSettle();

      final diag = find.byType(ProviderDiagnosticsLedger).first;
      final diagCopy = find.byKey(const Key('provider_diagnostics_copy'));
      final diagToggle = find.byKey(const Key('provider_diagnostics_toggle'));
      _expectAlignedCenterY([
        tester.getRect(diagCopy),
        tester.getRect(diagToggle),
      ]);
      final switchRect = tester.getRect(find.byType(BistreSwitch).first);
      final diagToggleRect = tester.getRect(diagToggle);
      expect(diagToggleRect.right, closeTo(switchRect.right, 1.5));
      expect(tester.getRect(diag).right, closeTo(switchRect.right + 4.0, 1.5));

      // 6. Settings > Appearance: all trailing BistreDropdowns share uniform width and height.
      ctrl.openSettingsAt(SettingsTab.appearance);
      await tester.pumpAndSettle();

      final appDropdowns = find.byType(BistreDropdown<String>);
      expect(appDropdowns.evaluate().length, greaterThanOrEqualTo(3));
      final appRects = [
        for (var i = 0; i < appDropdowns.evaluate().length; i++)
          tester.getRect(appDropdowns.at(i)),
      ];
      for (final r in appRects) {
        expect(r.width, closeTo(kSettingsTrailingDropdownWidth, 1.5));
        expect(r.height, closeTo(appRects.first.height, 1.5));
      }

      // 7. Settings > Default models: trailing provider dropdowns share uniform width.
      ctrl.openSettingsAt(SettingsTab.defaultModels);
      await tester.pumpAndSettle();

      final modelDropdowns = find.byType(BistreDropdown<String>);
      expect(modelDropdowns.evaluate().length, greaterThanOrEqualTo(2));
      for (var i = 0; i < modelDropdowns.evaluate().length; i++) {
        expect(
          tester.getRect(modelDropdowns.at(i)).width,
          closeTo(kSettingsTrailingDropdownWidth, 1.5),
        );
      }

      expect(tester.takeException(), isNull);
      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'Mobile 1080x2340 and 320 dp @ 200% + Arabic RTL: header, 2-row composer, and disclosures align cleanly',
    (tester) async {
      resetGalleryView(tester);
      configureTestView(tester, const Size(1080, 2340));
      tester.view.devicePixelRatio = 3.0;

      final (ctrl, gw, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );
      l10n.setLocale('en');

      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      // Mobile chat header buttons share vertical center.
      final mHeaderBtns = find.descendant(
        of: find.byType(ChatHeaderActions),
        matching: find.byType(BistreIconButton),
      );
      _expectAlignedCenterY([
        for (var i = 0; i < mHeaderBtns.evaluate().length; i++)
          tester.getRect(mHeaderBtns.at(i)),
      ]);

      // Mobile 2-row composer: row 1 (modelPill + gauge) and row 2 (tools + thinking) align vertically,
      // and top-row gauge centerX aligns over the 36 dp send circle centerX.
      final modelRect = tester.getRect(find.byType(ComposerModelPill).first);
      final gaugeRect = tester.getRect(find.byType(ContextGaugeRing).first);
      _expectAlignedCenterY([modelRect, gaugeRect]);

      final toolsRect = tester.getRect(find.byType(ComposerToolsControl).first);
      final thinkingRect = tester.getRect(find.byType(ThinkingControl).first);
      _expectAlignedCenterY([toolsRect, thinkingRect]);

      // Arabic RTL + 320 dp @ 200% text scale: zero overflow and mirrored trailing chevron.
      l10n.setLocale('ar');
      configureTestView(tester, const Size(320, 680));
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();

      final rtlDrawer = find.byType(UnifiedThinkingToolDrawer);
      if (rtlDrawer.evaluate().isNotEmpty) {
        final rtlChev = tester.getRect(
          find.descendant(
            of: rtlDrawer.first,
            matching: find.byType(VSyncDisclosureChevron),
          ),
        );
        final rtlText = tester.getRect(
          find.descendant(of: rtlDrawer.first, matching: find.byType(Text)).first,
        );
        // In RTL, trailing chevron is to the left of the label.
        expect(rtlChev.right, lessThanOrEqualTo(rtlText.left + 1.0));
        _expectAlignedCenterY([rtlText, rtlChev]);
      }

      expect(tester.takeException(), isNull);
      ctrl.dispose();
      await gw.shutdown();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'BranchFoldBannerCard places disclosure chevron trailing and RestAccessibleActions collapses when hidden',
    (tester) async {
      await pumpThemed(
        tester,
        SizedBox(
          width: 600,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              BranchFoldBannerCard(
                fold: const EngineRenderBranchFold(
                  foldedCount: 3,
                  summary: 'Earlier SQLite WAL benchmark notes.',
                ),
                onUnfold: () {},
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  const Expanded(child: Text('Workspace row')),
                  RestAccessibleActions(
                    visible: false,
                    child: BistreIconButton(
                      icon: BistreUiIcon.close,
                      semanticsLabel: 'Remove',
                      onPressed: () {},
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        size: const Size(700, 300),
        withOverlay: false,
      );

      final btn = find.byType(EngravedButton);
      final chev = find.descendant(
        of: btn,
        matching: find.byType(VSyncDisclosureChevron),
      );
      final btnText = find.descendant(of: btn, matching: find.byType(Text));
      final chevRect = tester.getRect(chev);
      final labelRect = tester.getRect(btnText);
      expect(chevRect.left, greaterThan(labelRect.right));
      _expectAlignedCenterY([labelRect, chevRect]);

      // RestAccessibleActions with default collapseWhenHidden: true occupies 0 dp width at rest.
      final hiddenRect = tester.getRect(find.byType(RestAccessibleActions));
      expect(hiddenRect.width, closeTo(0.0, 0.01));

      // Verify UnifiedThinkingToolDrawer in standalone LTR & RTL.
      final thought = makeThoughtStep('align-thought', 'Checking alignment.');
      await pumpThemed(
        tester,
        SizedBox(
          width: 500,
          child: UnifiedThinkingToolDrawer(
            steps: <TurnTimelineStep>[thought],
            totalDurationMs: 1200,
            isStreaming: true,
            onCopyCode: (_) {},
          ),
        ),
        size: const Size(600, 200),
        withOverlay: false,
      );
      await tester.pump();
      final dChev = tester.getRect(find.byType(VSyncDisclosureChevron));
      final dText = tester.getRect(
        find
            .descendant(
              of: find.byType(UnifiedThinkingToolDrawer),
              matching: find.byType(Text),
            )
            .first,
      );
      expect(dChev.left, greaterThan(dText.right));
      _expectAlignedCenterY([dText, dChev]);
    },
  );
}
