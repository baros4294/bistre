import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
