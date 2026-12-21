import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/thinking_control.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/shell/chrome/chat_tab_strip.dart';
import 'package:bistre_app/features/shell/chrome/tab_switcher_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void _assertNoNestedButtons(SemanticsNode root) {
  void visit(SemanticsNode node, bool insideButton) {
    final isBtn = node.getSemanticsData().flagsCollection.isButton;
    if (isBtn && insideButton) {
      fail('Nested Semantics(button: true) found: "${node.label}"');
    }
    node.visitChildren((child) {
      visit(child, insideButton || isBtn);
      return true;
    });
  }

  visit(root, false);
}

List<String> _collectSemanticsLabels(SemanticsNode root) {
  final labels = <String>[];
  void visit(SemanticsNode node) {
    if (node.label.isNotEmpty) labels.add(node.label);
    node.visitChildren((child) {
      visit(child);
      return true;
    });
  }

  visit(root);
  return labels;
}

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

void _focusButton(WidgetTester tester, Finder buttonFinder) {
  final focusable = find.descendant(
    of: buttonFinder,
    matching: find.byType(FocusableActionDetector),
  );
  Focus.of(
    tester.element(
      find.descendant(
        of: focusable.first,
        matching: find.byType(GestureDetector),
      ),
    ),
  ).requestFocus();
}

void main() {
  testWidgets(
    'ThreadListTile and AssistantListTile have zero nested buttons, stay discoverable at rest, and reveal on focus-within',
    (tester) async {
      await _withSemantics(tester, () async {
        const thread = EngineThread(
          id: 't1',
          workspaceId: 'ws1',
          title: 'Weekly Notes',
          mode: 'chat',
          createdAtMs: 1000,
          updatedAtMs: 2000,
        );
        const assistant = EngineAssistant(
          id: 'a1',
          name: 'Writer',
          roleSubtitle: 'Editor',
          systemPrompt: 'Help write clearly',
          defaultMode: 'chat',
          badgeCode: 'W',
          isBuiltin: false,
          createdAtMs: 1000,
        );

        final l10n = await pumpFresh(
          tester,
          SizedBox(
            width: 280,
            child: Column(
              children: [
                ThreadListTile(
                  thread: thread,
                  runState: ThreadRunState.idle,
                  isSelected: false,
                  isConfirmingDelete: false,
                  isGeneratingTitle: false,
                  subtitle: null,
                  onTap: () {},
                  onTogglePin: () {},
                  onRename: () {},
                  onRegenerateTitle: () {},
                  onRequestDelete: () {},
                ),
                AssistantListTile(
                  assistant: assistant,
                  isSelected: false,
                  canDelete: true,
                  onTap: () {},
                  onEdit: () {},
                  onDelete: () {},
                ),
              ],
            ),
          ),
        );

        final threadNode = tester.getSemantics(find.byType(ThreadListTile));
        final asstNode = tester.getSemantics(find.byType(AssistantListTile));
        _assertNoNestedButtons(threadNode);
        _assertNoNestedButtons(asstNode);

        final threadLabels = _collectSemanticsLabels(threadNode);
        expect(threadLabels, contains(l10n.t(L10nKey.threadPin)));
        expect(threadLabels, contains(l10n.t(L10nKey.threadRename)));
        expect(threadLabels, contains(l10n.t(L10nKey.threadDelete)));

        final asstLabels = _collectSemanticsLabels(asstNode);
        expect(
          asstLabels,
          contains(l10n.t(L10nKey.settingsAssistantsEditTitle)),
        );
        expect(
          asstLabels,
          contains(l10n.t(L10nKey.settingsAssistantsDeleteAction)),
        );

        final threadActions = find.descendant(
          of: find.byType(ThreadListTile),
          matching: find.byType(RestAccessibleActions),
        );
        expect(
          tester.widget<RestAccessibleActions>(threadActions).visible,
          isFalse,
        );

        _focusButton(
          tester,
          find.descendant(
            of: find.byType(ThreadListTile),
            matching: iconButtonByLabel(l10n.t(L10nKey.threadRename)),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<RestAccessibleActions>(threadActions).visible,
          isTrue,
        );
      });
    },
  );

  testWidgets('ChatTabStrip and TabSwitcherModal have zero nested buttons', (
    tester,
  ) async {
    await _withSemantics(tester, () async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'First tab', updatedAtMs: 2000);
      final t2 = gw.seedThread(title: 'Second tab', updatedAtMs: 1000);

      await withShell(tester, gw: gw, (shell) async {
        await shell.controller.selectThread(t1.id);
        await shell.controller.selectThread(t2.id);
        await tester.pumpAndSettle();

        expect(find.byType(ChatTabStrip), findsOneWidget);
        _assertNoNestedButtons(tester.getSemantics(find.byType(ChatTabStrip)));

        await pumpFresh(
          tester,
          SizedBox(
            width: 720,
            height: 520,
            child: TabSwitcherModal(
              controller: shell.controller,
              isWide: true,
              onClose: () {},
            ),
          ),
          size: const Size(900, 700),
        );
        _assertNoNestedButtons(
          tester.getSemantics(find.byType(TabSwitcherModal)),
        );
      });
    });
  });

  testWidgets(
    'SelectableModelRow, ToolTimelineRow, and AppearanceThemeCustomizer have zero nested buttons',
    (tester) async {
      await _withSemantics(tester, () async {
        await withShell(tester, (shell) async {
          await shell.controller.saveUiPrefs(
            shell.controller.uiPrefs.copyWith(
              customTheme: const BistreCustomThemeOverrides(
                bgCanvas: '#FBF6EE',
              ),
            ),
            quiet: true,
          );
          await pumpFresh(
            tester,
            SingleChildScrollView(
              child: SizedBox(
                width: 520,
                child: Column(
                  children: [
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
                    ToolTimelineRow(
                      entry: const ToolActivityEntry(
                        id: 'call-1',
                        toolName: 'write_file',
                        summary: 'Write notes.md',
                        argumentsJson: '{"path":"notes.md"}',
                        status: 'completed',
                        outputText: 'ok',
                        checkpointId: 'cp-1',
                      ),
                      onRewindCheckpoint: (_) {},
                    ),
                    AppearanceThemeCustomizer(controller: shell.controller),
                  ],
                ),
              ),
            ),
            size: const Size(800, 900),
          );

          _assertNoNestedButtons(
            tester.getSemantics(find.byType(SelectableModelRow)),
          );
          _assertNoNestedButtons(
            tester.getSemantics(find.byType(ToolTimelineRow)),
          );

          final customizerToggle = find.byKey(
            const ValueKey<String>('appearance_customize_surfaces_toggle'),
          );
          expect(
            _buttonDataOf(tester, customizerToggle).flagsCollection.isExpanded,
            Tristate.isFalse,
          );
          await tester.tap(customizerToggle);
          await tester.pumpAndSettle();
          expect(
            _buttonDataOf(tester, customizerToggle).flagsCollection.isExpanded,
            Tristate.isTrue,
          );
          _assertNoNestedButtons(
            tester.getSemantics(find.byType(AppearanceThemeCustomizer)),
          );
        });
      });
    },
  );

  testWidgets(
    'PassageItem message actions remain in semantics at rest and reveal on focus-within',
    (tester) async {
      await _withSemantics(tester, () async {
        final l10n = await pumpFresh(
          tester,
          SizedBox(
            width: 640,
            child: PassageItem(
              node: const EngineNode(
                id: 'n1',
                threadId: 't1',
                role: 'assistant',
                content: 'Hello world',
                createdAtMs: 1000,
              ),
              onOpenAttachment: (_) {},
              assistantName: 'Bistre',
              activeProvider: null,
              layoutMode: FolioLayoutMode.openFolio,
              showTokenMetrics: false,
              branchInfo: null,
              showBottomDivider: false,
              reduceMotionOverride: true,
              onCopy: () {},
              onCopyCode: (_) {},
              onSaveCode: (_, _) async {},
              onReply: () {},
              onQuoteThinking: (_) {},
              onToggleContextPin: () {},
              onEditResend: (_) async => true,
              onRegenerate: () {},
              onDelete: () {},
              onBranchDelta: (_) {},
            ),
          ),
          size: const Size(800, 600),
        );

        final passageNode = tester.getSemantics(find.byType(PassageItem));
        final labels = _collectSemanticsLabels(passageNode);
        expect(labels, contains(l10n.t(L10nKey.chatActionCopy)));
        expect(labels, contains(l10n.t(L10nKey.chatActionRegenerate)));
        expect(labels, contains(l10n.t(L10nKey.chatActionMore)));

        final visFinder = find.descendant(
          of: find.byType(PassageItem),
          matching: find.byType(Visibility),
        );
        expect(tester.widget<Visibility>(visFinder).visible, isFalse);

        _focusButton(tester, iconButtonByLabel(l10n.t(L10nKey.chatActionCopy)));
        await tester.pumpAndSettle();
        expect(tester.widget<Visibility>(visFinder).visible, isTrue);
      });
    },
  );

  group('WCAG 2.2 control contrast and dual-color focus rings', () {
    bool hasDualRing(List<BoxShadow>? shadows, BistreThemeData theme) {
      if (shadows == null || shadows.length < 2) return false;
      final outer = shadows[shadows.length - 2];
      final inner = shadows[shadows.length - 1];
      return outer.color == theme.accentBrass &&
          outer.spreadRadius == kDualFocusInnerWidth + kDualFocusOuterWidth &&
          inner.color == dualFocusHaloColor(theme) &&
          inner.spreadRadius == kDualFocusInnerWidth;
    }

    Widget tabHost(Widget child) => Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{NextFocusIntent: NextFocusAction()},
        child: FocusScope(
          autofocus: true,
          child: FocusTraversalGroup(child: Center(child: child)),
        ),
      ),
    );

    BoxDecoration firstBox(WidgetTester t, Finder of) =>
        t
                .widget<DecoratedBox>(
                  find
                      .descendant(of: of, matching: find.byType(DecoratedBox))
                      .first,
                )
                .decoration
            as BoxDecoration;

    testWidgets(
      'EngravedButton primary and BistreSwitch render opaque states, OFF thumb, and keyboard-only dual rings',
      (tester) async {
        final theme = BistreThemeData.resolve(isDark: true);
        await pumpThemed(
          tester,
          tabHost(
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                EngravedButton(label: 'Save', primary: true, onPressed: () {}),
                const SizedBox(width: 12),
                BistreSwitch(
                  key: const ValueKey<String>('sw_off'),
                  value: false,
                  semanticsLabel: 'Off',
                  onChanged: (_) {},
                ),
                const SizedBox(width: 12),
                BistreSwitch(
                  key: const ValueKey<String>('sw_on'),
                  value: true,
                  semanticsLabel: 'On',
                  onChanged: (_) {},
                ),
              ],
            ),
          ),
          theme: theme,
          settle: true,
        );

        final btn = find.byType(EngravedButton);
        final g = await tester.startGesture(tester.getCenter(btn));
        await tester.pumpAndSettle();
        final pressed = firstBox(tester, btn);
        expect(pressed.color!.a, 1.0);
        expect(pressed.color, isNot(theme.accentWax));
        expect(
          tester.widget<Text>(find.text('Save')).style!.color,
          theme.onAccentWax,
        );
        expect(
          contrastOf(theme.onAccentWax, pressed.color!),
          greaterThanOrEqualTo(4.5),
        );
        await g.up();
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, btn).boxShadow, theme), isFalse);

        final offThumb = tester
            .widgetList<DecoratedBox>(
              find.descendant(
                of: find.byKey(const ValueKey<String>('sw_off')),
                matching: find.byType(DecoratedBox),
              ),
            )
            .map((b) => b.decoration as BoxDecoration)
            .firstWhere((d) => d.shape == BoxShape.circle);
        expect(offThumb.color, theme.inkMuted);

        final swOn = find.byKey(const ValueKey<String>('sw_on'));
        await tester.tap(swOn);
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, swOn).boxShadow, theme), isFalse);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, btn).boxShadow, theme), isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(hasDualRing(firstBox(tester, swOn).boxShadow, theme), isTrue);
      },
    );

    testWidgets(
      'ContextMenuRegion and BistreDropdown show 2px accentBrass border only on keyboard focus',
      (tester) async {
        final theme = BistreThemeData.resolve(isDark: false);
        await pumpThemed(
          tester,
          Center(
            child: ContextMenuRegion(
              entries: [
                ContextMenuEntry(
                  label: 'Copy',
                  icon: BistreUiIcon.copy,
                  onSelected: () {},
                ),
                ContextMenuEntry(
                  label: 'Delete',
                  icon: BistreUiIcon.trash,
                  onSelected: () {},
                ),
              ],
              child: const SizedBox(width: 120, height: 48),
            ),
          ),
          theme: theme,
          settle: true,
        );

        await secondaryClickCenter(tester, find.byType(ContextMenuRegion));
        await tester.pumpAndSettle();
        final copyRow = find.ancestor(
          of: find.text('Copy'),
          matching: find.byType(EaseDecoration),
        );
        expect((firstBox(tester, copyRow).border! as Border).top.color.a, 0.0);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        final copyBox = firstBox(tester, copyRow);
        expect((copyBox.border! as Border).top.color, theme.accentBrass);
        expect((copyBox.border! as Border).top.width, 2.0);
        expect(copyBox.color, theme.hoverTint);

        await tester.pumpWidget(const SizedBox.shrink());
        await pumpThemed(
          tester,
          Center(
            child: BistreDropdown<String>(
              selected: 'a',
              onSelected: (_) {},
              options: const [
                BistreDropdownOption(value: 'a', label: 'Alpha'),
                BistreDropdownOption(value: 'b', label: 'Beta'),
              ],
            ),
          ),
          theme: theme,
          settle: true,
        );
        await tester.tap(find.byType(BistreDropdown<String>));
        await tester.pumpAndSettle();
        BoxDecoration optBox(String label) =>
            tester
                    .widget<DecoratedBox>(
                      find
                          .ancestor(
                            of: find.text(label).last,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect((optBox('Alpha').border! as Border).top.color.a, 0.0);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        final beta = optBox('Beta');
        expect((beta.border! as Border).top.color, theme.accentBrass);
        expect((beta.border! as Border).top.width, 2.0);
        expect(beta.color, theme.hoverTint);
      },
    );
  });

  group('InkChip built-in HoverHint and overlay scoping', () {
    setUp(HoverHint.resetOverlaySuppression);
    tearDown(HoverHint.resetOverlaySuppression);

    testWidgets(
      'InkChip shows fallback/custom tooltip on hover and touch long press without firing onSelected',
      (tester) async {
        var taps = 0;
        await pumpFresh(
          tester,
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                InkChip(
                  label: 'Adaptive',
                  semanticsLabel: 'Adaptive thinking mode',
                  selected: false,
                  onSelected: () => taps++,
                ),
                const SizedBox(height: 16),
                InkChip(
                  label: 'OAuth 2.1',
                  tooltip: 'Sign in with an OAuth 2.1 token',
                  selected: true,
                  onSelected: () => taps++,
                ),
              ],
            ),
          ),
          size: const Size(800, 600),
        );

        final mouse = await createMouseAtOrigin(tester);
        await mouse.moveTo(tester.getCenter(find.text('Adaptive')));
        await tester.pump(const Duration(milliseconds: 550));
        await tester.pumpAndSettle();
        expect(find.text('Adaptive thinking mode'), findsOneWidget);

        final oauthBox = tester.getRect(find.text('OAuth 2.1'));
        final touch = await tester.startGesture(oauthBox.center);
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Sign in with an OAuth 2.1 token'), findsOneWidget);
        expect(
          tester.getRect(find.text('Sign in with an OAuth 2.1 token')).bottom,
          lessThan(oauthBox.top),
        );
        await touch.up();
        await tester.pump();
        expect(taps, 0);
        await tester.tapAt(const Offset(16, 16));
        await tester.pump();
        expect(find.text('Sign in with an OAuth 2.1 token'), findsNothing);
      },
    );

    testWidgets(
      'Popover chip reveals hint while underlying trigger stays suppressed and Escape closes hint first',
      (tester) async {
        final l10n = await pumpFresh(
          tester,
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                BistreIconButton(
                  icon: BistreUiIcon.search,
                  semanticsLabel: 'Underlying action',
                  onPressed: () {},
                ),
                const SizedBox(width: 16),
                ThinkingControl(value: 'xhigh', onChanged: (_) {}),
              ],
            ),
          ),
          size: const Size(1280, 760),
          settle: true,
        );

        final trigger = tester.getCenter(find.byType(ThinkingControl));
        final behind = tester.getCenter(find.byType(BistreIconButton));
        final mouse = await createMouseAtOrigin(tester);
        await tester.tapAt(trigger);
        await tester.pumpAndSettle();
        expect(find.byType(BistreSlider), findsOneWidget);

        await mouse.moveTo(behind);
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Underlying action'), findsNothing);

        final chip = find.widgetWithText(
          InkChip,
          l10n.t(L10nKey.chatEffortAdaptive),
        );
        await mouse.moveTo(tester.getCenter(chip));
        await tester.pump(const Duration(milliseconds: 550));
        await tester.pumpAndSettle();
        final hint = l10n.t(L10nKey.chatEffortAdaptiveHint);
        expect(find.text(hint), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(find.text(hint), findsNothing);
        expect(find.byType(BistreSlider), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(BistreSlider), findsNothing);

        await mouse.moveTo(behind);
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Underlying action'), findsNothing);
        await mouse.moveTo(behind + const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pumpAndSettle();
        expect(find.text('Underlying action'), findsOneWidget);
      },
    );

    test('Chip tooltip copy across en, vi, and ar avoids tautology', () {
      final l10n = loadShellCatalogs();
      const pairs = <(L10nKey, L10nKey)>[
        (L10nKey.chatEffortAdaptive, L10nKey.chatEffortAdaptiveHint),
        (
          L10nKey.settingsAgentMcpAuthBearer,
          L10nKey.settingsAgentMcpAuthBearerHint,
        ),
        (
          L10nKey.settingsAgentMcpAuthOauth,
          L10nKey.settingsAgentMcpAuthOauthHint,
        ),
        (L10nKey.usageScopeLastRequest, L10nKey.usageScopeLastRequestHint),
        (L10nKey.chatNavPromptsOnly, L10nKey.chatNavPromptsOnlyHint),
        (L10nKey.chatSearchThreadScope, L10nKey.chatSearchThreadScopeHint),
        (L10nKey.chatSearchAllScope, L10nKey.chatSearchAllScopeHint),
        (L10nKey.chatSvgPreview, L10nKey.chatSvgPreviewHint),
        (L10nKey.chatSvgSource, L10nKey.chatSvgSourceHint),
        (
          L10nKey.providerSetupLocalOption,
          L10nKey.providerSetupLocalOptionHint,
        ),
      ];
      for (final locale in const ['en', 'vi', 'ar']) {
        l10n.setLocale(locale);
        for (final (labelKey, hintKey) in pairs) {
          final hint = l10n.t(hintKey).trim().toLowerCase();
          expect(hint, isNotEmpty);
          expect(hint, isNot(l10n.t(labelKey).trim().toLowerCase()));
        }
      }
    });
  });
}
