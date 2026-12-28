import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/provider_diagnostics_ledger.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_ledger_widgets.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/settings/shell/storage_footprint_ledger.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../gallery_sheets.dart' show seedMultiKeyProvider;
import '../support/gallery_harness.dart';
import '../support/gallery_scenes.dart';
import '../support/ota_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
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

      // 2. Composer toolbar controls share vertical center and dock stays bottom-anchored.
      final desktopComposerRect = tester.getRect(find.byType(FolioComposer));
      expect(desktopComposerRect.bottom, greaterThanOrEqualTo(720.0 - 24.0));
      expect(desktopComposerRect.bottom, lessThanOrEqualTo(720.5));
      _expectAlignedCenterY([
        tester.getRect(find.byType(ComposerAddControl).first),
        tester.getRect(find.byType(ComposerModelPill).first),
        tester.getRect(find.byType(ContextGaugeRing).first),
        tester.getRect(find.byType(ComposerCircleAction).first),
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

      // 5. Settings > Providers: list rows align horizontally, subpage < Back + title
      //    share vertical center, and diagnostics ledger aligns with Enabled switch.
      ctrl.openSettingsAt(SettingsTab.providers);
      await tester.pumpAndSettle();
      final providerRows = find.byType(ProviderListRow);
      expect(providerRows.evaluate().length, greaterThanOrEqualTo(2));
      final firstRowRect = tester.getRect(providerRows.at(0));
      final secondRowRect = tester.getRect(providerRows.at(1));
      expect(secondRowRect.left, closeTo(firstRowRect.left, 1.5));
      expect(secondRowRect.right, closeTo(firstRowRect.right, 1.5));

      await tester.tap(providerRows.first);
      await tester.pumpAndSettle();

      final subpageHeader = find.byType(SettingsSubpageHeader).first;
      final backBtn = find.descendant(
        of: subpageHeader,
        matching: find.byType(EngravedButton),
      );
      final headerTitle = find.descendant(
        of: subpageHeader,
        matching: find.byType(SettingsPageHeader),
      );
      _expectAlignedCenterY([
        tester.getRect(backBtn),
        tester.getRect(headerTitle),
      ]);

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
        expect(r.width, closeTo(appRects.first.width, 1.5));
        expect(r.width, greaterThanOrEqualTo(kSettingsTrailingDropdownWidth));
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

      // Mobile 2-row composer stays bottom-anchored and aligns sibling controls per row.
      final mobileComposerRect = tester.getRect(find.byType(FolioComposer));
      expect(mobileComposerRect.bottom, greaterThanOrEqualTo(780.0 - 24.0));
      expect(mobileComposerRect.bottom, lessThanOrEqualTo(780.5));
      final addRect = tester.getRect(find.byType(ComposerAddControl).first);
      final modelRect = tester.getRect(find.byType(ComposerModelPill).first);
      final gaugeRect = tester.getRect(find.byType(ContextGaugeRing).first);
      final sendRect = tester.getRect(find.byType(ComposerCircleAction).first);
      final inputRect = tester.getRect(find.byKey(const Key('composer_input')));
      expect(modelRect.top, greaterThanOrEqualTo(inputRect.bottom - 1.0));
      _expectAlignedCenterY([addRect, modelRect, gaugeRect, sendRect]);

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
          find
              .descendant(of: rtlDrawer.first, matching: find.byType(Text))
              .first,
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

  testWidgets(
    'Settings Data surfaces: DiagnosticLogCard, StorageFootprintLedger, and OTA technical details align within 1.5 dp',
    (tester) async {
      final (logGw, _) = wireOtaLogGateway();
      await withShell(tester, gw: logGw, (s) async {
        final ctrl = s.controller;
        await openSettingsTab(
          tester,
          ctrl,
          SettingsTab.data,
          sectionKey: 'storage',
        );
        ctrl.catalog.storageFiles = const <EngineStorageFileEntry>[
          EngineStorageFileEntry(
            relPath: 'attachments/spec-sheet.pdf',
            category: EngineStorageFileCategory.attachments,
            sizeBytes: 184320,
            modifiedMs: 1735296000000,
            deletable: true,
          ),
          EngineStorageFileEntry(
            relPath: 'cache/model-index.json',
            category: EngineStorageFileCategory.cache,
            sizeBytes: 65536,
            modifiedMs: 1735299600000,
            deletable: true,
          ),
        ];
        ctrl.notify(StoreMask.catalog);
        await tester.pumpAndSettle();

        // 1. StorageFootprintLedger metrics bistreWrap uses center cross-axis alignment.
        final footprint = find.byType(StorageFootprintLedger);
        expect(footprint, findsOneWidget);
        final footprintWraps = find.descendant(
          of: footprint,
          matching: find.byType(Wrap),
        );
        expect(footprintWraps.evaluate().length, greaterThanOrEqualTo(2));
        for (var i = 0; i < footprintWraps.evaluate().length; i++) {
          final wrapFinder = footprintWraps.at(i);
          expect(
            tester.widget<Wrap>(wrapFinder).crossAxisAlignment,
            WrapCrossAlignment.center,
          );
          final metrics = find.descendant(
            of: wrapFinder,
            matching: find.byType(SettingsLtrMetricText),
          );
          if (metrics.evaluate().length >= 2) {
            _expectAlignedCenterY([
              for (var j = 0; j < metrics.evaluate().length; j++)
                tester.getRect(metrics.at(j)),
            ]);
          }
        }

        // 2. DiagnosticLogCard header, metadata strip, log entry header, and footer align cleanly.
        final logCard = await scrollToDiagnosticLog(tester);
        final copyBtn = find.byKey(const Key('diagnostic_log_copy_btn'));
        final toggleBtn = find.byKey(const Key('diagnostic_log_toggle_btn'));
        _expectAlignedCenterY([
          tester.getRect(copyBtn),
          tester.getRect(toggleBtn),
        ]);
        final toggleChev = find.descendant(
          of: toggleBtn,
          matching: find.byType(VSyncDisclosureChevron),
        );
        final toggleText = find.descendant(
          of: toggleBtn,
          matching: find.byType(Text),
        );
        expect(
          tester.getRect(toggleChev).left,
          greaterThan(tester.getRect(toggleText).right),
        );
        _expectAlignedCenterY([
          tester.getRect(toggleText),
          tester.getRect(toggleChev),
        ]);

        // Expand DiagnosticLogCard and verify metadata strip, entry header, and footer bar.
        await tapVisible(tester, toggleBtn);
        final logWraps = find.descendant(
          of: logCard,
          matching: find.byType(Wrap),
        );
        expect(logWraps.evaluate().length, greaterThanOrEqualTo(4));
        for (var i = 0; i < logWraps.evaluate().length; i++) {
          expect(
            tester.widget<Wrap>(logWraps.at(i)).crossAxisAlignment,
            WrapCrossAlignment.center,
          );
        }

        // Metadata strip items on the first line share vertical center.
        final metaWrap = find.descendant(
          of: find.ancestor(
            of: find.byKey(const Key('diagnostic_log_rubric')),
            matching: find.byType(SettingsRubricRow),
          ),
          matching: find.byType(Wrap),
        );
        final metaMetrics = find.descendant(
          of: metaWrap,
          matching: find.byType(SettingsLtrMetricText),
        );
        expect(metaMetrics.evaluate().length, greaterThanOrEqualTo(2));
        final firstLineTop = tester.getRect(metaMetrics.first).top;
        final firstLineRects = <Rect>[
          for (var i = 0; i < metaMetrics.evaluate().length; i++)
            if ((tester.getRect(metaMetrics.at(i)).top - firstLineTop).abs() <
                8.0)
              tester.getRect(metaMetrics.at(i)),
        ];
        if (firstLineRects.length >= 2) {
          _expectAlignedCenterY(firstLineRects);
        }

        // Log entry header (timestamp + subsystem) shares vertical center.
        final entryMessage = find.descendant(
          of: logCard,
          matching: find.textContaining('heal_gemini_step_list'),
        );
        expect(entryMessage, findsOneWidget);
        final entryHeaderWrap = find
            .descendant(
              of: find
                  .ancestor(of: entryMessage, matching: find.byType(Column))
                  .first,
              matching: find.byType(Wrap),
            )
            .first;
        final entryHeaderTexts = find.descendant(
          of: entryHeaderWrap,
          matching: find.byType(Text),
        );
        expect(entryHeaderTexts.evaluate().length, greaterThanOrEqualTo(2));
        _expectAlignedCenterY([
          for (var i = 0; i < entryHeaderTexts.evaluate().length; i++)
            tester.getRect(entryHeaderTexts.at(i)),
        ]);

        // Footer action bar (Refresh / Export log / Clear) shares vertical center.
        final refreshBtn = find.ancestor(
          of: find.descendant(
            of: logCard,
            matching: find.text(s.t(L10nKey.settingsStorageRefreshFiles)),
          ),
          matching: find.byType(SettingsQuietActionButton),
        );
        final exportBtn = find.byKey(const Key('diagnostic_log_export_btn'));
        final clearBtn = find.byKey(const Key('diagnostic_log_clear_btn'));
        await tester.ensureVisible(clearBtn);
        await tester.pumpAndSettle();
        _expectAlignedCenterY([
          tester.getRect(refreshBtn),
          tester.getRect(exportBtn),
          tester.getRect(clearBtn),
        ]);
        expect(tester.takeException(), isNull);
      });

      // 3. UpdatesStorageSettingsView places OTA technical details chevron trailing (LTR & RTL).
      final errGw = wireOtaCheckGateway(
        error: 'diag.ota.integrity_failed:asset_mismatch',
      );
      await withShell(tester, gw: errGw, (s) async {
        final ctrl = s.controller;
        await ctrl.checkForUpdates();
        await tester.pump();
        await openSettingsTab(
          tester,
          ctrl,
          SettingsTab.data,
          sectionKey: 'updates',
        );

        final techLabel = find.text(s.t(L10nKey.settingsOtaTechnicalDetails));
        final techBtn = find.ancestor(
          of: techLabel,
          matching: find.byType(EngravedButton),
        );
        final techChev = find.descendant(
          of: techBtn,
          matching: find.byType(VSyncDisclosureChevron),
        );
        expect(techChev, findsOneWidget);
        final chevRect = tester.getRect(techChev);
        final labelRect = tester.getRect(techLabel);
        expect(chevRect.left, greaterThan(labelRect.right));
        _expectAlignedCenterY([labelRect, chevRect]);

        // Arabic RTL mirrors the trailing chevron to the left of the label.
        s.l10n.setLocale('ar');
        await tester.pumpAndSettle();
        final rtlLabel = find.text(s.t(L10nKey.settingsOtaTechnicalDetails));
        final rtlBtn = find.ancestor(
          of: rtlLabel,
          matching: find.byType(EngravedButton),
        );
        final rtlChev = find.descendant(
          of: rtlBtn,
          matching: find.byType(VSyncDisclosureChevron),
        );
        expect(rtlChev, findsOneWidget);
        final rtlChevRect = tester.getRect(rtlChev);
        final rtlLabelRect = tester.getRect(rtlLabel);
        expect(rtlChevRect.right, lessThanOrEqualTo(rtlLabelRect.left + 1.0));
        _expectAlignedCenterY([rtlLabelRect, rtlChevRect]);
        expect(tester.takeException(), isNull);
      });
    },
  );
}
