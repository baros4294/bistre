import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_toolbar_layout.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void main() {
  testWidgets(
    'bistreComposerSheet uses soft hairline + ambient shadows and preserves High Contrast outlines',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        await pumpThemed(
          tester,
          Center(
            child: bistreComposerSheet(
              theme,
              focused: false,
              child: const SizedBox(width: 240, height: 64),
            ),
          ),
          theme: theme,
          withOverlay: false,
          settle: true,
        );
        final idleBox =
            tester
                    .widget<DecoratedBox>(find.byType(DecoratedBox).last)
                    .decoration
                as BoxDecoration;
        expect((idleBox.border! as Border).top.color, theme.borderHairline);
        expect(idleBox.boxShadow, hasLength(2));

        await pumpThemed(
          tester,
          Center(
            child: bistreComposerSheet(
              theme,
              focused: true,
              child: const SizedBox(width: 240, height: 64),
            ),
          ),
          theme: theme,
          withOverlay: false,
          settle: true,
        );
        final focusedBox =
            tester
                    .widget<DecoratedBox>(find.byType(DecoratedBox).last)
                    .decoration
                as BoxDecoration;
        expect((focusedBox.border! as Border).top.color, theme.accentBrass);
        expect(focusedBox.boxShadow, hasLength(4));
      }

      final hc = BistreThemeData.resolve(
        isDark: false,
        themeId: 'day',
        highContrast: true,
      );
      await pumpThemed(
        tester,
        Center(
          child: bistreComposerSheet(
            hc,
            focused: false,
            child: const SizedBox(width: 240, height: 64),
          ),
        ),
        theme: hc,
        withOverlay: false,
        settle: true,
      );
      final hcBox =
          tester.widget<DecoratedBox>(find.byType(DecoratedBox).last).decoration
              as BoxDecoration;
      expect((hcBox.border! as Border).top.color, hc.borderControl);
      expect(hcBox.boxShadow, isEmpty);
    },
  );

  testWidgets(
    'ComposerCircleAction distinguishes ready vs idle states and responds to hover/press',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      await pumpThemed(
        tester,
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ComposerCircleAction(
                key: const ValueKey('idle_send'),
                icon: BistreUiIcon.send,
                muted: true,
                semanticsLabel: 'Send idle',
                onPressed: () {},
              ),
              ComposerCircleAction(
                key: const ValueKey('ready_send'),
                icon: BistreUiIcon.send,
                primary: true,
                semanticsLabel: 'Send ready',
                onPressed: () {},
              ),
            ],
          ),
        ),
        withOverlay: false,
        settle: true,
      );

      BoxDecoration boxFor(String key) =>
          tester
                  .widget<DecoratedBox>(
                    find.descendant(
                      of: find.byKey(ValueKey(key)),
                      matching: find.byType(DecoratedBox),
                    ),
                  )
                  .decoration
              as BoxDecoration;

      final idle = boxFor('idle_send');
      final ready = boxFor('ready_send');
      expect((idle.border! as Border).top.color, theme.borderHairline);
      expect(idle.boxShadow, isNull);
      expect(ready.color, theme.accentWax);
      expect(ready.border, isNull);
      expect(ready.boxShadow, hasLength(1));

      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(
        () => FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic,
      );
      final readyCenter = tester.getCenter(
        find.byKey(const ValueKey('ready_send')),
      );
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(readyCenter);
      await tester.pumpAndSettle();
      final hoverColor = boxFor('ready_send').color;
      expect(hoverColor, isNot(theme.accentWax));

      final press = await tester.startGesture(readyCenter);
      await tester.pumpAndSettle();
      expect(boxFor('ready_send').color, isNot(hoverColor));
      await press.up();
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'ComposerToolbarLayout separates context gauge from trailing actions by trailingGap in LTR and RTL',
    (tester) async {
      for (final locale in const ['en', 'ar']) {
        await pumpThemed(
          tester,
          SizedBox(
            width: 560,
            child: ComposerToolbarLayout(
              leading: const SizedBox(
                key: ValueKey('tb_lead'),
                width: 120,
                height: 32,
              ),
              gauge: const SizedBox(
                key: ValueKey('tb_gauge'),
                width: 90,
                height: 32,
              ),
              trailing: const SizedBox(
                key: ValueKey('tb_trail'),
                width: 150,
                height: 32,
              ),
            ),
          ),
          locale: locale,
          withOverlay: false,
          settle: true,
        );
        final gaugeRect = tester.getRect(
          find.byKey(const ValueKey('tb_gauge')),
        );
        final trailRect = tester.getRect(
          find.byKey(const ValueKey('tb_trail')),
        );
        final separation = locale == 'ar'
            ? gaugeRect.left - trailRect.right
            : trailRect.left - gaugeRect.right;
        expect(separation, moreOrLessEquals(14.0));
      }
    },
  );

  testWidgets(
    'FolioTopBanner renders sleek low-profile strip with pill CTA, >=44 dp tap target, and 320 dp @ 200% wrap',
    (tester) async {
      await pumpThemed(
        tester,
        Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: 960,
            child: FolioTopBanner(
              visible: true,
              icon: BistreUiIcon.download,
              message: 'Update v0.0.0-next is available',
              actionLabel: 'Update',
              onAction: () {},
              dismissLabel: 'Dismiss',
              onDismiss: () {},
            ),
          ),
        ),
        withOverlay: false,
        settle: true,
      );
      final bannerSize = tester.getSize(find.byType(FolioTopBanner));
      expect(bannerSize.height, lessThanOrEqualTo(36.0));
      final pillBox =
          tester
                  .widget<DecoratedBox>(
                    find
                        .ancestor(
                          of: find.text('Update'),
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;
      expect(pillBox.borderRadius, BistreRadius.full);
      final expander = tester.widget<TapTargetExpander>(
        find
            .ancestor(
              of: find.text('Update'),
              matching: find.byType(TapTargetExpander),
            )
            .first,
      );
      expect(expander.minSize, greaterThanOrEqualTo(44.0));

      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpThemed(
        tester,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2.0),
          ),
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 320,
              child: FolioTopBanner(
                visible: true,
                icon: BistreUiIcon.download,
                message: 'Update v0.0.0-next is available',
                actionLabel: 'Update',
                onAction: () {},
                dismissLabel: 'Dismiss',
                onDismiss: () {},
              ),
            ),
          ),
        ),
        withOverlay: false,
        settle: true,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Update'), findsOneWidget);
    },
  );

  testWidgets(
    'BistreAnchoredPopover harmonizes multi-layer ambient elevation and High Contrast borderControl',
    (tester) async {
      final link = LayerLink();
      for (final highContrast in const [false, true]) {
        final theme = BistreThemeData.resolve(
          isDark: false,
          themeId: 'day',
          highContrast: highContrast,
        );
        await pumpThemed(
          tester,
          Builder(
            builder: (anchorContext) => Stack(
              children: [
                CompositedTransformTarget(
                  link: link,
                  child: const SizedBox(width: 40, height: 32),
                ),
                BistreAnchoredPopover(
                  anchorContext: anchorContext,
                  link: link,
                  onDismiss: () {},
                  preferredWidth: 220,
                  surfaceKey: const ValueKey('popover_surface'),
                  child: const InkText.compact('Tools'),
                ),
              ],
            ),
          ),
          theme: theme,
          settle: true,
        );
        final surface = tester.widget<FolioSurface>(
          find.byKey(const ValueKey('popover_surface')),
        );
        final box =
            tester
                    .widget<DecoratedBox>(
                      find
                          .descendant(
                            of: find.byKey(const ValueKey('popover_surface')),
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        if (highContrast) {
          expect(surface.boxShadow, isEmpty);
          expect((box.border! as Border).top.color, theme.borderControl);
        } else {
          expect(surface.boxShadow, hasLength(2));
          expect((box.border! as Border).top.color, theme.borderHairline);
        }
      }
    },
  );
}
