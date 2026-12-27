import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/overlays/overlay_focus_trap.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import '../support/shell_harness.dart' show configureTestView;

Widget _harness({
  required Widget child,
  BistreThemeData? theme,
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
  double textScale = 1.0,
  BistreLocalizationController? l10n,
}) {
  final effectiveTheme = theme ?? BistreThemeData.resolve(isDark: false);
  final effectiveL10n = l10n ?? BistreLocalizationController();
  return MediaQuery(
    data: MediaQueryData(
      size: const Size(1280, 800),
      disableAnimations: disableAnimations,
      textScaler: TextScaler.linear(textScale),
    ),
    child: Directionality(
      textDirection: direction,
      child: BistreLocalizations(
        controller: effectiveL10n,
        child: BistreTheme(
          data: effectiveTheme,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (_) => Align(
                  alignment: AlignmentDirectional.topStart,
                  child: child,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    BistreFocusModality.reset();
    HoverHint.resetOverlaySuppression();
  });

  testWidgets('unified focus rings keep zero layout jitter and single border', (
    tester,
  ) async {
    configureTestView(tester, const Size(1280, 800));
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    final btnFocus = FocusNode(debugLabel: 'secondary_btn');
    addTearDown(btnFocus.dispose);

    await tester.pumpWidget(
      _harness(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            EngravedButton(
              key: const Key('w52_btn'),
              label: 'Secondary',
              focusNode: btnFocus,
              onPressed: () {},
            ),
            const SizedBox(height: 12),
            BistreDropdown<String>(
              key: const Key('w52_dropdown'),
              selected: 'a',
              options: const [
                BistreDropdownOption(value: 'a', label: 'Alpha'),
                BistreDropdownOption(value: 'b', label: 'Beta'),
              ],
              onSelected: (_) {},
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: 240,
              child: ContextMenuRow(
                key: const Key('w52_menu_row'),
                icon: BistreUiIcon.search,
                label: 'Search',
                shortcut: 'Ctrl+K',
                autofocus: true,
                onSelected: () {},
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    final btnBefore = tester.getSize(find.byKey(const Key('w52_btn')));
    btnFocus.requestFocus();
    await tester.pumpAndSettle();
    final btnAfter = tester.getSize(find.byKey(const Key('w52_btn')));
    expect(btnAfter, btnBefore);

    final rowDecorations = tester
        .widgetList<EaseDecoration>(
          find.descendant(
            of: find.byKey(const Key('w52_menu_row')),
            matching: find.byType(EaseDecoration),
          ),
        )
        .toList();
    expect(rowDecorations, hasLength(1));
    expect((rowDecorations.single.decoration as BoxDecoration).border, isNull);
    expect(
      find.descendant(
        of: find.byKey(const Key('w52_menu_row')),
        matching: find.byType(BistreFocusRing),
      ),
      findsOneWidget,
    );

    final hc = BistreThemeData.resolve(isDark: true, highContrast: true);
    final light = BistreThemeData.resolve(isDark: false);
    expect(focusRingColor(hc), hc.borderControl);
    expect(focusRingColor(light), light.accentWax);
  });

  testWidgets(
    'overlay focus trap captures and restores focus across active toggles',
    (tester) async {
      configureTestView(tester, const Size(1280, 800));
      final triggerFocus = FocusNode(debugLabel: 'trigger');
      final insideFocus = FocusNode(debugLabel: 'inside');
      addTearDown(() {
        triggerFocus.dispose();
        insideFocus.dispose();
      });

      var active = false;
      late StateSetter setHostState;
      await tester.pumpWidget(
        _harness(
          child: StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  EngravedButton(
                    label: 'Open',
                    focusNode: triggerFocus,
                    onPressed: () => setState(() => active = true),
                  ),
                  BistreOverlayFocusTrap(
                    active: active,
                    onDismiss: () => setState(() => active = false),
                    child: EngravedButton(
                      label: 'Inside',
                      focusNode: insideFocus,
                      onPressed: () {},
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      );
      await tester.pump();

      triggerFocus.requestFocus();
      await tester.pump();
      expect(triggerFocus.hasFocus, isTrue);

      setHostState(() => active = true);
      await tester.pump();
      await tester.pump();
      expect(triggerFocus.hasFocus, isFalse);

      setHostState(() => active = false);
      await tester.pump();
      await tester.pump();
      expect(triggerFocus.hasFocus, isTrue);
    },
  );

  testWidgets('shortcut formatting, HoverHint keycaps, and phone suppression', (
    tester,
  ) async {
    expect(
      formatShortcutCombo('Ctrl+Shift+K', platform: TargetPlatform.macOS),
      'Cmd+Shift+K',
    );
    expect(
      formatShortcutCombo('Alt+1', platform: TargetPlatform.macOS),
      'Option+1',
    );
    expect(
      formatShortcutCombo('Ctrl+B', platform: TargetPlatform.linux),
      'Ctrl+B',
    );
    final parsed = splitShortcutHint('Toggle sidebar (Ctrl+B)');
    expect(parsed.label, 'Toggle sidebar');
    expect(parsed.shortcut, 'Ctrl+B');
    final prose = splitShortcutHint('Archive (3)');
    expect(prose.label, 'Archive (3)');
    expect(prose.shortcut, isEmpty);

    configureTestView(tester, const Size(1280, 800));
    await tester.pumpWidget(
      _harness(
        child: SizedBox(
          width: 240,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              HoverHint(
                message: 'Command palette (Ctrl+K)',
                child: EngravedButton(
                  key: const Key('w52_hint_btn'),
                  label: 'Palette',
                  onPressed: () {},
                ),
              ),
              ContextMenuRow(
                icon: BistreUiIcon.search,
                label: 'Find',
                shortcut: 'Ctrl+F',
                onSelected: () {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(BistreKeycapGroup), findsOneWidget);

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(gesture.removePointer);
    await gesture.addPointer(location: Offset.zero);
    await gesture.moveTo(
      tester.getCenter(find.byKey(const Key('w52_hint_btn'))),
    );
    await tester.pump(const Duration(milliseconds: 550));
    await tester.pump();
    expect(find.byType(BistreKeycapGroup), findsNWidgets(2));
    await gesture.moveTo(const Offset(900, 700));
    await tester.pump(const Duration(milliseconds: 250));

    configureTestView(tester, const Size(360, 780));
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(360, 780)),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.resolve(isDark: false),
            child: ContextMenuRow(
              icon: BistreUiIcon.search,
              label: 'Find',
              shortcut: 'Ctrl+F',
              onSelected: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(BistreKeycapGroup), findsNothing);
  });

  testWidgets('desktop shell exposes quiet Ctrl+B and Ctrl+N tooltips', (
    tester,
  ) async {
    configureTestView(tester, const Size(1280, 800));
    final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      BistreApp(l10nController: l10n, folioController: ctrl),
    );
    await tester.pumpAndSettle();

    final tooltips = tester
        .widgetList<BistreIconButton>(find.byType(BistreIconButton))
        .map((b) => b.tooltip ?? '')
        .toList();
    expect(tooltips.any((t) => t.contains('Ctrl+B')), isTrue);
    expect(tooltips.any((t) => t.contains('Ctrl+N')), isTrue);
  });

  testWidgets('reduced motion stops mid-flight tickers cleanly', (
    tester,
  ) async {
    configureTestView(tester, const Size(1280, 800));
    var disableAnim = false;
    var highlighted = false;
    var icon = BistreUiIcon.copy;
    late StateSetter setHostState;

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (_, setState) {
          setHostState = setState;
          return _harness(
            disableAnimations: disableAnim,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                BistreKeycap(label: 'K', highlighted: highlighted),
                BistreMorphIcon(icon),
                BistreCopyIconButton(
                  key: const Key('w52_copy_btn'),
                  onCopy: () {},
                  semanticsLabel: 'Copy',
                ),
                BistreFocusRing(
                  focused: highlighted,
                  borderRadius: BistreRadius.chip,
                  child: const SizedBox(width: 24, height: 24),
                ),
              ],
            ),
          );
        },
      ),
    );
    await tester.pump();

    setHostState(() {
      highlighted = true;
      icon = BistreUiIcon.check;
    });
    await tester.pump(const Duration(milliseconds: 30));

    setHostState(() => disableAnim = true);
    await tester.pump();
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets(
    'cross-surface matrix stays overflow-free across presets, RTL, and 200% scale',
    (tester) async {
      final configs = <(BistreThemeData, TextDirection, Size, double)>[
        (
          BistreThemeData.resolve(isDark: false),
          TextDirection.ltr,
          const Size(1280, 800),
          1.0,
        ),
        (
          BistreThemeData.resolve(isDark: true),
          TextDirection.ltr,
          const Size(1280, 800),
          1.0,
        ),
        (
          BistreThemeData.resolve(isDark: false, highContrast: true),
          TextDirection.rtl,
          const Size(320, 780),
          2.0,
        ),
        (
          BistreThemeData.resolve(isDark: true, highContrast: true),
          TextDirection.ltr,
          const Size(320, 780),
          2.0,
        ),
      ];

      for (final (theme, dir, size, scale) in configs) {
        configureTestView(tester, size);
        await tester.pumpWidget(
          _harness(
            theme: theme,
            direction: dir,
            textScale: scale,
            child: SizedBox(
              width: size.width,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  EngravedButton(label: 'Action', onPressed: () {}),
                  ComposerCircleAction(
                    icon: BistreUiIcon.send,
                    semanticsLabel: 'Send',
                    onPressed: () {},
                  ),
                  ContextMenuRow(
                    icon: BistreUiIcon.search,
                    label: 'Search',
                    shortcut: 'Ctrl+K',
                    onSelected: () {},
                  ),
                  BistreSlider(
                    value: 0.5,
                    min: 0,
                    max: 1,
                    semanticsLabel: 'Slider',
                    onChanged: (_) {},
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
      }
    },
  );
}
