import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_popover_anchor.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/provider_quick_setup_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  return (math.max(l1, l2) + 0.05) / (math.min(l1, l2) + 0.05);
}

void registerWave7PopoverOnboardingCraftCases() {
  testWidgets(
    'Message overflow popover clamps inside viewport after scroll and renders group dividers',
    (t) async {
      final gw = seedTripGateway(
        twoTurns: true,
        meta: const {'model_id': 'test-pro-model'},
      );
      await openChatShell(t, gw, (s) async {
        final moreBtn = iconButtonByLabel(s.t(L10nKey.chatActionMore)).last;
        await tapVisible(t, moreBtn);

        final popSurface = find
            .descendant(
              of: find.byType(BistreAnchoredPopover),
              matching: find.byType(FolioSurface),
            )
            .first;
        final rect = t.getRect(popSurface);
        final viewSize = t.view.physicalSize / t.view.devicePixelRatio;
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(
          rect.bottom,
          lessThanOrEqualTo(viewSize.height - PopoverPlacement.margin + 1),
        );
        expect(
          find.descendant(of: popSurface, matching: find.byType(FolioDivider)),
          findsNWidgets(2),
        );
        expect(
          find.descendant(
            of: popSurface,
            matching: find.byType(ContextMenuRow),
          ),
          findsWidgets,
        );
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Composer @ mention and / slash popovers separate from composer sheet and show keycap footer',
    (t) async {
      final gw = seedTripGateway(meta: const {'model_id': 'test-pro-model'});
      gw.promptTemplates.add(
        const EnginePromptTemplate(
          id: 'p1',
          title: 'WAL Audit',
          body: 'Inspect WAL checkpoints.',
          tags: ['rust'],
          createdAtMs: 1,
        ),
      );
      await openChatShell(t, gw, (s) async {
        final field = find.descendant(
          of: find.byType(FolioComposer),
          matching: find.byType(EditableText),
        );
        final scope = t.widget<ComposerPopoverAnchorScope>(
          find.byType(ComposerPopoverAnchorScope),
        );
        for (final trigger in const ['@', '/']) {
          await t.tap(field);
          await t.enterText(field, trigger);
          await t.pumpAndSettle();

          final menu = find.byType(ComposerTriggerMenu);
          expect(menu, findsOneWidget);
          final menuRect = t.getRect(menu);
          final sheetBox =
              scope.sheetKey.currentContext!.findRenderObject()! as RenderBox;
          final sheetTop = sheetBox.localToGlobal(Offset.zero).dy;
          expect(sheetTop - menuRect.bottom, greaterThanOrEqualTo(6.0));
          expect(
            find.byKey(const Key('composer_trigger_nav_hint')),
            findsOneWidget,
          );
          expect(t.takeException(), isNull);
        }
      });
    },
  );

  testWidgets(
    'Composer prompts popover highlights full row including actions and groups Import with Export',
    (t) async {
      final gw = seedTripGateway(meta: const {'model_id': 'test-pro-model'});
      gw.promptTemplates.addAll(const [
        EnginePromptTemplate(
          id: 'p1',
          title: 'WAL Checkpoint Audit',
          body: 'Review {{file}} for WAL lock contention.',
          tags: ['rust'],
          createdAtMs: 1,
        ),
        EnginePromptTemplate(
          id: 'p2',
          title: 'Concise Release Summary',
          body: 'Summarize changes in 3 bullets.',
          tags: ['release'],
          createdAtMs: 2,
        ),
      ]);
      await openChatShell(t, gw, (s) async {
        await s.controller.libraryController.ensureLibraryLoaded();
        await t.pumpAndSettle();
        await tapVisible(t, find.byKey(const Key('composer_prompts_button')));

        final activeRow = find.byKey(const Key('composer_prompt_active_row'));
        expect(activeRow, findsOneWidget);
        final rowRect = t.getRect(activeRow);
        final deleteBtn = find.byKey(const ValueKey('prompt_delete_p1'));
        expect(deleteBtn, findsOneWidget);
        final deleteRect = t.getRect(deleteBtn);
        expect(deleteRect.right, lessThanOrEqualTo(rowRect.right + 0.5));
        expect(deleteRect.left, greaterThanOrEqualTo(rowRect.left - 0.5));

        final saveRect = t.getRect(
          find.byKey(const Key('composer_prompts_save_draft_btn')),
        );
        final importRect = t.getRect(
          find.byKey(const Key('composer_prompts_import_btn')),
        );
        final exportRect = t.getRect(
          find.byKey(const Key('composer_prompts_export_btn')),
        );
        expect(exportRect.left - importRect.right, closeTo(8.0, 2.0));
        expect(importRect.left - saveRect.right, greaterThan(16.0));
        expect(t.takeException(), isNull);
      }, layout: ShellLayout.desktop);
    },
  );

  testWidgets(
    'ProviderQuickSetupCard unifies onto single bgElevated surface with AA contrast across presets, RTL, and 320dp 200%',
    (t) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      for (final (size, scale, locale) in const <(Size, double, String)>[
        (Size(1280, 820), 1.0, 'en'),
        (Size(320, 740), 2.0, 'en'),
        (Size(360, 740), 1.5, 'ar'),
        (Size(360, 740), 1.5, 'vi'),
      ]) {
        await pumpFresh(
          t,
          SingleChildScrollView(
            child: ProviderQuickSetupCard(
              controller: ctrl,
              onOpenProviders: () {},
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        final card = find.byKey(const Key('quick_setup_card_surface'));
        expect(card, findsOneWidget);
        expect(
          find.descendant(of: card, matching: find.byType(FolioDivider)),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      }

      for (final presetId in const [
        'day',
        'deep_sepia',
        'night',
        'pure_black',
      ]) {
        final isDark = presetId == 'night' || presetId == 'pure_black';
        for (final hc in const [false, true]) {
          final theme = BistreThemeData.resolve(
            isDark: isDark,
            themeId: presetId,
            highContrast: hc,
          );
          expect(
            _contrastRatio(theme.inkPrimary, theme.bgElevated),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            _contrastRatio(theme.inkSecondary, theme.bgElevated),
            greaterThanOrEqualTo(4.5),
          );
        }
      }
    },
  );
}
