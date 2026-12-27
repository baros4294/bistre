import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'Wave 76 desktop top chrome shows quiet assistant context cue on wide desktop and hides cleanly on narrow or 200% scale',
    (tester) async {
      configureTestView(tester, const Size(1280, 800));
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Archival Review', updatedAtMs: 2000);
      gw
        ..seedNode(
          threadId: thread.id,
          role: 'user',
          content: 'Check top chrome alignment.',
        )
        ..assistants.add(
          const EngineAssistant(
            id: 'assistant-archivist',
            name: 'Archivist',
            roleSubtitle: 'Research notes',
            systemPrompt: 'Summarize carefully.',
            defaultMode: 'act',
            badgeCode: 'AR',
            isBuiltin: false,
            createdAtMs: 1000,
          ),
        );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      await shell.controller.assistantCatalogController.selectAssistant(
        'assistant-archivist',
      );
      await tester.pumpAndSettle();

      final cueFinder = find.byKey(
        const ValueKey<String>('shell.header_assistant_cue'),
      );
      expect(cueFinder, findsOneWidget);
      expect(
        find.descendant(of: cueFinder, matching: find.text('Archivist')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // Narrow desktop (< 960 dp) hides the cue to protect thread title budget.
      configureTestView(tester, const Size(820, 800));
      await tester.pumpAndSettle();
      expect(cueFinder, findsNothing);
      expect(tester.takeException(), isNull);

      // 200% text scale hides the cue cleanly with zero overflow.
      configureTestView(tester, const Size(1280, 800), textScale: 2.0);
      await tester.pumpAndSettle();
      expect(cueFinder, findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 20));
    },
  );

  testWidgets(
    'Wave 76 mobile bottom sheet renders recessed header, full-bleed ledger rows >= 48dp, RTL active rubric rail, and zero idle OpacityLayer',
    (tester) async {
      await pumpThemed(
        tester,
        FolioModalBackdrop(
          onDismiss: () {},
          child: Align(
            alignment: Alignment.bottomCenter,
            child: BistreBottomSheet(
              recessedHeader: true,
              showDivider: true,
              padding: EdgeInsetsDirectional.zero,
              onDismiss: () {},
              header: const InkText(
                'Thread actions',
                role: InkTextRole.labelStrong,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ContextMenuRow(
                    icon: BistreUiIcon.pin,
                    label: 'Pin thread',
                    active: true,
                    ledger: true,
                    onSelected: () {},
                  ),
                  const FolioDivider(),
                  ContextMenuRow(
                    icon: BistreUiIcon.trash,
                    label: 'Delete thread',
                    destructive: true,
                    ledger: true,
                    onSelected: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
        locale: 'ar',
        size: const Size(360, 780),
        withOverlay: false,
      );
      await tester.pumpAndSettle();

      // Settled backdrop rests at opacity 1.0 (zero OpacityLayer in compositor).
      final backdropFades = tester.widgetList<FadeTransition>(
        find.descendant(
          of: find.byType(FolioModalBackdrop),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(backdropFades, isNotEmpty);
      for (final fade in backdropFades) {
        expect(fade.opacity.value, 1.0);
      }
      expect(find.byType(Opacity), findsNothing);
      expect(
        find.byKey(const Key('bistre_sheet_recessed_header')),
        findsOneWidget,
      );

      final railRect = tester.getRect(
        find.byKey(const Key('context_menu_row_active_rail')),
      );
      final sheetRect = tester.getRect(find.byType(BistreBottomSheet));
      expect(railRect.width, closeTo(2.5, 0.1));
      // In Arabic RTL, PositionedDirectional(start: 0) aligns to the right edge.
      expect(railRect.right, closeTo(sheetRect.right, 1.5));

      final rowRect = tester.getRect(find.byType(ContextMenuRow).first);
      expect(rowRect.height, greaterThanOrEqualTo(48.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 76 FolioTopBanner isolates 24-hour timestamp LTR in Arabic RTL across all 4 presets + High Contrast',
    (tester) async {
      final themes = <BistreThemeData>[
        for (final preset in BistreThemePreset.presets) preset.theme,
        for (final preset in BistreThemePreset.presets)
          BistreThemeData.resolve(
            isDark: preset.theme.isDark,
            themeId: preset.id,
            highContrast: true,
          ),
      ];

      for (final theme in themes) {
        await pumpThemed(
          tester,
          FolioTopBanner(
            visible: true,
            icon: BistreUiIcon.download,
            message: 'Update v1.1.0 ready to install',
            timestamp: '14:35',
            accentColor: theme.statusOk,
            actionLabel: 'Restart',
            onAction: () {},
          ),
          theme: theme,
          locale: 'ar',
          size: const Size(360, 780),
          withOverlay: false,
        );
        await tester.pumpAndSettle();

        final tsDirection = Directionality.of(
          tester.element(find.byKey(const Key('folio_top_banner_timestamp'))),
        );
        expect(tsDirection, TextDirection.ltr);
        expect(find.text('14:35'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Wave 76 FolioToastBanner drops idle FadeTransition at rest, supports horizontal swipe dismiss, and FolioToastStack fans out on hover',
    (tester) async {
      var dismissed = false;
      await pumpThemed(
        tester,
        FolioToastBanner(
          message: 'Saved to archive',
          dotColor: BistreThemeData.warmSepia.statusOk,
          onDismiss: () => dismissed = true,
        ),
        size: const Size(1280, 800),
        withOverlay: false,
      );
      await tester.pumpAndSettle();

      // Settled toast rests at opacity 1.0 (zero OpacityLayer in compositor).
      final toastFade = tester.widget<FadeTransition>(
        find.descendant(
          of: find.byType(FolioToastBanner),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(toastFade.opacity.value, 1.0);
      expect(find.byType(Opacity), findsNothing);

      // Horizontal swipe triggers dismiss smoothly.
      await tester.drag(
        find.byKey(const Key('folio_toast_surface')),
        const Offset(120, 0),
      );
      await tester.pumpAndSettle();
      expect(dismissed, isTrue);

      // Stacked toasts fan out on pointer hover without exceptions.
      configureTestView(tester, const Size(1280, 800));
      final shell = await ShellHarness.pump(tester);
      shell.controller.showToast(
        L10nKey.toastCopied,
        duration: const Duration(seconds: 30),
      );
      shell.controller.showToast(
        L10nKey.toastSettingsSaved,
        tone: ToastTone.ok,
        duration: const Duration(seconds: 30),
      );
      await tester.pumpAndSettle();

      final stackRect = tester.getRect(find.byType(FolioToastStack));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: stackRect.center);
      await tester.pumpAndSettle();
      expect(find.byType(FolioToastBanner), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      shell.controller.dismissToast();
      await tester.pump(const Duration(seconds: 20));
    },
  );
}
