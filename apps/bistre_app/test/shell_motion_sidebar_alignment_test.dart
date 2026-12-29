import 'dart:io';

import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final ys = rects.map(_centerY).toList();
  final minY = ys.reduce((a, b) => a < b ? a : b);
  final maxY = ys.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

Widget _wrapSurface({
  required Widget child,
  required Size size,
  required TextDirection dir,
  double textScale = 1.0,
  BistreLocalizationController? l10n,
}) {
  Widget tree = Directionality(
    textDirection: dir,
    child: MediaQuery(
      data: MediaQueryData(
        size: size,
        textScaler: TextScaler.linear(textScale),
      ),
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: SizedBox.fromSize(size: size, child: child),
      ),
    ),
  );
  if (l10n != null) {
    tree = BistreLocalizations(controller: l10n, child: tree);
  }
  return tree;
}

const List<String> _wave2sFiles = <String>[
  'lib/features/shell/screen/folio_shell_screen.dart',
  'lib/features/shell/screen/folio_shell_panes.dart',
  'lib/design/motion/bistre_motion_widgets.dart',
  'lib/design/motion/folio_modal_backdrop.dart',
  'lib/design/motion/folio_toast_banner.dart',
  'lib/design/motion/folio_toast_stack.dart',
  'lib/features/sidebar/folio_sidebar.dart',
  'lib/features/sidebar/folio_sidebar_chat_list.dart',
  'lib/design/motion/sidebar_drawer_host.dart',
  'lib/design/motion/interactive_sidebar_host.dart',
  'lib/design/overlays/popover_placement.dart',
  'lib/design/overlays/bistre_anchored_popover.dart',
  'lib/features/settings/appearance/shortcuts_settings_view.dart',
  'lib/features/settings/appearance/shortcuts_ledger_row.dart',
];

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'SidebarBulkActionBar animates symmetrically on exit and snaps under reduced motion',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final now = DateTime.now().millisecondsSinceEpoch;
      gw.seedThread(title: 'Rust WAL Compaction', updatedAtMs: now - 60000);
      gw.seedThread(title: 'Design System Audit', updatedAtMs: now - 120000);

      await withShell(tester, gw: gw, (s) async {
        await tester.pumpAndSettle();
        final toggleBtn = find.byKey(
          const ValueKey<String>('sidebar_bulk_toggle_btn'),
        );
        final bar = find.byKey(
          const ValueKey<String>('sidebar_bulk_action_bar'),
        );
        await tester.tap(toggleBtn);
        await tester.pumpAndSettle();
        expect(bar, findsOneWidget);

        // Exit selection mode: bar stays mounted mid-close DisclosureReveal.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump(const Duration(milliseconds: 24));
        expect(bar, findsOneWidget);

        await tester.pumpAndSettle();
        expect(bar, findsNothing);

        // Under reduced motion, exit snaps in 0 ms (single frame).
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await tester.pump();
        await tester.tap(toggleBtn);
        await tester.pump();
        expect(bar, findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(bar, findsNothing);
      });
    },
  );

  testWidgets(
    'ShortcutsSettingsView aligns controls on 1280x800 and renders cleanly at 390x844 @ 200% RTL',
    (tester) async {
      resetGalleryView(tester);
      final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(ctrl.dispose);

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      l10n.setLocale('en');
      await tester.pumpWidget(
        _wrapSurface(
          size: const Size(1280, 800),
          dir: TextDirection.ltr,
          l10n: l10n,
          child: ShortcutsSettingsView(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      final firstRow = find.byType(ShortcutLedgerRow).first;
      final keycaps = find.descendant(
        of: firstRow,
        matching: find.byType(BistreKeycapGroup),
      );
      final label = find.descendant(
        of: firstRow,
        matching: find.byType(RichText),
      );
      _expectAlignedY([
        tester.getRect(label.first),
        tester.getRect(keycaps.first),
      ]);
      expect(tester.takeException(), isNull);

      tester.view.physicalSize = const Size(390, 844);
      l10n.setLocale('ar');
      await tester.pumpWidget(
        _wrapSurface(
          size: const Size(390, 844),
          dir: TextDirection.rtl,
          textScale: 2.0,
          l10n: l10n,
          child: ShortcutsSettingsView(controller: ctrl),
        ),
      );
      await tester.pumpAndSettle();

      final rtlRowRect = tester.getRect(find.byType(ShortcutLedgerRow).first);
      expect(rtlRowRect.left, greaterThanOrEqualTo(0.0));
      expect(rtlRowRect.right, lessThanOrEqualTo(390.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioToastBanner aligns controls <= 1.5dp on desktop and wraps cleanly at 390x844 @ 200% RTL',
    (tester) async {
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        _wrapSurface(
          size: const Size(1280, 800),
          dir: TextDirection.ltr,
          child: Stack(
            children: [
              FolioToastBanner(
                message: 'Thread archived',
                actionLabel: 'Undo',
                onAction: () {},
                dismissLabel: 'Dismiss',
                onDismiss: () {},
                countdownDuration: const Duration(seconds: 5),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      final surface = find.byType(FolioToastSurface);
      final msg = find.descendant(of: surface, matching: find.byType(InkText));
      final action = find.descendant(
        of: surface,
        matching: find.byType(EngravedButton),
      );
      final close = find.descendant(
        of: surface,
        matching: iconButtonByIcon(BistreUiIcon.close),
      );
      _expectAlignedY([
        tester.getRect(msg.first),
        tester.getRect(action.first),
        tester.getRect(close.first),
      ]);
      expect(tester.takeException(), isNull);

      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpWidget(
        _wrapSurface(
          size: const Size(390, 844),
          dir: TextDirection.rtl,
          textScale: 2.0,
          child: Stack(
            children: [
              FolioToastBanner(
                message: 'تم أرشفة المحادثة',
                actionLabel: 'تراجع',
                onAction: () {},
                extendLabel: '+5s',
                onExtend: () {},
                dismissLabel: 'إغلاق',
                onDismiss: () {},
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      final rtlRect = tester.getRect(find.byType(FolioToastSurface));
      expect(rtlRect.left, greaterThanOrEqualTo(0.0));
      expect(rtlRect.right, lessThanOrEqualTo(390.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioSidebar aligns controls <= 1.5dp at 390x844 @ 200% Arabic RTL without overflow',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(tester);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(ctrl.dispose);
      l10n.setLocale('ar');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      final toggleBtn = find.descendant(
        of: find.byKey(const ValueKey<String>('shell.titlebar_band')),
        matching: iconButtonByIcon(BistreUiIcon.sidebar),
      );
      await tester.tap(toggleBtn);
      await tester.pumpAndSettle();

      final sidebar = find.byType(FolioSidebar).first;
      final sidebarRect = tester.getRect(sidebar);
      expect(sidebarRect.left, greaterThanOrEqualTo(-0.5));
      expect(sidebarRect.right, closeTo(390.0, 1.0));

      final newChatBtn = find.descendant(
        of: sidebar,
        matching: iconButtonByIcon(BistreUiIcon.newChat),
      );
      final closeBtn = find.descendant(
        of: sidebar,
        matching: iconButtonByIcon(BistreUiIcon.sidebar),
      );
      _expectAlignedY([
        tester.getRect(newChatBtn.first),
        tester.getRect(closeBtn.first),
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  test('PopoverGeometry clamps across LTR and RTL viewports', () {
    const viewport = 390.0;
    const width = 280.0;
    const margin = PopoverPlacement.margin;

    for (final rtl in const [false, true]) {
      for (final anchorLeft in const [4.0, 160.0, 340.0]) {
        const anchorWidth = 40.0;
        final shift = PopoverGeometry.horizontalShift(
          anchorLeft: anchorLeft,
          anchorWidth: anchorWidth,
          popoverWidth: width,
          viewportWidth: viewport,
          margin: margin,
          alignStart: true,
          rtl: rtl,
        );
        final naturalLeft = rtl ? anchorLeft + anchorWidth - width : anchorLeft;
        final clampedLeft = naturalLeft + shift;
        expect(clampedLeft, greaterThanOrEqualTo(margin - 0.01));
        expect(
          clampedLeft + width,
          lessThanOrEqualTo(viewport - margin + 0.01),
        );
      }
    }

    for (final dir in const [TextDirection.ltr, TextDirection.rtl]) {
      const anchor = Rect.fromLTWH(20, 120, 260, 44);
      final side = PopoverGeometry.sidePlacement(
        viewportSize: const Size(390, 844),
        viewportPadding: EdgeInsets.zero,
        keyboardInset: 0,
        direction: dir,
        anchorRect: anchor,
        preferredWidth: 320,
        minBesideWidth: 220,
        preferredMaxHeight: 400,
        gap: 8,
        margin: margin,
      );
      final screenLeft = dir == TextDirection.rtl
          ? anchor.right + side.offset.dx
          : anchor.left + side.offset.dx - side.width;
      expect(screenLeft, greaterThanOrEqualTo(margin - 0.01));
      expect(screenLeft + side.width, lessThanOrEqualTo(390.0 - margin + 0.01));
    }
  });

  test('Wave 2S refactored files satisfy SLOC budget and hygiene guards', () {
    var totalProd = 0;
    var totalRaw = 0;
    for (final relPath in _wave2sFiles) {
      final file = File(relPath);
      expect(file.existsSync(), isTrue, reason: 'Missing $relPath');
      final text = file.readAsStringSync();
      expect(text.contains('\u2014'), isFalse, reason: 'Em dash in $relPath');
      expect(
        text.contains('package:flutter/material.dart') ||
            text.contains('package:flutter/cupertino.dart'),
        isFalse,
        reason: 'Forbidden Material/Cupertino import in $relPath',
      );
      final lines = text.split('\n');
      final raw = lines.last.isEmpty ? lines.length - 1 : lines.length;
      final prod = lines
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty && !l.startsWith('//'))
          .length;
      expect(
        prod,
        inInclusiveRange(30, 450),
        reason: '$relPath has $prod prod SLOC',
      );
      totalProd += prod;
      totalRaw += raw;
    }
    expect(totalProd, lessThan(4260));
    expect(totalRaw, lessThan(4575));
  });
}
