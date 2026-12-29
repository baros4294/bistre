import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/design/layout/bistre_safe_area.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/shell/screen/shell_layout_state.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

double _vCenter(Rect r) => (r.top + r.bottom) / 2;

void _expectAlignedY(List<Rect> rects, {double maxDelta = 1.5}) {
  final first = _vCenter(rects.first);
  for (final r in rects.skip(1)) {
    expect((_vCenter(r) - first).abs(), lessThanOrEqualTo(maxDelta));
  }
}

Widget _wrapSurface({
  required Widget child,
  Size size = const Size(1280, 800),
  TextDirection dir = TextDirection.ltr,
  double textScale = 1.0,
  bool disableAnimations = false,
  BistreThemeData? theme,
  BistreLocalizationController? l10n,
  EdgeInsets padding = EdgeInsets.zero,
}) {
  final t = theme ?? BistreThemeData.resolve(isDark: false);
  final loc = l10n ?? BistreLocalizationController();
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      padding: padding,
      textScaler: TextScaler.linear(textScale),
      disableAnimations: disableAnimations,
      alwaysUse24HourFormat: true,
    ),
    child: Directionality(
      textDirection: dir,
      child: BistreLocalizations(
        controller: loc,
        child: BistreTheme(
          data: t,
          child: ColoredBox(color: t.bgCanvas, child: child),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'ShortcutsSettingsView recording border, conflict warning, per-row reset, and <=1.5dp alignment',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        await tester.pumpWidget(
          _wrapSurface(
            disableAnimations: true,
            child: ShortcutsSettingsView(controller: s.controller),
          ),
        );
        await tester.pumpAndSettle();

        final row = find.byKey(const ValueKey<String>('shortcut_row_palette'));
        final keycaps = find.descendant(
          of: row,
          matching: find.byType(BistreKeycapGroup),
        );
        final label = find.descendant(of: row, matching: find.byType(RichText));
        final rowRect = tester.getRect(row);
        final keycapsRect = tester.getRect(keycaps);
        expect(
          (rowRect.right - keycapsRect.right).abs(),
          lessThanOrEqualTo(18),
        );
        expect(
          find.byKey(const ValueKey<String>('shortcut_reset_palette')),
          findsNothing,
        );
        _expectAlignedY([tester.getRect(label.first), keycapsRect]);

        // Enter recording state and verify cancel button + conflict refusal.
        await tester.tap(row);
        await tester.pumpAndSettle();
        final cancelBtn = find.byKey(
          const ValueKey<String>('shortcut_cancel_palette'),
        );
        expect(cancelBtn, findsOneWidget);
        _expectAlignedY([
          tester.getRect(label.first),
          tester.getRect(cancelBtn),
        ]);

        // Trigger conflict with Ctrl+N (new_chat).
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyN);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyN);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('shortcut_refusal_palette')),
          findsOneWidget,
        );

        // Bind a valid custom shortcut Ctrl+Alt+P, verify per-row reset appears & aligns.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyP);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyP);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();

        final resetBtn = find.byKey(
          const ValueKey<String>('shortcut_reset_palette'),
        );
        expect(resetBtn, findsOneWidget);
        _expectAlignedY([
          tester.getRect(label.first),
          tester.getRect(keycaps),
          tester.getRect(resetBtn),
        ]);

        await tester.tap(resetBtn);
        await tester.pumpAndSettle();
        expect(resetBtn, findsNothing);
        expect(s.controller.shortcutFor('palette'), 'Ctrl+K');
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ShortcutsSettingsView renders cleanly at 390x844 @ 200% Arabic RTL with disableAnimations',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      await withShell(tester, (s) async {
        const mobile = Size(390, 844);
        tester.view.physicalSize = mobile;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        final l10n = BistreLocalizationController()..setLocale('ar');

        await tester.pumpWidget(
          _wrapSurface(
            size: mobile,
            dir: TextDirection.rtl,
            textScale: 2.0,
            disableAnimations: true,
            l10n: l10n,
            child: ShortcutsSettingsView(controller: s.controller),
          ),
        );
        await tester.pumpAndSettle();

        final rowRect = tester.getRect(find.byType(ShortcutLedgerRow).first);
        expect(rowRect.left, greaterThanOrEqualTo(0.0));
        expect(rowRect.right, lessThanOrEqualTo(390.5));
        expect(tester.takeException(), isNull);
      });
    },
  );

  test('ShellLayoutState pure-core split-pane width clamping and snap', () {
    expect(
      resolveSplitPaneWidth(
        customWidth: null,
        defaultWidth: 260,
        minWidth: 200,
        maxWidth: 360,
      ),
      260.0,
    );
    expect(
      resolveSplitPaneWidth(
        customWidth: 500,
        defaultWidth: 260,
        minWidth: 200,
        maxWidth: 360,
      ),
      360.0,
    );
    expect(
      resolveSplitPaneWidth(
        customWidth: 250,
        defaultWidth: 260,
        minWidth: 200,
        maxWidth: 180,
      ),
      200.0,
    );
    expect(normalizeSplitPaneWidth(260.1, 260.0), isNull);
    expect(normalizeSplitPaneWidth(292.0, 260.0), 292.0);
  });

  testWidgets(
    'Desktop split-pane shell isolates panes in RepaintBoundary and illuminates seam on hover',
    (tester) async {
      await withShell(tester, (s) async {
        expect(
          find.ancestor(
            of: find.byType(FolioSidebar),
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );
        expect(
          find.ancestor(
            of: find.byType(FolioMessageFeed),
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );
        final divider = find.byKey(
          const ValueKey<String>('shell.sidebar_resize_divider'),
        );
        expect(divider, findsOneWidget);
        expect(
          find.ancestor(of: divider, matching: find.byType(RepaintBoundary)),
          findsWidgets,
        );
        final glow = find.byKey(
          const ValueKey<String>('shell.seam_glow_sidebar'),
        );
        expect(glow, findsOneWidget);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(tester.getCenter(divider));
        await pumpFrames(tester, 6);
        final tweenWidget = tester.widget<TweenAnimationBuilder<Color?>>(glow);
        expect(tweenWidget.tween.end!.a, greaterThan(0.0));
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'BootFailedPage renders redacted monospace diagnostics, aligns actions, and stays overflow-free at 390x844 @ 200% RTL',
    (tester) async {
      await tester.runAsync(LazyFontGate.arabic.ensureLoaded);
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      const desktop = Size(1280, 800);
      tester.view.physicalSize = desktop;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        _wrapSurface(
          disableAnimations: true,
          child: BootFailedPage(
            onRetry: () {},
            diagnosticKey: 'diag.storage.io_error',
            diagnosticDetail:
                'failed with key sk-1234567890abcdef1234567890abcdef',
            bootDataDir: '/tmp/bistre-data',
            isDesktopOverride: true,
            occurredAt: DateTime(2026, 12, 29, 10, 15),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final diagBlock = find.byKey(const Key('boot_failed_diagnostic_block'));
      expect(diagBlock, findsOneWidget);
      final diagText = tester
          .widget<Text>(
            find.descendant(of: diagBlock, matching: find.byType(Text)),
          )
          .data!;
      expect(diagText, contains('diag.storage.io_error'));
      expect(diagText, isNot(contains('sk-1234567890abcdef1234567890abcdef')));

      final buttons = find.byType(EngravedButton);
      _expectAlignedY([
        tester.getRect(buttons.at(0)),
        tester.getRect(buttons.at(1)),
      ]);
      expect(tester.takeException(), isNull);

      const mobile = Size(390, 844);
      tester.view.physicalSize = mobile;
      final l10n = BistreLocalizationController()..setLocale('ar');
      await tester.pumpWidget(
        _wrapSurface(
          size: mobile,
          dir: TextDirection.rtl,
          textScale: 2.0,
          disableAnimations: true,
          l10n: l10n,
          padding: const EdgeInsets.only(top: 44, bottom: 34, left: 12),
          child: BootFailedPage(
            onRetry: () {},
            diagnosticKey: 'diag.storage.io_error',
            diagnosticDetail: 'socket closed',
            bootDataDir: '/tmp/bistre-data',
            isDesktopOverride: true,
            occurredAt: DateTime(2026, 12, 29, 10, 15),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final surfaceRect = tester.getRect(
        find.byKey(const Key('boot_failed_surface')),
      );
      expect(surfaceRect.left, greaterThanOrEqualTo(0.0));
      expect(surfaceRect.right, lessThanOrEqualTo(390.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'LabelControlLayout handles zero-width controls, minHeight centering, 200% scale, and BistreSafeArea RTL cutouts',
    (tester) async {
      const narrow = Size(320, 640);
      tester.view.physicalSize = narrow;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(
        _wrapSurface(
          size: narrow,
          dir: TextDirection.rtl,
          textScale: 1.5,
          padding: const EdgeInsets.only(left: 24, right: 8, top: 20),
          child: BistreSafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: LabelControlLayout(
                    key: const Key('lcl_zero_ctrl'),
                    label: const InkText.label('Short'),
                    control: const SizedBox.shrink(),
                  ),
                ),
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: LabelControlLayout(
                    key: const Key('lcl_centered'),
                    label: const InkText.label('Theme'),
                    control: EngravedButton(
                      key: const Key('lcl_centered_btn'),
                      label: 'Go',
                      compact: true,
                      onPressed: () {},
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final zeroRender = tester.renderObject<RenderLabelControlLayout>(
        find.byKey(const Key('lcl_zero_ctrl')),
      );
      expect(zeroRender.isStacked, isFalse);
      final rowRect = tester.getRect(find.byKey(const Key('lcl_centered')));
      final labelRect = tester.getRect(find.text('Theme'));
      final btnRect = tester.getRect(find.byKey(const Key('lcl_centered_btn')));
      _expectAlignedY([rowRect, labelRect, btnRect]);
      // RTL safe area: physical left=24 maps to end, right=8 maps to start.
      expect(rowRect.left, closeTo(24.0, 0.5));
      expect(rowRect.right, closeTo(312.0, 0.5));
      expect(tester.takeException(), isNull);
    },
  );
}
