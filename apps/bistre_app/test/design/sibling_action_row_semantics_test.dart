import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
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
        expect(threadLabels, contains(l10n.t(L10nKey.shellHeaderChatActions)));

        final asstLabels = _collectSemanticsLabels(asstNode);
        expect(
          asstLabels,
          contains(
            joinSemanticsLabel('Writer', l10n.t(L10nKey.chatActionMore)),
          ),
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
            matching: find.bySemanticsLabel(
              l10n.t(L10nKey.shellHeaderChatActions),
            ),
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

  testWidgets(
    'SelectableModelRow, ToolTimelineRow, and AppearanceThemeCustomizer have zero nested buttons',
    (tester) async {
      await _withSemantics(tester, () async {
        await withShell(tester, (shell) async {
          await shell.controller.applySettingMutation(
            const EngineSettingMutation.textValue(
              'custom_theme_json',
              '{"bgCanvas":"#FBF6EE","autoContrast":true}',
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
          expect(find.byType(AppearanceThemeCustomizer), findsOneWidget);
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

  testWidgets(
    'PassageItem pins branchPager flush to far end at rest and on reveal across LTR, RTL, and 320dp phone',
    (tester) async {
      PassageItem buildPassage({
        required String role,
        bool showActionsAtRest = false,
      }) => PassageItem(
        node: EngineNode(
          id: 'n-$role',
          threadId: 't1',
          role: role,
          content: 'Check branch pager alignment',
          createdAtMs: 1000,
        ),
        onOpenAttachment: (_) {},
        userName: 'You',
        assistantName: 'Bistre',
        activeProvider: null,
        showTokenMetrics: false,
        branchInfo: const BranchSlotInfo(parentKey: 'p1', index: 1, total: 2),
        showBottomDivider: false,
        reduceMotionOverride: true,
        showActionsAtRest: showActionsAtRest,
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
        onToggleBranchCompare: () {},
      );

      Finder pagerBox(String compareLabel) => find
          .ancestor(
            of: iconButtonByLabel(compareLabel),
            matching: find.byType(DecoratedBox),
          )
          .first;

      // Desktop LTR user prompt card: branchPager flush to far right at rest and on focus reveal.
      final l10n = await pumpFresh(
        tester,
        SizedBox(width: 640, child: buildPassage(role: 'user')),
        size: const Size(800, 600),
      );
      final compareLabel = l10n.t(L10nKey.chatBranchCompare);
      final headerRect = tester.getRect(find.byType(LabelControlLayout));
      final pagerBefore = tester.getRect(pagerBox(compareLabel));
      final actionsBefore = tester.getRect(find.byType(RestAccessibleActions));
      expect(pagerBefore.right, closeTo(headerRect.right, 1.0));
      expect(actionsBefore.right, lessThanOrEqualTo(pagerBefore.left));

      _focusButton(tester, iconButtonByLabel(l10n.t(L10nKey.chatActionCopy)));
      await tester.pumpAndSettle();
      final pagerAfter = tester.getRect(pagerBox(compareLabel));
      expect(pagerAfter.right, closeTo(pagerBefore.right, 0.5));
      expect(pagerAfter.left, closeTo(pagerBefore.left, 0.5));

      // Desktop RTL assistant passage: branchPager flush to far left with actions on start (right).
      await pumpFresh(
        tester,
        Directionality(
          textDirection: TextDirection.rtl,
          child: SizedBox(width: 640, child: buildPassage(role: 'assistant')),
        ),
        size: const Size(800, 600),
      );
      final rtlHeader = tester.getRect(find.byType(LabelControlLayout));
      final rtlPager = tester.getRect(pagerBox(compareLabel));
      final rtlActions = tester.getRect(find.byType(RestAccessibleActions));
      expect(rtlPager.left, closeTo(rtlHeader.left, 1.0));
      expect(rtlPager.right, lessThanOrEqualTo(rtlActions.left));

      // Phone 320dp @ 200% text scale: branchPager flush to far right with zero trailing gap.
      await pumpFresh(
        tester,
        SizedBox(
          width: 300,
          child: buildPassage(role: 'assistant', showActionsAtRest: true),
        ),
        size: const Size(320, 600),
        textScale: 2.0,
      );
      final phonePassage = tester.getRect(find.byType(PassageItem));
      final phonePager = tester.getRect(pagerBox(compareLabel));
      expect(phonePager.right, closeTo(phonePassage.right, 1.0));
    },
  );

  testWidgets(
    'PassageItem aligns action buttons to start and pins only branchPager to far end on phone LTR, RTL, and 320dp wrapped',
    (tester) async {
      PassageItem buildAssistantPhonePassage() => PassageItem(
        node: const EngineNode(
          id: 'n-phone-assistant',
          threadId: 't1',
          role: 'assistant',
          content: 'Check mobile action toolbar alignment.',
          createdAtMs: 1000,
        ),
        onOpenAttachment: (_) {},
        userName: 'You',
        assistantName: 'Bistre',
        activeProvider: null,
        showTokenMetrics: false,
        branchInfo: const BranchSlotInfo(parentKey: 'p1', index: 1, total: 2),
        showBottomDivider: false,
        reduceMotionOverride: true,
        showActionsAtRest: true,
        onCopy: () {},
        onCopyCode: (_) {},
        onSaveCode: (_, _) async {},
        onReply: () {},
        onQuoteThinking: (_) {},
        onToggleContextPin: () {},
        onEditResend: null,
        onSpeak: () {},
        onRegenerate: () {},
        onDelete: () {},
        onBranchDelta: (_) {},
        onToggleBranchCompare: () {},
      );

      Finder pagerBox(String compareLabel) => find
          .ancestor(
            of: iconButtonByLabel(compareLabel),
            matching: find.byType(DecoratedBox),
          )
          .first;

      // Single-line phone width (LTR): actions flush start (left), branchPager flush end (right).
      final l10n = await pumpFresh(
        tester,
        SizedBox(width: 366, child: buildAssistantPhonePassage()),
        size: const Size(390, 844),
      );
      final compareLabel = l10n.t(L10nKey.chatBranchCompare);
      final ltrPassage = tester.getRect(find.byType(PassageItem));
      final ltrActions = tester.getRect(find.byType(RestAccessibleActions));
      final ltrPager = tester.getRect(pagerBox(compareLabel));
      expect((ltrActions.center.dy - ltrPager.center.dy).abs(), lessThan(4.0));
      expect(ltrActions.left, closeTo(ltrPassage.left, 1.0));
      expect(ltrPager.right, closeTo(ltrPassage.right, 1.0));
      expect(ltrPager.left, greaterThan(ltrActions.right + 20.0));

      // Single-line phone width (RTL): actions flush start (right), branchPager flush end (left).
      await pumpFresh(
        tester,
        Directionality(
          textDirection: TextDirection.rtl,
          child: SizedBox(width: 366, child: buildAssistantPhonePassage()),
        ),
        size: const Size(390, 844),
      );
      final rtlPassage = tester.getRect(find.byType(PassageItem));
      final rtlActions = tester.getRect(find.byType(RestAccessibleActions));
      final rtlPager = tester.getRect(pagerBox(compareLabel));
      expect(rtlActions.right, closeTo(rtlPassage.right, 1.0));
      expect(rtlPager.left, closeTo(rtlPassage.left, 1.0));
      expect(rtlActions.left, greaterThan(rtlPager.right + 20.0));

      // Narrow 320dp @ 200% text scale (LTR): wrapped onto two rows, actions start, pager end.
      await pumpFresh(
        tester,
        SizedBox(width: 296, child: buildAssistantPhonePassage()),
        size: const Size(320, 600),
        textScale: 2.0,
      );
      final wrapLtrPassage = tester.getRect(find.byType(PassageItem));
      final wrapLtrActions = tester.getRect(find.byType(RestAccessibleActions));
      final wrapLtrPager = tester.getRect(pagerBox(compareLabel));
      expect(wrapLtrPager.top, greaterThanOrEqualTo(wrapLtrActions.bottom - 1));
      expect(wrapLtrActions.left, closeTo(wrapLtrPassage.left, 1.0));
      expect(wrapLtrPager.right, closeTo(wrapLtrPassage.right, 1.0));

      // Narrow 320dp @ 200% text scale (RTL): wrapped onto two rows, actions start (right), pager end (left).
      await pumpFresh(
        tester,
        Directionality(
          textDirection: TextDirection.rtl,
          child: SizedBox(width: 296, child: buildAssistantPhonePassage()),
        ),
        size: const Size(320, 600),
        textScale: 2.0,
      );
      final wrapRtlPassage = tester.getRect(find.byType(PassageItem));
      final wrapRtlActions = tester.getRect(find.byType(RestAccessibleActions));
      final wrapRtlPager = tester.getRect(pagerBox(compareLabel));
      expect(wrapRtlPager.top, greaterThanOrEqualTo(wrapRtlActions.bottom - 1));
      expect(wrapRtlActions.right, closeTo(wrapRtlPassage.right, 1.0));
      expect(wrapRtlPager.left, closeTo(wrapRtlPassage.left, 1.0));
    },
  );

  group('WCAG 2.2 control contrast and dual-color focus rings', () {
    bool hasDualRing(List<BoxShadow>? shadows, BistreThemeData theme) {
      if (shadows == null || shadows.length < 2) return false;
      final outer = shadows[shadows.length - 2];
      final inner = shadows[shadows.length - 1];
      return outer.color == calibratedFocusRingColor(theme) &&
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

        final swOffPaint = tester.widget<CustomPaint>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('sw_off')),
            matching: find.byType(CustomPaint),
          ),
        );
        final offPainter = swOffPaint.painter! as ArchitecturalSwitchPainter;
        expect(offPainter.progress, 0.0);
        expect(offPainter.resolveThumbFills().$1.a, 1.0);
        expect(
          tester
              .widgetList<DecoratedBox>(
                find.descendant(
                  of: find.byKey(const ValueKey<String>('sw_off')),
                  matching: find.byType(DecoratedBox),
                ),
              )
              .map((b) => b.decoration)
              .whereType<BoxDecoration>()
              .where((d) => d.shape == BoxShape.circle),
          isEmpty,
        );

        final swOn = find.byKey(const ValueKey<String>('sw_on'));
        await tester.tap(swOn);
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: swOn, matching: find.byType(DecoratedBox)),
          findsNothing,
        );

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
              entriesBuilder: () => [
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
        final copyMenuRow = find.ancestor(
          of: find.text('Copy'),
          matching: find.byType(ContextMenuRow),
        );
        bool hasInsetRing(Finder scope) => tester
            .widgetList<DecoratedBox>(
              find.descendant(
                of: find.descendant(
                  of: scope,
                  matching: find.byType(BistreFocusRing),
                ),
                matching: find.byType(DecoratedBox),
              ),
            )
            .any((box) {
              final dec = box.decoration;
              if (dec is! BoxDecoration || dec.border is! Border) return false;
              final top = (dec.border! as Border).top;
              return top.width == kDualFocusOuterWidth &&
                  top.color == focusRingColor(theme);
            });
        expect(firstBox(tester, copyRow).border, isNull);
        expect(hasInsetRing(copyMenuRow), isFalse);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        final copyBox = firstBox(tester, copyRow);
        expect(copyBox.border, isNull);
        expect(hasInsetRing(copyMenuRow), isTrue);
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
        expect((beta.border! as Border).top.color, focusRingColor(theme));
        expect((beta.border! as Border).top.width, 2.0);
        expect(beta.color, theme.hoverTint);
      },
    );

    testWidgets(
      'PopoverPlacement helpers return safe defaults for unmounted anchor contexts',
      (tester) async {
        BuildContext? anchorCtx;
        BuildContext? hostCtx;
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(400, 800)),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Builder(
                builder: (ctx) {
                  hostCtx = ctx;
                  return Builder(
                    builder: (inner) {
                      anchorCtx = inner;
                      return const SizedBox.square(dimension: 40);
                    },
                  );
                },
              ),
            ),
          ),
        );
        final unmounted = anchorCtx!;
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(400, 800)),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Builder(
                builder: (ctx) {
                  hostCtx = ctx;
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
        expect(unmounted.mounted, isFalse);

        final shift = PopoverPlacement.popoverShiftFor(
          unmounted,
          width: 200,
          alignStart: true,
        );
        final vert = PopoverPlacement.verticalPlacementFor(
          unmounted,
          preferredMaxHeight: 120,
        );
        final side = PopoverPlacement.sidePlacementFor(
          hostCtx!,
          anchorContext: unmounted,
          dir: TextDirection.ltr,
          preferredWidth: 200,
          minBesideWidth: 160,
          preferredMaxHeight: 200,
          gap: 8,
        );
        expect(shift, 0);
        expect(vert.openBelow, isFalse);
        expect(vert.maxHeight, 120);
        expect(side.width, lessThanOrEqualTo(200));
      },
    );
  });
}
