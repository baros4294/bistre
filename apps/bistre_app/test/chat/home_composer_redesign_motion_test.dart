import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/features/chat/composer/composer_folder_button.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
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
    'iconic Tools and Thinking controls omit verbose text pills while preserving full semantics and popover behavior',
    (t) async {
      await withShell(t, (s) async {
        final toolsLabel = s.t(L10nKey.chatToolsButton);
        expect(
          find.descendant(
            of: find.byType(ComposerToolsControl),
            matching: find.text(toolsLabel),
          ),
          findsNothing,
        );
        expect(find.bySemanticsLabel(toolsLabel), findsOneWidget);

        final adaptLabel = s.t(L10nKey.chatThinkingChip, {
          'level': s.t(L10nKey.chatEffortAdaptive),
        });
        expect(
          find.descendant(
            of: find.byType(ThinkingControl),
            matching: find.text(adaptLabel),
          ),
          findsNothing,
        );
        expect(find.bySemanticsLabel(adaptLabel), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(ThinkingControl),
            matching: find.byType(CustomPaint),
          ),
          findsAtLeastNWidgets(1),
        );

        await t.tap(find.byType(ComposerToolsControl));
        await t.pumpAndSettle();
        expect(find.text(s.t(L10nKey.chatToolsTitle)), findsOneWidget);
        expect(find.text(s.t(L10nKey.chatModeHeading)), findsOneWidget);
        expect(find.text(s.t(L10nKey.chatToolsWebSearch)), findsOneWidget);
      });
    },
  );

  testWidgets(
    'unified FolioComposer embeds ComposerModelPill inline and Thinking depth morph respects reduceMotionOverride',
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
        final highLabel = s.t(L10nKey.chatThinkingChip, {
          'level': s.t(L10nKey.chatEffortHigh),
        });
        expect(find.bySemanticsLabel(highLabel), findsOneWidget);
      });

      var val = 'low';
      late StateSetter setLocal;
      await pumpFresh(
        t,
        StatefulBuilder(
          builder: (_, setState) {
            setLocal = setState;
            return ThinkingControl(
              value: val,
              reduceMotionOverride: true,
              onChanged: (_) {},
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
    'desktop and mobile FolioComposer keep all resting controls borderless and transparent even when non-default state is active',
    (t) async {
      BoxDecoration boxOf(Finder target) =>
          t
                  .widget<DecoratedBox>(
                    find
                        .descendant(
                          of: target,
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;

      for (final layout in const [ShellLayout.desktop, ShellLayout.phone]) {
        await withShell(t, layout: layout, (s) async {
          final composer = find.byType(FolioComposer);
          final model = find.byType(ComposerModelPill);
          final tools = find.byType(ComposerToolsControl);
          final thinking = find.byType(ThinkingControl);
          final folder = find.byType(ComposerFolderButton);
          final input = find.byKey(const Key('composer_input'));
          final prompts = find.byKey(const Key('composer_prompts_button'));

          // Default resting controls have zero box fill and zero border.
          for (final control in [model, tools, thinking, folder, prompts]) {
            final dec = boxOf(control);
            expect(dec.color, isNull);
            expect(dec.border, isNull);
          }

          if (layout == ShellLayout.phone) {
            final modelRect = t.getRect(model);
            final inputRect = t.getRect(input);
            final promptsRect = t.getRect(prompts);
            expect(modelRect.bottom, lessThanOrEqualTo(inputRect.top));
            expect(inputRect.bottom, lessThanOrEqualTo(promptsRect.top));
            expect(t.getSize(composer).height, lessThanOrEqualTo(136.0));
          }

          // Active non-default states stay borderless and transparent at rest.
          await s.controller.setReasoningEffort('high');
          await s.controller.threadController.setActiveThreadMode('plan');
          await t.pumpAndSettle();
          for (final control in [tools, thinking]) {
            final dec = boxOf(control);
            expect(dec.color, isNull);
            expect(dec.border, isNull);
          }

          // Opening a popover reveals the soft tonal open fill.
          await t.tap(tools);
          await t.pumpAndSettle();
          expect(boxOf(tools).color, isNotNull);
          expect(t.takeException(), isNull);
        });
      }
    },
  );
}
