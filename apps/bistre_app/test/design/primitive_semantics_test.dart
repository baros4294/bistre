import 'dart:ui' show SemanticsAction, Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/settings_master_detail.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/studio/studio_overview_sections.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';
import 'labeled_semantics_cases.dart';
import 'settings_control_semantics_cases.dart';
import 'toggle_and_disclosure_semantics_cases.dart';

Future<void> _withSemantics(
  WidgetTester tester,
  Future<void> Function() body,
) async {
  final handle = tester.ensureSemantics();
  try {
    await body();
  } finally {
    handle.dispose();
  }
}

SemanticsData _dataOf(WidgetTester tester, Finder finder) =>
    tester.getSemantics(finder).getSemanticsData();

SemanticsData _buttonDataOf(WidgetTester tester, Finder finder) {
  final matches = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) => w is Semantics && (w.properties.button ?? false),
    ),
    matchRoot: true,
  );
  return tester.getSemantics(matches.first).getSemanticsData();
}

void main() {
  testWidgets(
    'PressableArea, BistreIconButton, and EngravedButton expose expanded and selected semantics',
    (tester) async {
      await _withSemantics(tester, () async {
        await pumpFresh(
          tester,
          Column(
            children: [
              PressableArea(
                label: 'Disclosure',
                expanded: true,
                selected: true,
                onPressed: () {},
                child: const Text('Disclosure'),
              ),
              BistreIconButton(
                icon: BistreUiIcon.chevronDown,
                semanticsLabel: 'Toggle',
                expanded: false,
                selected: false,
                onPressed: () {},
              ),
              EngravedButton(
                label: 'Details',
                expanded: true,
                selected: true,
                inMutuallyExclusiveGroup: true,
                onPressed: () {},
              ),
              const BistrePanelHeader(title: 'Panel Title'),
            ],
          ),
        );

        final pressData = _buttonDataOf(tester, find.byType(PressableArea));
        expect(pressData.flagsCollection.isButton, isTrue);
        expect(pressData.flagsCollection.isExpanded, Tristate.isTrue);
        expect(pressData.flagsCollection.isSelected, Tristate.isTrue);

        final iconData = _buttonDataOf(tester, find.byType(BistreIconButton));
        expect(iconData.flagsCollection.isButton, isTrue);
        expect(iconData.flagsCollection.isExpanded, Tristate.isFalse);
        expect(iconData.flagsCollection.isSelected, Tristate.isFalse);

        final btnData = _buttonDataOf(tester, find.byType(EngravedButton));
        expect(btnData.flagsCollection.isButton, isTrue);
        expect(btnData.flagsCollection.isExpanded, Tristate.isTrue);
        expect(btnData.flagsCollection.isSelected, Tristate.isTrue);
        expect(btnData.flagsCollection.isInMutuallyExclusiveGroup, isTrue);
        expect(
          _dataOf(tester, find.text('Panel Title')).flagsCollection.isHeader,
          isTrue,
        );
      });
    },
  );

  testWidgets(
    'ActivityRowTap and StudioGoalSection expose expanded instead of toggled',
    (tester) async {
      await _withSemantics(tester, () async {
        var open = false;
        await pumpFresh(
          tester,
          StatefulBuilder(
            builder: (_, setState) => Column(
              children: [
                ActivityRowTap(
                  semanticsLabel: 'Tool step',
                  expanded: open,
                  onPressed: () => setState(() => open = !open),
                  child: const Text('Tool step'),
                ),
                StudioGoalSection(
                  goal: const EngineThreadGoal(
                    objective: 'Ship semantics',
                    verification: 'flutter test',
                    completed: false,
                  ),
                  onClear: () async {},
                ),
              ],
            ),
          ),
        );

        final tapFinder = find.byType(ActivityRowTap);
        expect(
          _buttonDataOf(tester, tapFinder).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        expect(
          _buttonDataOf(tester, tapFinder).flagsCollection.isToggled,
          Tristate.none,
        );
        await tester.tap(tapFinder);
        await tester.pumpAndSettle();
        expect(
          _buttonDataOf(tester, tapFinder).flagsCollection.isExpanded,
          Tristate.isTrue,
        );

        final goalFinder = find.ancestor(
          of: find.text('Ship semantics'),
          matching: find.byType(BistreInteractive),
        );
        expect(
          _buttonDataOf(tester, goalFinder).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        expect(
          _buttonDataOf(tester, goalFinder).flagsCollection.isToggled,
          Tristate.none,
        );
        await tester.tap(goalFinder);
        await tester.pumpAndSettle();
        expect(
          _buttonDataOf(tester, goalFinder).flagsCollection.isExpanded,
          Tristate.isTrue,
        );
      });
    },
  );

  testWidgets(
    'Code fold, DiagnosticLogCard, and BistreColorPickerButton expose expanded state',
    (tester) async {
      await _withSemantics(tester, () async {
        await withShell(tester, (shell) async {
          final l10n = await pumpFresh(
            tester,
            Column(
              children: [
                FencedCodeCard(
                  language: 'dart',
                  code: 'void main() {}\n',
                  onCopy: () {},
                ),
                DiagnosticLogCard(controller: shell.controller),
                BistreColorPickerButton(
                  color: const Color(0xFF8B5014),
                  semanticsLabel: 'Accent swatch',
                  onChanged: (_) {},
                ),
              ],
            ),
          );

          final foldBtn = iconButtonByLabel(l10n.t(L10nKey.chatCodeFold));
          expect(
            _buttonDataOf(tester, foldBtn).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
          await tester.tap(foldBtn);
          await tester.pumpAndSettle();
          final unfoldBtn = iconButtonByLabel(l10n.t(L10nKey.chatCodeUnfold));
          expect(
            _buttonDataOf(tester, unfoldBtn).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final logBtn = find.descendant(
            of: find.byType(DiagnosticLogCard),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is EngravedButton &&
                  w.label == l10n.t(L10nKey.settingsStorageAppLogShow),
            ),
          );
          expect(
            _buttonDataOf(tester, logBtn).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final swatchTrigger = find.descendant(
            of: find.byType(BistreColorPickerButton),
            matching: find.byType(PressableArea),
          );
          expect(
            _buttonDataOf(tester, swatchTrigger).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(swatchTrigger);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, swatchTrigger).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
        });
      });
    },
  );

  testWidgets(
    'Composer popover chips and phone tray toggle expose expanded state',
    (tester) async {
      await _withSemantics(tester, () async {
        var trayOpen = false;
        await withShell(tester, (shell) async {
          await pumpFresh(
            tester,
            StatefulBuilder(
              builder: (_, setState) => Wrap(
                children: [
                  ThinkingControl(value: 'auto', onChanged: (_) {}),
                  MediaOptionsControl(
                    info: const EngineModelCatalogInfo(
                      writesImages: true,
                      aspectRatios: <String>['1:1', '16:9'],
                    ),
                    value: const MediaOptions(),
                    onChanged: (_) {},
                  ),
                  const ContextGaugeRing(
                    usage: EngineContextBreakdown(
                      totalSent: 1000,
                      limitTokens: 10000,
                    ),
                    limitTokens: 10000,
                  ),
                  ComposerToolsControl(controller: shell.controller),
                  ComposerTrayToggle(
                    open: trayOpen,
                    marked: false,
                    onToggle: () => setState(() => trayOpen = !trayOpen),
                  ),
                ],
              ),
            ),
            size: const Size(1280, 760),
          );

          final thinkingChip = find.descendant(
            of: find.byType(ThinkingControl),
            matching: find.byType(ComposerGhostChip),
          );
          expect(
            _buttonDataOf(tester, thinkingChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(thinkingChip);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, thinkingChip).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, thinkingChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final mediaChip = find.descendant(
            of: find.byType(MediaOptionsControl),
            matching: find.byType(ComposerGhostChip),
          );
          expect(
            _buttonDataOf(tester, mediaChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final gaugeChip = find.descendant(
            of: find.byType(ContextGaugeRing),
            matching: find.byType(BistreInteractive),
          );
          expect(
            _buttonDataOf(tester, gaugeChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final toolsChip = find.descendant(
            of: find.byType(ComposerToolsControl),
            matching: find.byType(ComposerGhostChip),
          );
          expect(
            _buttonDataOf(tester, toolsChip).flagsCollection.isExpanded,
            Tristate.isFalse,
          );

          final trayBtn = find.descendant(
            of: find.byType(ComposerTrayToggle),
            matching: find.byType(BistreIconButton),
          );
          expect(
            _buttonDataOf(tester, trayBtn).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(trayBtn);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, trayBtn).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
        });
      });
    },
  );

  testWidgets(
    'SettingsEntityTile, SelectableModelRow, and VerticalFuzzyPicker expose selected semantics',
    (tester) async {
      await _withSemantics(tester, () async {
        await pumpFresh(
          tester,
          Column(
            children: [
              SettingsEntityTile(
                label: 'Primary Provider',
                leading: const SizedBox.square(dimension: 16),
                selected: true,
                onTap: () {},
              ),
              SelectableModelRow(
                model: const EngineProviderModel(
                  id: 'test-chat-model',
                  displayName: 'Test Chat',
                ),
                selected: true,
                onTap: () {},
                onConfigure: () {},
                onHide: () {},
              ),
              SizedBox(
                height: 160,
                child: VerticalFuzzyPicker<String>(
                  items: const <String>['Alpha', 'Beta'],
                  labelOf: (s) => s,
                  searchFieldsOf: (s) => <String>[s],
                  isSelected: (s) => s == 'Alpha',
                  onSelected: (_) {},
                  searchPlaceholder: 'Search',
                ),
              ),
            ],
          ),
        );

        final entityData = _buttonDataOf(
          tester,
          find.descendant(
            of: find.byType(SettingsEntityTile),
            matching: find.byType(BistreInteractive),
          ),
        );
        expect(entityData.flagsCollection.isSelected, Tristate.isTrue);

        final modelData = _buttonDataOf(
          tester,
          find.descendant(
            of: find.byType(SelectableModelRow),
            matching: find.byType(BistreInteractive),
          ),
        );
        expect(modelData.flagsCollection.isSelected, Tristate.isTrue);

        final alphaTile = find.byWidgetPredicate(
          (w) => w is PressableArea && w.label == 'Alpha',
        );
        final betaTile = find.byWidgetPredicate(
          (w) => w is PressableArea && w.label == 'Beta',
        );
        expect(
          _buttonDataOf(tester, alphaTile).flagsCollection.isSelected,
          Tristate.isTrue,
        );
        expect(
          _buttonDataOf(tester, betaTile).flagsCollection.isSelected,
          Tristate.isFalse,
        );
      });
    },
  );

  testWidgets(
    'FolioProgressBar, BistreColorPicker SV pad, and attachment preview targets expose required semantics and size',
    (tester) async {
      await _withSemantics(tester, () async {
        var pickedHex = '#8B5014';
        final l10n = await pumpFresh(
          tester,
          Column(
            children: [
              const FolioProgressBar(
                progress: 0.42,
                semanticsLabel: 'Download progress',
                reduceMotionOverride: true,
              ),
              const FolioProgressBar(
                progress: null,
                semanticsLabel: 'Busy',
                reduceMotionOverride: true,
              ),
              SizedBox(
                width: 280,
                child: BistreColorPicker(
                  color: const Color(0xFF8B5014),
                  onChanged: (hex) => pickedHex = hex,
                ),
              ),
            ],
          ),
          size: const Size(800, 760),
        );

        final detBar = _dataOf(tester, find.byType(FolioProgressBar).first);
        expect(detBar.label, 'Download progress');
        expect(detBar.value, '42%');

        final indetBar = _dataOf(tester, find.byType(FolioProgressBar).last);
        expect(indetBar.label, 'Busy');
        expect(indetBar.value, isEmpty);

        final svFinder = find.bySemanticsLabel(
          l10n.t(L10nKey.settingsAppearanceColorSv),
        );
        final svNode = tester.getSemantics(svFinder);
        final svData = svNode.getSemanticsData();
        expect(svData.flagsCollection.isSlider, isTrue);
        expect(svData.hasAction(SemanticsAction.increase), isTrue);
        expect(svData.hasAction(SemanticsAction.decrease), isTrue);
        final beforeHex = pickedHex;
        tester.semantics.performAction(
          find.semantics.byLabel(l10n.t(L10nKey.settingsAppearanceColorSv)),
          SemanticsAction.increase,
        );
        await tester.pump();
        expect(pickedHex, isNot(beforeHex));

        await withShell(tester, (shell) async {
          shell.controller.addAttachment(
            const ComposerAttachment(
              id: 'att-1',
              name: 'a.txt',
              mimeType: 'text/plain',
              path: '/tmp/a.txt',
              sizeBytes: 12,
            ),
          );
          await tester.pumpAndSettle();
          final previewBtn = find.byWidgetPredicate(
            (w) => w is PressableArea && w.label == 'a.txt',
          );
          expect(previewBtn, findsOneWidget);
          expect(
            find.ancestor(
              of: previewBtn,
              matching: find.byType(TapTargetExpander),
            ),
            findsWidgets,
          );
          final size = tester.getSize(previewBtn);
          expect(size.width, greaterThanOrEqualTo(24));
          expect(size.height, greaterThanOrEqualTo(24));
        });
      });
    },
  );

  testWidgets(
    'BistreInteractive default focus ring, opt-out, and frameless QuillInput focus stroke',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(() {
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic;
      });

      int countForegroundBrassRings(Finder scope) => tester
          .widgetList<DecoratedBox>(
            find.descendant(of: scope, matching: find.byType(DecoratedBox)),
          )
          .where((box) {
            if (box.position != DecorationPosition.foreground) return false;
            final dec = box.decoration;
            if (dec is! BoxDecoration || dec.border is! Border) return false;
            final b = dec.border! as Border;
            return b.top.color == theme.accentBrass && b.top.width == 2;
          })
          .length;

      final defFocus = FocusNode();
      final optFocus = FocusNode();
      final inputFocus = FocusNode();
      final inputCtrl = TextEditingController();
      addTearDown(() {
        defFocus.dispose();
        optFocus.dispose();
        inputFocus.dispose();
        inputCtrl.dispose();
      });

      await pumpFresh(
        tester,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            BistreInteractive(
              key: const Key('def_ring'),
              focusNode: defFocus,
              focusBorderRadius: 6,
              onTap: () {},
              builder: (_, _, _) => const Text('Default'),
            ),
            BistreInteractive(
              key: const Key('opt_ring'),
              focusNode: optFocus,
              showDefaultFocusRing: false,
              onTap: () {},
              builder: (_, _, _) => const Text('OptOut'),
            ),
            SizedBox(
              width: 280,
              child: QuillInput(
                controller: inputCtrl,
                focusNode: inputFocus,
                placeholder: 'Frameless',
                semanticsLabel: 'Frameless',
                frameless: true,
                onSubmitted: () {},
              ),
            ),
          ],
        ),
      );

      final defFinder = find.byKey(const Key('def_ring'));
      final optFinder = find.byKey(const Key('opt_ring'));
      expect(countForegroundBrassRings(defFinder), 0);

      defFocus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(countForegroundBrassRings(defFinder), 1);

      optFocus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(countForegroundBrassRings(optFinder), 0);

      final sizeBefore = tester.getSize(find.byType(QuillInput));
      final bottomStroke = find.descendant(
        of: find.byType(QuillInput),
        matching: find.byWidgetPredicate((w) {
          if (w is! DecoratedBox ||
              w.position != DecorationPosition.foreground) {
            return false;
          }
          final dec = w.decoration;
          if (dec is! BoxDecoration || dec.border is! Border) return false;
          final b = dec.border! as Border;
          return b.bottom.color == theme.accentBrass && b.bottom.width == 2;
        }),
      );
      expect(bottomStroke, findsNothing);

      inputFocus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(bottomStroke, findsOneWidget);
      expect(tester.getSize(find.byType(QuillInput)), sizeBefore);
    },
  );

  testWidgets(
    'BistreIconButton and HeaderPressable forward toggled and expanded flags without polluting action buttons',
    (tester) async {
      await _withSemantics(tester, () async {
        await pumpFresh(
          tester,
          Column(
            children: [
              BistreIconButton(
                key: const Key('plain_action'),
                icon: BistreUiIcon.copy,
                semanticsLabel: 'Copy',
                onPressed: () {},
              ),
              BistreIconButton(
                key: const Key('toggle_off'),
                icon: BistreUiIcon.search,
                semanticsLabel: 'Search',
                active: false,
                onPressed: () {},
              ),
              BistreIconButton(
                key: const Key('toggle_on'),
                icon: BistreUiIcon.sliders,
                semanticsLabel: 'Inspector',
                active: true,
                onPressed: () {},
              ),
              HeaderPressable(
                key: const Key('header_plain'),
                semanticsLabel: 'Rename',
                onPressed: () {},
                child: const Text('Rename'),
              ),
              HeaderPressable(
                key: const Key('header_expanded'),
                semanticsLabel: 'Model picker',
                expanded: true,
                onPressed: () {},
                child: const Text('Model picker'),
              ),
            ],
          ),
        );

        final plainFlags = _buttonDataOf(
          tester,
          find.byKey(const Key('plain_action')),
        ).flagsCollection;
        expect(plainFlags.isToggled, Tristate.none);
        expect(plainFlags.isExpanded, Tristate.none);
        expect(plainFlags.isSelected, Tristate.none);

        final offFlags = _buttonDataOf(
          tester,
          find.byKey(const Key('toggle_off')),
        ).flagsCollection;
        expect(offFlags.isToggled, Tristate.isFalse);
        expect(offFlags.isExpanded, Tristate.none);

        expect(
          _buttonDataOf(
            tester,
            find.byKey(const Key('toggle_on')),
          ).flagsCollection.isToggled,
          Tristate.isTrue,
        );
        expect(
          _buttonDataOf(
            tester,
            find.byKey(const Key('header_plain')),
          ).flagsCollection.isExpanded,
          Tristate.none,
        );
        expect(
          _buttonDataOf(
            tester,
            find.byKey(const Key('header_expanded')),
          ).flagsCollection.isExpanded,
          Tristate.isTrue,
        );
      });
    },
  );
  registerLabeledSemanticsTests();
  registerSettingsControlSemanticsTests();
  registerToggleAndDisclosureSemanticsTests();
}
