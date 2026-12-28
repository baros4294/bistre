import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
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
              matching: find.textContaining(
                '\u00B7 ${s.t(L10nKey.chatEffortMax)}',
                findRichText: true,
              ),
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
          find.descendant(
            of: picker,
            matching: find.byKey(const Key('model_picker_list')),
          ),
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

  testWidgets(
    'FolioComposer enforces 720dp max-width, 14dp radius, RepaintBoundary, 36/44dp action bar, and maxLines 8/5',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final composer = find.byType(FolioComposer);
        final sheetBox = find.descendant(
          of: composer,
          matching: find.byWidgetPredicate(
            (w) =>
                w is DecoratedBox &&
                w.decoration is BoxDecoration &&
                (w.decoration as BoxDecoration).borderRadius ==
                    BistreRadius.modal,
          ),
        );
        expect(sheetBox, findsOneWidget);
        expect(t.getSize(sheetBox).width, lessThanOrEqualTo(720.0));
        expect(
          find.ancestor(of: sheetBox, matching: find.byType(RepaintBoundary)),
          findsWidgets,
        );
        final editable = t.widget<EditableText>(
          find.descendant(
            of: find.byKey(const Key('composer_input')),
            matching: find.byType(EditableText),
          ),
        );
        expect(editable.minLines, 1);
        expect(editable.maxLines, 8);
        final barRect = t.getRect(find.byKey(const Key('composer_action_bar')));
        expect(barRect.height, greaterThanOrEqualTo(36.0));
        final addY = t
            .getRect(find.byKey(const Key('composer_add_button')))
            .center
            .dy;
        final modelY = t
            .getRect(find.byKey(const Key('composer_model_switcher')))
            .center
            .dy;
        expect((addY - modelY).abs(), lessThanOrEqualTo(1.5));
      });

      await openChatShell(t, gw, (s) async {
        final editable = t.widget<EditableText>(
          find.descendant(
            of: find.byKey(const Key('composer_input')),
            matching: find.byType(EditableText),
          ),
        );
        expect(editable.minLines, 1);
        expect(editable.maxLines, 5);
        final barRect = t.getRect(find.byKey(const Key('composer_action_bar')));
        expect(barRect.height, greaterThanOrEqualTo(44.0));
      });
    },
  );

  testWidgets(
    '+ menu popover enforces 200-260dp width, 10dp radius, monospace hints, and keyboard open/Escape contract',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final trigger = find.byKey(const Key('composer_add_button'));
        final triggerChild = find
            .descendant(of: trigger, matching: find.byType(GestureDetector))
            .first;
        Focus.of(t.element(triggerChild)).requestFocus();
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.pumpAndSettle();

        final attachRow = find.byKey(const Key('composer_add_attach_file'));
        expect(attachRow, findsOneWidget);
        final popoverBox = find
            .ancestor(
              of: attachRow,
              matching: find.byWidgetPredicate(
                (w) =>
                    w is DecoratedBox &&
                    w.decoration is BoxDecoration &&
                    (w.decoration as BoxDecoration).borderRadius ==
                        BistreRadius.card,
              ),
            )
            .first;
        final popWidth = t.getSize(popoverBox).width;
        expect(popWidth, inInclusiveRange(200.0, 260.0));
        final slashHint = t.widget<Text>(find.text('/'));
        expect(slashHint.style?.fontSize, inInclusiveRange(11.0, 12.0));
        expect(slashHint.style?.fontFamily, isNotNull);

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(attachRow, findsNothing);
      });
    },
  );

  testWidgets(
    'ModelPickerPopover enforces pinned search, <=320dp list bounds, inline Thinking effort, and keyboard flow',
    (t) async {
      final gw = seedTripGateway();
      await openChatShell(t, gw, layout: ShellLayout.desktop, (s) async {
        final trigger = find.byKey(const Key('composer_model_switcher'));
        final triggerChild = find
            .descendant(of: trigger, matching: find.byType(GestureDetector))
            .first;
        Focus.of(t.element(triggerChild)).requestFocus();
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();

        expect(find.byType(ModelPickerPopover), findsOneWidget);
        final searchField = find.byKey(const Key('model_picker_search'));
        expect(searchField, findsOneWidget);
        final searchEditable = find.descendant(
          of: searchField,
          matching: find.byType(EditableText),
        );
        expect(
          t.widget<EditableText>(searchEditable).focusNode.hasFocus,
          isTrue,
        );
        final listBounds = find.byKey(const Key('model_picker_list_bounds'));
        expect(t.getSize(listBounds).height, lessThanOrEqualTo(320.0));
        expect(
          find.byKey(const Key('model_picker_reasoning_row')),
          findsOneWidget,
        );

        await t.enterText(searchField, 'gpt');
        await t.pumpAndSettle();
        expect(
          t.widget<EditableText>(searchEditable).focusNode.hasFocus,
          isTrue,
        );

        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(find.byType(ModelPickerPopover), findsNothing);
      });
    },
  );
}
