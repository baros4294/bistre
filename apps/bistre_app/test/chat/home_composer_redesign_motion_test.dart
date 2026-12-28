import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'iconic Tools and integrated Model switcher omit verbose text pills while preserving full semantics and popover behavior',
    (t) async {
      await withShell(t, (s) async {
        final toolsLabel = s.t(L10nKey.chatToolsButton);
        expect(find.byKey(const Key('composer_add_button')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(ComposerAddControl),
            matching: find.text(toolsLabel),
          ),
          findsNothing,
        );

        final switcher = find.byKey(const Key('composer_model_switcher'));
        expect(
          t.getSemantics(switcher).label,
          contains(s.t(L10nKey.chatEffortAdaptive)),
        );
        expect(
          find.descendant(
            of: find.byType(ComposerModelPill),
            matching: find.byType(ThinkingDepthBars),
          ),
          findsNothing,
        );

        await t.tap(find.byType(ComposerAddControl));
        await t.pumpAndSettle();
        expect(
          find.byKey(const Key('composer_add_attach_file')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('composer_add_folder')), findsOneWidget);
        expect(find.byKey(const Key('composer_add_slash')), findsOneWidget);
        expect(find.byKey(const Key('composer_add_mention')), findsOneWidget);
        await t.tap(find.byKey(const Key('composer_add_tools')));
        await t.pumpAndSettle();
        expect(find.text(s.t(L10nKey.chatToolsTitle)), findsOneWidget);
        expect(find.text(s.t(L10nKey.chatModeHeading)), findsOneWidget);
        expect(find.text(s.t(L10nKey.chatToolsWebSearch)), findsOneWidget);
      });
    },
  );

  testWidgets(
    'unified FolioComposer embeds ComposerModelPill inline and ThinkingDepthBars morph respects reduceMotionOverride',
    (t) async {
      await withShell(t, (s) async {
        expect(
          find.descendant(
            of: find.byType(FolioComposer),
            matching: find.byType(ComposerModelPill),
          ),
          findsOneWidget,
        );
        await s.controller.setReasoningEffort('high');
        await t.pump(const Duration(milliseconds: 16));
        await t.pumpAndSettle();
        final switcher = find.byKey(const Key('composer_model_switcher'));
        expect(
          t.getSemantics(switcher).label,
          contains(s.t(L10nKey.chatEffortHigh)),
        );
        expect(
          find.descendant(
            of: find.byType(ComposerModelPill),
            matching: find.textContaining(
              '\u00B7 ${s.t(L10nKey.chatEffortHigh)}',
              findRichText: true,
            ),
          ),
          findsOneWidget,
        );
      });

      var val = 'low';
      late StateSetter setLocal;
      await pumpFresh(
        t,
        StatefulBuilder(
          builder: (_, setState) {
            setLocal = setState;
            return ThinkingDepthBars(
              value: val,
              activeColor: const Color(0xFF794B0B),
              mutedColor: const Color(0x55605954),
              reduceMotionOverride: true,
            );
          },
        ),
        settle: true,
      );
      setLocal(() => val = 'max');
      await t.pump();
      expect(t.binding.hasScheduledFrame, isFalse);
    },
  );

  testWidgets(
    'FolioFadeSlide supports VSYNC staggered delay and mounts zero transitions under reduceMotionOverride',
    (t) async {
      await pumpFresh(
        t,
        const FolioFadeSlide(
          beginOffset: Offset(0, 0.08),
          fade: true,
          delay: Duration(milliseconds: 60),
          child: SizedBox(width: 40, height: 40),
        ),
      );
      expect(find.byType(SlideTransition), findsOneWidget);
      expect(find.byType(FadeTransition), findsOneWidget);
      await t.pumpAndSettle();

      await pumpFresh(
        t,
        const FolioFadeSlide(
          beginOffset: Offset(0, 0.08),
          fade: true,
          delay: Duration(milliseconds: 60),
          reduceMotionOverride: true,
          child: SizedBox(width: 40, height: 40),
        ),
      );
      expect(find.byType(SlideTransition), findsNothing);
      expect(find.byType(FadeTransition), findsNothing);
    },
  );

  testWidgets(
    'phone empty-state welcome desk never overlaps FolioComposer at 200% Arabic RTL or 320 dp',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, scale: 2.0, (s) async {
        s.l10n.setLocale('ar');
        await t.pumpAndSettle();

        final intro = find.text(s.t(L10nKey.chatEmptyIntro));
        final starter = find.text(s.t(L10nKey.chatEmptyStarterExplainTitle));
        final feed = find.byType(FolioMessageFeed);
        final composer = find.byType(FolioComposer);
        expect(intro, findsOneWidget);
        expect(starter, findsOneWidget);

        final introRect = t.getRect(intro);
        final feedRect = t.getRect(feed);
        final composerRect = t.getRect(composer);
        expect(feedRect.bottom, lessThanOrEqualTo(composerRect.top + 0.5));
        expect(introRect.bottom, lessThanOrEqualTo(composerRect.top));
        expect(t.getRect(starter).top, greaterThanOrEqualTo(introRect.bottom));

        t.view.physicalSize = const Size(320, 640);
        await t.pumpAndSettle();
        final compactIntroRect = t.getRect(intro);
        final compactComposerRect = t.getRect(composer);
        expect(
          compactIntroRect.bottom,
          lessThanOrEqualTo(compactComposerRect.top),
        );
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'shell FolioTopBanner reserves clean non-overlapping breathing room above FolioMessageFeed on 320 dp and phone',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        s.controller.setPendingCrashReport('test diagnostic');
        await t.pumpAndSettle();

        for (final size in const <Size>[Size(320, 640), Size(390, 844)]) {
          t.view.physicalSize = size;
          await t.pumpAndSettle();
          final bannerText = find.text(s.t(L10nKey.shellCrashBanner));
          expect(bannerText, findsOneWidget);
          final banner = find.ancestor(
            of: bannerText,
            matching: find.byType(FolioTopBanner),
          );
          final bannerRect = t.getRect(banner);
          final pillRect = t.getRect(
            find.descendant(of: banner, matching: find.byType(ClipRRect)).first,
          );
          final feedRect = t.getRect(find.byType(FolioMessageFeed));
          expect(feedRect.top, greaterThanOrEqualTo(bannerRect.bottom - 0.5));
          expect(feedRect.top - pillRect.bottom, greaterThanOrEqualTo(10.0));
          expect(t.takeException(), isNull);
        }
      });
    },
  );

  testWidgets(
    'composer controls sit borderless at rest on desktop and phone and show tonal chrome on popover open',
    (t) async {
      BoxDecoration chipDecoration(Finder owner) =>
          t
                  .widget<DecoratedBox>(
                    find
                        .descendant(
                          of: owner,
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;

      for (final layout in const <ShellLayout>[
        ShellLayout.desktop,
        ShellLayout.phone,
      ]) {
        await withShell(t, layout: layout, (s) async {
          final modelBox = chipDecoration(find.byType(ComposerModelPill));
          expect(modelBox.color, isNull);
          expect(modelBox.border, isNull);

          await t.tap(find.byType(ComposerAddControl));
          await t.pumpAndSettle();
          final openAddBox = chipDecoration(find.byType(ComposerAddControl));
          expect(openAddBox.color, isNotNull);
          expect(openAddBox.border, isNotNull);
        });
      }
    },
  );
}
