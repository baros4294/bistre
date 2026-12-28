import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'desktop shell keeps top bar whisper-quiet and opens ModelPickerPopover with reasoning effort from ComposerModelPill',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        expect(find.byType(HeaderModelSubtitle), findsNothing);
        expect(find.textContaining(' on OpenAI'), findsNothing);
        expect(find.byType(ComposerModelPill), findsOne);
        expect(find.byType(ContextGaugeRing), findsOne);

        final pill = find.byKey(const Key('composer_model_switcher'));
        expect(pill, findsOne);
        await t.tap(pill);
        await t.pumpAndSettle();

        expect(find.byType(ModelPickerPopover), findsOne);
        expect(find.byKey(const Key('model_picker_reasoning_row')), findsOne);
      });
    },
  );

  testWidgets(
    'phone shell omits top-bar model subtitle and exposes ComposerModelPill inside compact tray',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, (s) async {
        expect(find.byType(HeaderModelSubtitle), findsNothing);
        expect(find.textContaining(' on OpenAI'), findsNothing);

        final pill = find.byKey(const Key('composer_model_switcher'));
        expect(pill, findsOne);
        await t.tap(pill);
        await t.pumpAndSettle();

        expect(find.byType(ModelPickerPopover), findsOne);
        expect(find.byKey(const Key('model_picker_reasoning_row')), findsOne);
      });
    },
  );

  testWidgets(
    'typing / on fresh launch loads discovered skills while slash menu stays open',
    (t) async {
      final gw = seedTripGateway()
        ..on<List<EngineSkillIndex>>(
          'discoverSkills',
          (_) => const <EngineSkillIndex>[
            EngineSkillIndex(
              name: 'lint-check',
              description: 'Run workspace linter',
              path: '/data/skills/lint-check/SKILL.md',
            ),
          ],
        );
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        gw.gate('discoverSkills');

        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        await t.tap(input);
        await t.enterText(input, '/');
        await t.pump();

        expect(find.byType(ComposerTriggerMenu), findsOneWidget);
        final revBefore = s.controller.catalog.composerRevision.value;

        gw.release('discoverSkills');
        await t.pumpAndSettle();

        expect(
          s.controller.catalog.composerRevision.value,
          greaterThan(revBefore),
        );
        final menu = t.widget<ComposerTriggerMenu>(
          find.byType(ComposerTriggerMenu),
        );
        expect(menu.items.any((i) => i.token == '/lint-check'), isTrue);
      });
    },
  );

  testWidgets(
    'assistant tool override mutations update open ComposerToolsControl popover while non-composer catalog updates stay isolated',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final ctrl = s.controller;
        final asstId = ctrl.activeAssistant!.id;
        await ctrl.assistantCatalogController.saveAssistantTools(
          asstId,
          const AssistantToolConfig(trustPreset: 'strict'),
        );
        await t.pumpAndSettle();

        await t.tap(find.byType(ComposerAddControl));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('composer_add_tools')));
        await t.pumpAndSettle();

        BistreDropdown<String> dropdown() => t.widget<BistreDropdown<String>>(
          find.byKey(const ValueKey<String>('composer_tool_access_dropdown')),
        );
        BistreSwitch webSwitch() => t.widget<BistreSwitch>(
          find.byWidgetPredicate(
            (w) =>
                w is BistreSwitch &&
                w.semanticsLabel == s.t(L10nKey.chatToolsWebSearch),
          ),
        );

        expect(dropdown().selected, 'strict');
        expect(webSwitch().value, isFalse);

        await ctrl.assistantCatalogController.setEffectiveTrustPreset(
          'guided_craft',
        );
        await t.pumpAndSettle();
        expect(dropdown().selected, 'guided_craft');

        await ctrl.assistantCatalogController.setEffectiveWebSearchEndpoint(
          'auto',
        );
        await t.pumpAndSettle();
        expect(webSwitch().value, isTrue);

        final composerRev = ctrl.catalog.composerRevision.value;
        ctrl.notify(StoreMask.catalog);
        await t.pump();
        expect(ctrl.catalog.composerRevision.value, composerRev);
      });
    },
  );

  testWidgets(
    'dragging thinking slider inside ModelPickerPopover updates effort immediately while open across themes, RTL, and 200% scale',
    (t) async {
      for (final (dark, locale, scale) in const [
        (false, 'en', 1.0),
        (true, 'ar', 2.0),
      ]) {
        final gw = seedTripGateway();
        if (dark) {
          gw.settings = gw.settings.copyWith(theme: 'dark');
        }
        await withShell(t, gw: gw, locale: locale, scale: scale, (s) async {
          final ctrl = s.controller;
          await t.tap(find.byKey(const Key('composer_model_switcher')));
          await t.pumpAndSettle();

          final row = find.byKey(const Key('model_picker_reasoning_row'));
          expect(row, findsOneWidget);
          expect(
            find.descendant(
              of: row,
              matching: find.byType(ThinkingEffortPicker),
            ),
            findsOneWidget,
          );

          final slider = find.descendant(
            of: row,
            matching: find.byType(BistreSlider),
          );
          expect(slider, findsOneWidget);
          final width = t.getSize(slider).width;
          await t.drag(slider, Offset(locale == 'ar' ? -width : width, 0));
          await t.pumpAndSettle();

          expect(ctrl.settings.reasoningEffort, 'max');
          expect(find.byType(ModelPickerPopover), findsOneWidget);
          expect(
            find.descendant(
              of: find.byKey(const Key('composer_model_switcher')),
              matching: find.byType(ThinkingDepthBars),
            ),
            findsOneWidget,
          );
          expect(t.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'ModelPickerPopover and + Tools popover use a single continuous scrolling column with zero nested scroll views',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        // 1. ModelPickerPopover: exactly one vertical Scrollable (no nested ListView inside SingleChildScrollView).
        await t.tap(find.byKey(const Key('composer_model_switcher')));
        await t.pumpAndSettle();
        final picker = find.byType(ModelPickerPopover);
        expect(picker, findsOneWidget);
        expect(
          find.descendant(
            of: picker,
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Scrollable &&
                  (w.axisDirection == AxisDirection.down ||
                      w.axisDirection == AxisDirection.up),
            ),
          ),
          findsOneWidget,
        );
        final reasoningRect = t.getRect(
          find.byKey(const Key('model_picker_reasoning_row')),
        );
        final pickerRect = t.getRect(
          find.descendant(of: picker, matching: find.byType(CustomScrollView)),
        );
        expect(reasoningRect.left, greaterThanOrEqualTo(pickerRect.left));
        expect(reasoningRect.right, lessThanOrEqualTo(pickerRect.right));

        // Dismiss model picker and open + menu -> Tools sub-panel.
        await t.tapAt(const Offset(10, 10));
        await t.pumpAndSettle();
        expect(find.byType(ModelPickerPopover), findsNothing);

        await t.tap(find.byKey(const Key('composer_add_button')));
        await t.pumpAndSettle();
        // Main + menu: single vertical column, single Scrollable.
        final attachRect = t.getRect(
          find.byKey(const Key('composer_add_attach_file')),
        );
        final folderRect = t.getRect(
          find.byKey(const Key('composer_add_folder')),
        );
        final toolsRect = t.getRect(
          find.byKey(const Key('composer_add_tools')),
        );
        expect(folderRect.top, greaterThanOrEqualTo(attachRect.bottom));
        expect(toolsRect.top, greaterThan(folderRect.bottom));
        expect(
          (attachRect.left - toolsRect.left).abs(),
          lessThanOrEqualTo(1.0),
        );

        // Tools sub-panel replaces + menu in-place (zero double/split menu).
        await t.tap(find.byKey(const Key('composer_add_tools')));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('composer_add_attach_file')), findsNothing);
        expect(find.byKey(const Key('composer_tools_back')), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    },
  );
}
