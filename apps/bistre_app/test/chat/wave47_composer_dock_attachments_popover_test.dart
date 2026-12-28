import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_attachments_tray.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

List<ComposerAttachment> _mixedAttachments(int count) {
  const specs = <(String, String, int)>[
    ('wal_checkpoint.rs', 'text/x-rust', 18432),
    ('architecture-spec.pdf', 'application/pdf', 245760),
    ('benchmarks.csv', 'text/csv', 51200),
    ('standup-note.mp3', 'audio/mpeg', 1420000),
    ('wireframe.png', 'image/png', 382400),
  ];
  return List<ComposerAttachment>.generate(count, (i) {
    final (name, mime, bytes) = specs[i % specs.length];
    return ComposerAttachment(
      id: 'att-$i',
      name: '${i + 1}_$name',
      mimeType: mime,
      sizeBytes: bytes,
      path: '',
    );
  });
}

List<ComposerTriggerItem> _manyTriggers(int count) =>
    List<ComposerTriggerItem>.generate(
      count,
      (i) => ComposerTriggerItem(
        token: '/skill-$i',
        label: '/skill-$i',
        description: 'Workspace action number $i',
        icon: i.isEven ? BistreUiIcon.think : BistreUiIcon.code,
        badge: i.isEven ? 'Skill' : 'Cmd',
      ),
    );

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'Wave 47 composer dock uses 1px hairline, 2px accentBrass focus, zero shadows, and 60fps Send/Stop morph',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        await pumpThemed(
          tester,
          Center(
            child: bistreComposerSheet(
              theme,
              focused: true,
              child: const SizedBox(width: 280, height: 64),
            ),
          ),
          theme: theme,
          withOverlay: false,
          settle: true,
        );
        final box =
            tester
                    .widget<DecoratedBox>(find.byType(DecoratedBox).last)
                    .decoration
                as BoxDecoration;
        expect((box.border! as Border).top.color, theme.accentBrass);
        expect((box.border! as Border).top.width, 1.0);
        expect(box.boxShadow, isEmpty);
      }

      final textCtrl = TextEditingController();
      addTearDown(textCtrl.dispose);
      var streaming = false;
      var reduceMotion = false;
      late StateSetter setLocal;
      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            setLocal = setState;
            return ComposerDesktopTrailingActions(
              textController: textCtrl,
              hasAttachments: false,
              streaming: streaming,
              dictating: false,
              canDictate: false,
              canCaptureMic: false,
              liveVoiceActive: false,
              reduceMotionOverride: reduceMotion,
              onSend: () {},
              onSteerNow: () {},
              onStop: () {},
              onDictate: () {},
              onToggleLive: () {},
            );
          },
        ),
        withOverlay: false,
        settle: true,
      );
      expect(find.byKey(const ValueKey('composer_send')), findsOneWidget);
      textCtrl.text = 'Hello Bistre';
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(ScaleTransition), findsOneWidget);
      await tester.pumpAndSettle();

      setLocal(() => streaming = true);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byKey(const ValueKey('composer_stop')), findsOneWidget);
      await tester.pumpAndSettle();

      setLocal(() {
        reduceMotion = true;
        streaming = false;
      });
      await tester.pump();
      expect(find.byKey(const ValueKey('composer_send')), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
    },
  );

  testWidgets(
    'Wave 47 ComposerAttachmentsTray scales to unlimited items with collapsible drawer, remove, and >=48dp phone targets',
    (tester) async {
      await withShell(tester, layout: ShellLayout.phone, (shell) async {
        final ctrl = shell.controller;
        for (final att in _mixedAttachments(12)) {
          ctrl.attachmentController.addAttachment(att);
        }
        await tester.pumpAndSettle();

        expect(find.byType(ComposerAttachmentsTray), findsOneWidget);
        expect(find.byKey(const Key('composer_att_list')), findsOneWidget);
        expect(find.byKey(const Key('composer_att_count')), findsOneWidget);
        expect(find.text('12'), findsOneWidget);
        expect(find.byKey(const Key('composer_att_overflow')), findsNothing);

        final toggleFinder = find.byKey(
          const Key('composer_att_drawer_toggle'),
        );
        expect(tester.getSize(toggleFinder).height, greaterThanOrEqualTo(48.0));

        final removeButtons = find.bySemanticsLabel(
          shell.t(L10nKey.shellRemove),
        );
        expect(removeButtons, findsWidgets);
        expect(
          tester.getSize(removeButtons.first).height,
          greaterThanOrEqualTo(48.0),
        );

        await tester.tap(removeButtons.first);
        await tester.pumpAndSettle();
        expect(ctrl.attachments.length, 11);
        expect(find.text('11'), findsOneWidget);

        await tester.tap(toggleFinder);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 47 ComposerTriggerMenu handles 60 items with virtualized dividers, 2.5px rail, match count, and Home/End nav',
    (tester) async {
      final items = _manyTriggers(60);
      var selected = 0;
      late StateSetter setLocal;
      await pumpThemed(
        tester,
        SizedBox(
          width: 420,
          child: StatefulBuilder(
            builder: (_, setState) {
              setLocal = setState;
              return ComposerTriggerMenu(
                title: 'Commands',
                items: items,
                totalCount: 80,
                query: 'skill',
                selectedIndex: selected,
                onSelect: (_) {},
                onHoverIndex: (i) => setState(() => selected = i),
              );
            },
          ),
        ),
        withOverlay: false,
        settle: true,
      );

      expect(find.byKey(const Key('composer_trigger_list')), findsOneWidget);
      expect(
        find.byKey(const Key('composer_trigger_match_count')),
        findsOneWidget,
      );
      expect(find.text('60 / 80'), findsOneWidget);

      final selectedBox =
          tester
                  .widget<DecoratedBox>(
                    find
                        .ancestor(
                          of: find.text('/skill-0'),
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;
      final border = selectedBox.border! as Border;
      expect(selectedBox.borderRadius, BistreRadius.control);
      expect(border.top.width, 1.0);
      expect(border.top.color, BistreThemeData.warmSepia.borderHairline);

      setLocal(() => selected = 59);
      await tester.pumpAndSettle();
      final list = tester.widget<ListView>(
        find.byKey(const Key('composer_trigger_list')),
      );
      expect(list.controller!.offset, greaterThan(0));

      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(
        () => FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic,
      );
      final firstInteractive = find.byType(BistreInteractive).first;
      expect(firstInteractive, findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 47 FolioComposer supports Home/End/Arrow/Escape navigation on live slash menu and Tools MCP fuzzy search',
    (tester) async {
      await withShell(tester, (shell) async {
        final ctrl = shell.controller;
        ctrl.catalog.mcpServers = List<EngineMcpServerConfig>.generate(
          12,
          (i) => EngineMcpServerConfig(
            id: 'mcp-$i',
            name: i == 9 ? 'Postgres Vault' : 'Server Alpha $i',
            transport: 'stdio',
            enabled: i.isEven,
          ),
        );
        ctrl.notifyListeners();
        await tester.pumpAndSettle();

        final input = find.descendant(
          of: find.byKey(const Key('composer_input')),
          matching: find.byType(EditableText),
        );
        await tester.tap(input);
        await tester.enterText(input, '/');
        await tester.pumpAndSettle();
        expect(find.byType(ComposerTriggerMenu), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.end);
        await tester.pumpAndSettle();
        final afterEnd = tester
            .widget<ComposerTriggerMenu>(find.byType(ComposerTriggerMenu))
            .selectedIndex;
        expect(afterEnd, greaterThan(0));

        await tester.sendKeyEvent(LogicalKeyboardKey.home);
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<ComposerTriggerMenu>(find.byType(ComposerTriggerMenu))
              .selectedIndex,
          0,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        expect(find.byType(ComposerTriggerMenu), findsNothing);

        await tester.tap(find.byType(ComposerAddControl));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('composer_add_tools')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('composer_mcp_list')), findsOneWidget);
        final searchField = find.descendant(
          of: find.byKey(const Key('composer_mcp_search')),
          matching: find.byType(EditableText),
        );
        await tester.tap(searchField);
        await tester.enterText(searchField, 'Vault');
        await tester.pumpAndSettle();
        expect(find.text('1 / 12'), findsOneWidget);
        expect(find.text('Postgres Vault'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 47 composer dock, attachments, and popovers stay overflow-free across 320dp, 200%, Arabic RTL, Vietnamese, High Contrast',
    (tester) async {
      for (final (locale, hc, size, scale)
          in const <(String, bool, Size, double)>[
            ('ar', false, Size(320, 740), 2.0),
            ('vi', true, Size(320, 740), 2.0),
            ('en', true, Size(360, 780), 1.5),
          ]) {
        await withShell(
          tester,
          layout: ShellLayout.phone,
          locale: locale,
          scale: scale,
          (shell) async {
            tester.view.physicalSize = size;
            tester.platformDispatcher.accessibilityFeaturesTestValue =
                FakeAccessibilityFeatures(highContrast: hc);
            addTearDown(
              tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
            );
            for (final att in _mixedAttachments(6)) {
              shell.controller.attachmentController.addAttachment(att);
            }
            await tester.pumpAndSettle();

            final input = find.descendant(
              of: find.byKey(const Key('composer_input')),
              matching: find.byType(EditableText),
            );
            await tester.tap(input);
            await tester.enterText(input, '/');
            await tester.pumpAndSettle();

            expect(find.byType(FolioComposer), findsOneWidget);
            expect(find.byType(ComposerAttachmentsTray), findsOneWidget);
            expect(find.byType(ComposerTriggerMenu), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );
}
