import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/media_options_popover.dart';
import 'package:bistre_app/features/chat/feed/cost_unavailable_button.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/settings/appearance/appearance_font_picker_row.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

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

SemanticsFlags _flagsOf(WidgetTester tester, Finder finder) {
  final matches = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) => w is Semantics && (w.properties.button ?? false),
    ),
    matchRoot: true,
  );
  return tester.getSemantics(matches.first).getSemanticsData().flagsCollection;
}

Tristate _expandedOf(WidgetTester tester, Finder finder) =>
    _flagsOf(tester, finder).isExpanded;

Tristate _toggledOf(WidgetTester tester, Finder finder) =>
    _flagsOf(tester, finder).isToggled;

Tristate _selectedOf(WidgetTester tester, Finder finder) =>
    _flagsOf(tester, finder).isSelected;

void main() {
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
                active: true,
                onPressed: () {},
              ),
              BistreIconButton(
                key: const Key('toggle_off'),
                icon: BistreUiIcon.search,
                semanticsLabel: 'Search',
                toggled: false,
                onPressed: () {},
              ),
              BistreIconButton(
                key: const Key('toggle_on'),
                icon: BistreUiIcon.sliders,
                semanticsLabel: 'Inspector',
                active: true,
                toggled: true,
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

        final plainFlags = _flagsOf(
          tester,
          find.byKey(const Key('plain_action')),
        );
        expect(plainFlags.isToggled, Tristate.none);
        expect(plainFlags.isExpanded, Tristate.none);
        expect(plainFlags.isSelected, Tristate.none);

        final offFlags = _flagsOf(tester, find.byKey(const Key('toggle_off')));
        expect(offFlags.isToggled, Tristate.isFalse);
        expect(offFlags.isExpanded, Tristate.none);

        expect(
          _toggledOf(tester, find.byKey(const Key('toggle_on'))),
          Tristate.isTrue,
        );
        expect(
          _expandedOf(tester, find.byKey(const Key('header_plain'))),
          Tristate.none,
        );
        expect(
          _expandedOf(tester, find.byKey(const Key('header_expanded'))),
          Tristate.isTrue,
        );
      });
    },
  );

  testWidgets(
    'FolioShellScreen and ChatHeaderActions expose sidebar, model picker, panel toggle, and overflow semantics',
    (tester) async {
      await _withSemantics(tester, () async {
        await withShell(tester, (shell) async {
          final l10n = shell.l10n;
          final sidebarBtn = iconButtonByLabel(l10n.t(L10nKey.sidebarToggle));
          expect(_expandedOf(tester, sidebarBtn), Tristate.isTrue);
          await tester.tap(sidebarBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, sidebarBtn), Tristate.isFalse);

          expect(
            _toggledOf(
              tester,
              iconButtonByLabel(l10n.t(L10nKey.sidebarNewFolio)),
            ),
            Tristate.none,
          );
          expect(
            _toggledOf(
              tester,
              iconButtonByLabel(l10n.t(L10nKey.sidebarSettings)),
            ),
            Tristate.none,
          );

          final inspectorBtn = iconButtonByLabel(
            l10n.t(L10nKey.chatInspectorTitle),
          );
          expect(_toggledOf(tester, inspectorBtn), Tristate.isFalse);
          await tester.tap(inspectorBtn);
          await tester.pumpAndSettle();
          expect(_toggledOf(tester, inspectorBtn), Tristate.isTrue);
          await tester.tap(inspectorBtn);
          await tester.pumpAndSettle();
          expect(_toggledOf(tester, inspectorBtn), Tristate.isFalse);

          expect(
            _toggledOf(tester, iconButtonByLabel(l10n.t(L10nKey.studioTitle))),
            Tristate.isFalse,
          );

          final overflowBtn = find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is BistreInteractive &&
                  w.semanticsLabel == l10n.t(L10nKey.shellHeaderChatActions),
            ),
          );
          expect(_expandedOf(tester, overflowBtn), Tristate.isFalse);
          await tester.tap(overflowBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, overflowBtn), Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, overflowBtn), Tristate.isFalse);

          final modelPicker = find.byType(HeaderPressable).last;
          expect(_expandedOf(tester, modelPicker), Tristate.isFalse);
          await tester.tap(modelPicker);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, modelPicker), Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, modelPicker), Tristate.isFalse);
        });
      });
    },
  );

  testWidgets(
    'Chat disclosures and popovers update expanded state on tap and Escape',
    (tester) async {
      await _withSemantics(tester, () async {
        const usage = NodeUsageMeta(
          modelId: 'test-chat-model',
          inputTokens: 120,
          outputTokens: 80,
          costKnown: false,
        );
        final l10n = await pumpFresh(
          tester,
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const UsageDetailsPill(
                  usage: usage,
                  summaryText: '200 tokens',
                  spokenLabel: '200 tokens',
                ),
                const CostUnavailableButton(usage: usage),
                InlineSourcesDrawer(
                  sources: const <EngineGroundingSource>[
                    EngineGroundingSource(
                      nodeId: 'n1',
                      title: 'Docs',
                      url: 'https://example.com',
                    ),
                  ],
                  onOpenLink: (_) {},
                  onCopyLink: (_) {},
                ),
                MediaOptionsPopoverBody(
                  info: const EngineModelCatalogInfo(
                    writesImages: true,
                    aspectRatios: <String>['1:1'],
                    resolutions: <String>['1K'],
                  ),
                  value: const MediaOptions(),
                  onChanged: (_) {},
                ),
              ],
            ),
          ),
          size: const Size(900, 760),
        );

        final sourcesBtn = find.descendant(
          of: find.byType(InlineSourcesDrawer),
          matching: find.byType(EngravedButton),
        );
        expect(_expandedOf(tester, sourcesBtn), Tristate.isFalse);
        await tester.tap(sourcesBtn);
        await tester.pumpAndSettle();
        expect(_expandedOf(tester, sourcesBtn), Tristate.isTrue);

        final moreBtn = find.byWidgetPredicate(
          (w) =>
              w is EngravedButton &&
              w.label == l10n.t(L10nKey.chatMediaMoreOptions),
        );
        expect(_expandedOf(tester, moreBtn), Tristate.isFalse);
        await tester.tap(moreBtn);
        await tester.pumpAndSettle();
        expect(_expandedOf(tester, moreBtn), Tristate.isTrue);

        final usageBtn = find.descendant(
          of: find.byType(UsageDetailsPill),
          matching: find.byWidgetPredicate(
            (w) => w is BistreInteractive && w.semanticsLabel == '200 tokens',
          ),
        );
        expect(_expandedOf(tester, usageBtn), Tristate.isFalse);
        await tester.tap(usageBtn);
        await tester.pumpAndSettle();
        expect(_expandedOf(tester, usageBtn), Tristate.isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_expandedOf(tester, usageBtn), Tristate.isFalse);

        final costBtn = find.descendant(
          of: find.byType(CostUnavailableButton),
          matching: find.byType(BistreIconButton),
        );
        expect(_expandedOf(tester, costBtn), Tristate.isFalse);
        await tester.tap(costBtn);
        await tester.pumpAndSettle();
        expect(_expandedOf(tester, costBtn), Tristate.isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_expandedOf(tester, costBtn), Tristate.isFalse);
      });
    },
  );

  testWidgets(
    'MessageNavRail map trigger and ComposerNotice model picker update expanded state on Escape',
    (tester) async {
      await _withSemantics(tester, () async {
        final gw = RecordingStubGateway();
        final chat = gw.seedThread(title: 'Recovery', updatedAtMs: 1000);
        gw.seedNode(threadId: chat.id, role: 'user', content: 'Hello');
        await withShell(tester, gw: gw, (shell) async {
          await shell.controller.selectThread(chat.id);
          gw.emit(
            DiagnosticRaisedEvent(
              threadId: chat.id,
              key: 'diag.provider.rate_limited',
              detailCode: 'http_429',
            ),
          );
          await tester.pumpAndSettle();

          final nodes = <EngineNode>[
            EngineNode(
              id: 'n1',
              threadId: chat.id,
              role: 'user',
              content: 'Hello',
              createdAtMs: 1,
            ),
            EngineNode(
              id: 'n2',
              threadId: chat.id,
              role: 'assistant',
              content: 'Hi there',
              createdAtMs: 2,
            ),
          ];
          final l10n = await pumpFresh(
            tester,
            Stack(
              children: [
                Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 680,
                    child: ComposerNotice(controller: shell.controller),
                  ),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: MessageNavRail(
                    nodes: nodes,
                    visible: true,
                    onJumpTop: () {},
                    onJumpPrev: () {},
                    onJumpNext: () {},
                    onJumpLatest: () {},
                    onJumpToIndex: (_) {},
                  ),
                ),
              ],
            ),
            size: const Size(1000, 720),
          );

          final mapBtn = iconButtonByLabel(l10n.t(L10nKey.chatNavMap));
          expect(_expandedOf(tester, mapBtn), Tristate.isFalse);
          await tester.tap(mapBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, mapBtn), Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, mapBtn), Tristate.isFalse);

          final switchBtn = find.byWidgetPredicate(
            (w) =>
                w is EngravedButton &&
                w.label == l10n.t(L10nKey.chatFixSwitchModel),
          );
          expect(_expandedOf(tester, switchBtn), Tristate.isFalse);
          await tester.tap(switchBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, switchBtn), Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, switchBtn), Tristate.isFalse);
        });
      });
    },
  );

  testWidgets(
    'Settings font picker, provider icon row, and model picker chevron expose expanded semantics',
    (tester) async {
      await _withSemantics(tester, () async {
        await withShell(tester, (shell) async {
          var fontOpen = false;
          var iconOpen = false;
          final filterCtrl = TextEditingController();
          final filterFocus = FocusNode();
          final modelCtrl = TextEditingController();
          final modelFocus = FocusNode();
          addTearDown(() {
            filterCtrl.dispose();
            filterFocus.dispose();
            modelCtrl.dispose();
            modelFocus.dispose();
          });

          final l10n = await pumpFresh(
            tester,
            StatefulBuilder(
              builder: (_, setState) => SingleChildScrollView(
                child: Column(
                  children: [
                    AppearanceFontPickerRow(
                      controller: shell.controller,
                      isMono: false,
                      open: fontOpen,
                      filterCtrl: filterCtrl,
                      filterFocus: filterFocus,
                      filter: '',
                      onToggleOpen: () => setState(() => fontOpen = !fontOpen),
                      onFilterChanged: (_) {},
                      onBrowse: () {},
                    ),
                    ProviderIconRow(
                      searchFieldKey: const Key('provider_icon_search'),
                      iconSlug: '',
                      open: iconOpen,
                      onToggle: () => setState(() => iconOpen = !iconOpen),
                      onSelected: (_) {},
                    ),
                    ModelPickerField(
                      controller: shell.controller,
                      providerId: shell.controller.providers.first.id,
                      textController: modelCtrl,
                      focusNode: modelFocus,
                      placeholder: 'Select model',
                      semanticsLabel: 'Default model',
                      onSelectedModel: (_) {},
                    ),
                  ],
                ),
              ),
            ),
            size: const Size(900, 760),
          );

          final fontBtn = find.descendant(
            of: find.byType(AppearanceFontPickerRow),
            matching: find.byType(EngravedButton),
          );
          expect(_expandedOf(tester, fontBtn), Tristate.isFalse);
          await tester.tap(fontBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, fontBtn), Tristate.isTrue);

          final iconBtn = find.byWidgetPredicate(
            (w) =>
                w is EngravedButton &&
                w.label == l10n.t(L10nKey.providerIconChange),
          );
          expect(_expandedOf(tester, iconBtn), Tristate.isFalse);
          await tester.tap(iconBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, iconBtn), Tristate.isTrue);

          final chevronBtn = iconButtonByLabel('Default model');
          expect(_expandedOf(tester, chevronBtn), Tristate.isFalse);
          await tester.tap(chevronBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, chevronBtn), Tristate.isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, chevronBtn), Tristate.isFalse);
        });
      });
    },
  );

  testWidgets(
    'TurnDetailsModal raw exchange folds and SettingsWorkspace searchable sub-items expose semantics',
    (tester) async {
      await _withSemantics(tester, () async {
        final gw = RecordingStubGateway()
          ..on<EngineRawExchange?>('rawExchange', (_) => kSampleRawExchange);
        await withShell(tester, gw: gw, (shell) async {
          shell.controller.openSettings();
          await tester.pumpAndSettle();
          final l10n = shell.l10n;
          final searchField = find
              .descendant(
                of: find.byType(SettingsWorkspace),
                matching: find.byType(EditableText),
              )
              .first;
          await tester.enterText(
            searchField,
            l10n.t(L10nKey.settingsLanguageHeading),
          );
          await tester.pumpAndSettle();

          final subItem = find.byWidgetPredicate(
            (w) =>
                w is PressableArea &&
                w.label == l10n.t(L10nKey.settingsLanguageHeading),
          );
          expect(subItem, findsOneWidget);
          expect(_selectedOf(tester, subItem), Tristate.isFalse);
          await tester.tap(subItem);
          await tester.pumpAndSettle();
          expect(_selectedOf(tester, subItem), Tristate.isTrue);

          const node = EngineNode(
            id: 'a1',
            threadId: 't1',
            role: 'assistant',
            content: 'Reply',
            createdAtMs: 10,
            providerMetaJson: '{"request_id":"req-1"}',
          );
          await pumpFresh(
            tester,
            TurnDetailsModal(
              node: node,
              controller: shell.controller,
              onClose: () {},
            ),
            size: const Size(900, 760),
          );
          await tester.pumpAndSettle();

          final reqBtn = iconButtonByLabel(l10n.t(L10nKey.chatTurnRawRequest));
          final resBtn = iconButtonByLabel(l10n.t(L10nKey.chatTurnRawResponse));
          expect(_expandedOf(tester, reqBtn), Tristate.isFalse);
          expect(_expandedOf(tester, resBtn), Tristate.isFalse);
          await tester.tap(reqBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, reqBtn), Tristate.isTrue);
          await tester.tap(resBtn);
          await tester.pumpAndSettle();
          expect(_expandedOf(tester, resBtn), Tristate.isTrue);
        });
      });
    },
  );
}
