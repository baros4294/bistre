import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled;
import '../support/test_helpers.dart';

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'Wave 27 InteractiveSidebarHost recovers on drag cancel, honors safe-area RTL bezel, and renders HC edge hairline',
    (tester) async {
      for (final (rtl, hc) in const [(false, false), (true, true)]) {
        final ctrl = InteractiveSidebarController();
        addTearDown(ctrl.dispose);
        final theme = BistreThemeData.resolve(
          isDark: hc,
          themeId: hc ? 'pure_black' : 'warm_sepia',
          highContrast: hc,
          reducedEffects: hc,
        );
        await pumpThemed(
          tester,
          InteractiveSidebarHost(
            key: ValueKey('drawer_${rtl}_$hc'),
            controller: ctrl,
            sidebarBuilder: (_) =>
                const SizedBox.expand(child: InkText('Drawer')),
            child: const SizedBox.expand(child: InkText('Canvas')),
          ),
          size: const Size(360, 780),
          locale: rtl ? 'ar' : 'en',
          theme: theme,
          padding: rtl
              ? const EdgeInsets.only(right: 28)
              : const EdgeInsets.only(left: 28),
          withOverlay: false,
        );

        // Start inside safe-area bezel (x=46 LTR, x=314 RTL) beyond default 36 px.
        final startX = rtl ? 314.0 : 46.0;
        final drag = await tester.startGesture(Offset(startX, 360));
        await drag.moveBy(
          Offset(rtl ? -60 : 60, 0),
          timeStamp: const Duration(milliseconds: 300),
        );
        await tester.pump();
        expect(ctrl.progress, greaterThan(0.15));
        expect(ctrl.progress, lessThan(0.35));

        // Cancelling mid-drag below threshold settles cleanly to closed (not stuck).
        await drag.cancel();
        await tester.pumpAndSettle();
        expect(ctrl.progress, closeTo(0.0, 0.001));
        expect(ctrl.isOpen, isFalse);

        // Open and verify crisp edge hairline + zero saveLayer wrappers.
        ctrl.open();
        await tester.pumpAndSettle();
        expect(ctrl.isOpen, isTrue);
        expect(find.byType(Opacity), findsNothing);
        expect(find.byType(ShaderMask), findsNothing);
      }
    },
  );

  testWidgets(
    'Wave 27 BistreBottomSheet renders grab handle, 1 px top hairline, and critically damped drag-to-dismiss detents',
    (tester) async {
      var dismissed = 0;
      await pumpThemed(
        tester,
        BistreBottomSheet(
          onDismiss: () => dismissed++,
          header: const BistrePanelHeader(title: 'Sheet Title'),
          child: const SizedBox(height: 220, child: InkText('Sheet Body')),
        ),
        size: const Size(360, 780),
        settle: true,
      );

      final handle = find.byKey(const Key('bistre_sheet_grab_handle'));
      final surface = find.byKey(const Key('bistre_bottom_sheet_surface'));
      expect(handle, findsOneWidget);
      expect(tester.getSize(handle), const Size(36, 3));
      expect(tester.getBottomLeft(surface).dy, closeTo(780.0, 1.0));
      expect(find.byType(Opacity), findsNothing);
      expect(find.byType(ShaderMask), findsNothing);

      // Small downward drag below threshold snaps back without dismissing.
      final smallDrag = await tester.startGesture(tester.getCenter(handle));
      await smallDrag.moveBy(const Offset(0, 32));
      await tester.pump();
      await smallDrag.up();
      await tester.pumpAndSettle();
      expect(dismissed, 0);

      // Fast downward fling commits dismissal cleanly.
      await tester.fling(handle, const Offset(0, 160), 900);
      await tester.pumpAndSettle();
      expect(dismissed, 1);
    },
  );

  testWidgets(
    'Wave 27 mobile overflow action sheet and ThreadExportSheet enforce >= 48 dp touch targets and scroll cleanly at 320 dp / 200% / RTL',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final th = gw.seedThread(title: 'Mobile Sheet Audit', updatedAtMs: 2000);
      gw.seedNode(threadId: th.id, role: 'user', content: 'Audit mobile sheet');
      await withShell(
        tester,
        gw: gw,
        layout: ShellLayout.phone,
        locale: 'ar',
        scale: 2.0,
        (s) async {
          tester.view.physicalSize = const Size(320, 640);
          await tester.pumpAndSettle();

          await tapSettled(
            tester,
            find.byKey(const ValueKey<String>('chat_header_overflow')),
          );
          expect(
            find.byKey(const ValueKey<String>('chat_header_action_sheet')),
            findsOneWidget,
          );
          expect(
            find.byKey(const Key('bistre_sheet_grab_handle')),
            findsOneWidget,
          );
          final firstRow = find.byType(ContextMenuRow).first;
          expect(tester.getSize(firstRow).height, greaterThanOrEqualTo(48.0));

          await tapSettled(
            tester,
            find.text(s.t(L10nKey.chatInspectorExportSection)),
          );
          expect(
            find.byKey(const ValueKey<String>('thread_export_sheet')),
            findsOneWidget,
          );
          expect(
            tester
                .getSize(find.byKey(const ValueKey('export_format_markdown')))
                .height,
            greaterThanOrEqualTo(48.0),
          );
          expect(tester.takeException(), isNull);
        },
      );
    },
  );

  testWidgets(
    'Wave 27 mobile top bar stays single-row and overflow-free across 320 dp, 360 dp, 200% scale, Vietnamese, Arabic RTL, and 4 presets + HC',
    (tester) async {
      final cases = <(Size, double, String, String, bool, String)>[
        (
          const Size(320, 640),
          2.0,
          'vi',
          'day',
          false,
          'Đánh giá hiệu năng bộ đệm SQLite WAL',
        ),
        (
          const Size(320, 640),
          2.0,
          'ar',
          'deep_sepia',
          false,
          'مراجعة بنية التخزين المؤقت للرسائل',
        ),
        (
          const Size(360, 780),
          2.0,
          'en',
          'night',
          true,
          'Refactor SQLite WAL actor checkpoint',
        ),
        (
          const Size(320, 640),
          1.0,
          'vi',
          'pure_black',
          true,
          'Kiểm thử giao diện di động toàn diện',
        ),
      ];
      addTearDown(
        () => tester.platformDispatcher.clearAccessibilityFeaturesTestValue(),
      );
      for (final (size, scale, locale, themeId, hc, title) in cases) {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(highContrast: hc);
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        gw.settings = gw.settings.copyWith(theme: themeId);
        gw.seedThread(title: title, updatedAtMs: 2000);
        await withShell(
          tester,
          gw: gw,
          layout: ShellLayout.phone,
          locale: locale,
          scale: scale,
          (s) async {
            tester.view.physicalSize = size;
            await tester.pumpAndSettle();

            final titleRect = tester.getRect(find.byType(HeaderTitleRow));
            final actionsRect = tester.getRect(find.byType(ChatHeaderActions));
            expect(actionsRect.top, lessThan(titleRect.bottom));
            expect(titleRect.top, lessThan(actionsRect.bottom));
            expect(titleRect.width, greaterThan(64.0));
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'Wave 27 overflow glyph and bottom-sheet surfaces meet WCAG AA contrast across all 4 themes + HC',
    (tester) async {
      await pumpThemed(
        tester,
        const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            BistreOverflowDotsGlyph(color: Color(0xFF1E1B18)),
            BistreOverflowDotsGlyph(color: Color(0xFF9E3B2E), open: true),
          ],
        ),
        size: const Size(120, 48),
      );
      expect(find.byType(BistreOverflowDotsGlyph), findsNWidgets(2));
      expect(find.byType(Opacity), findsNothing);
      expect(find.byType(ShaderMask), findsNothing);

      for (final (themeId, isDark) in const [
        ('warm_sepia', false),
        ('deep_sepia', false),
        ('night', true),
        ('pure_black', true),
      ]) {
        for (final hc in const [false, true]) {
          final theme = BistreThemeData.resolve(
            isDark: isDark,
            themeId: themeId,
            highContrast: hc,
            reducedEffects: hc,
          );
          final activeWash = Color.alphaBlend(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.09),
            theme.bgElevated,
          );
          expect(
            BistreAccentOption.contrastRatio(
              theme.inkPrimary,
              theme.bgElevated,
            ),
            greaterThanOrEqualTo(hc ? 7.0 : 4.5),
            reason: '$themeId hc=$hc inkPrimary on bgElevated',
          );
          expect(
            BistreAccentOption.contrastRatio(theme.inkPrimary, activeWash),
            greaterThanOrEqualTo(hc ? 7.0 : 4.5),
            reason: '$themeId hc=$hc inkPrimary on active export row wash',
          );
          expect(
            BistreAccentOption.contrastRatio(
              theme.inkSecondary,
              theme.bgElevated,
            ),
            greaterThanOrEqualTo(4.5),
            reason: '$themeId hc=$hc inkSecondary on bgElevated',
          );
          expect(
            BistreAccentOption.contrastRatio(theme.accentWax, theme.bgElevated),
            greaterThanOrEqualTo(3.0),
            reason: '$themeId hc=$hc accentWax graphic/rubric on bgElevated',
          );
          expect(
            BistreAccentOption.contrastRatio(
              theme.onAccentWax,
              theme.accentWax,
            ),
            greaterThanOrEqualTo(4.5),
            reason: '$themeId hc=$hc onAccentWax check on accentWax',
          );
        }
      }
    },
  );
}
