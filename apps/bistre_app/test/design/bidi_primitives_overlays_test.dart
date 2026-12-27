import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/quill_input_helpers.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/chat/overlays/message_nav_rail.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_helpers.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'panel_header_semantics_suite.dart';
import 'responsive_primitives_cases.dart';
import 'two_press_controls_suite.dart' as two_press_suite;

Widget _focusBtn(FocusNode node, String label, VoidCallback onTap) =>
    BistreInteractive(
      focusNode: node,
      semanticsLabel: label,
      onTap: onTap,
      builder: (_, _, _) => InkText(label),
    );

void main() {
  testWidgets(
    'InkText codeBlock defaults to LTR in RTL and honors explicit textDirection',
    (tester) async {
      await pumpFresh(
        tester,
        const Column(
          children: [
            InkText('cargo test --locked', role: InkTextRole.codeBlock),
            InkText(
              'مرحبا',
              role: InkTextRole.codeBlock,
              textDirection: TextDirection.rtl,
            ),
            InkText.caption(
              'https://example.test/api',
              textDirection: TextDirection.ltr,
            ),
            InkText('نص عربي'),
          ],
        ),
        locale: 'ar',
      );

      final codeText = tester.widget<Text>(find.text('cargo test --locked'));
      expect(codeText.textDirection, TextDirection.ltr);

      final overrideText = tester.widget<Text>(find.text('مرحبا'));
      expect(overrideText.textDirection, TextDirection.rtl);

      final captionText = tester.widget<Text>(
        find.text('https://example.test/api'),
      );
      expect(captionText.textDirection, TextDirection.ltr);

      final bodyText = tester.widget<Text>(find.text('نص عربي'));
      expect(bodyText.textDirection, isNull);
    },
  );

  testWidgets(
    'QuillInput textDirection isolates EditableText to LTR while keeping chrome RTL',
    (tester) async {
      final ctrl = TextEditingController();
      final focus = FocusNode();
      final rowCtrl = TextEditingController();
      final rowFocus = FocusNode();
      final labeledCtrl = TextEditingController();
      final labeledFocus = FocusNode();
      final barCtrl = TextEditingController();
      final barFocus = FocusNode();
      addTearDown(() {
        for (final c in [ctrl, rowCtrl, labeledCtrl, barCtrl]) {
          c.dispose();
        }
        for (final f in [focus, rowFocus, labeledFocus, barFocus]) {
          f.dispose();
        }
      });

      await pumpFresh(
        tester,
        Column(
          children: [
            QuillInput(
              key: const Key('ltr_input'),
              controller: ctrl,
              focusNode: focus,
              placeholder: 'أدخل المفتاح',
              semanticsLabel: 'مفتاح API',
              errorText: 'مفتاح غير صالح',
              technical: true,
              onSubmitted: () {},
              trailing: const SizedBox(key: Key('ltr_trailing'), width: 24),
            ),
            SettingsInputRow(
              label: 'الرابط',
              controller: rowCtrl,
              focusNode: rowFocus,
              placeholder: 'https://api.example.test',
              technical: true,
            ),
            SettingsLabeledInput(
              inputKey: const Key('labeled_ltr'),
              label: 'الجدول',
              controller: labeledCtrl,
              focusNode: labeledFocus,
              placeholder: '0 9 * * *',
              technical: true,
              onSubmitted: () {},
            ),
            SettingsInputActionBar(
              controller: barCtrl,
              focusNode: barFocus,
              placeholder: '/v1/chat/completions',
              actionLabel: 'حفظ',
              technical: true,
              onSubmit: () {},
            ),
          ],
        ),
        locale: 'ar',
      );

      for (final scope in [
        find.byKey(const Key('ltr_input')),
        find.byType(SettingsInputRow),
        find.byKey(const Key('labeled_ltr')),
        find.byType(SettingsInputActionBar),
      ]) {
        final ed = tester.widget<EditableText>(
          find.descendant(of: scope, matching: find.byType(EditableText)),
        );
        expect(ed.textDirection, TextDirection.ltr);
        expect(ed.autocorrect, isFalse);
        expect(ed.enableSuggestions, isFalse);
      }
      expect(
        Directionality.of(tester.element(find.byType(QuillPlaceholder).first)),
        TextDirection.rtl,
      );
      expect(
        Directionality.of(
          tester.element(find.byKey(const Key('ltr_trailing'))),
        ),
        TextDirection.rtl,
      );
      expect(
        Directionality.of(tester.element(find.byType(QuillInlineError))),
        TextDirection.rtl,
      );
      expect(
        Directionality.of(tester.element(find.byType(EngravedButton))),
        TextDirection.rtl,
      );
    },
  );

  testWidgets(
    'buildHighlightedPlainText derives contentDirection with and without highlights',
    (tester) async {
      await pumpFresh(
        tester,
        Builder(
          builder: (context) => Column(
            children: [
              KeyedSubtree(
                key: const Key('plain_in_rtl'),
                child: buildHighlightedPlainText(context, 'Hello world!'),
              ),
              KeyedSubtree(
                key: const Key('rich_in_rtl'),
                child: SearchHighlightScope(
                  cursor: SearchHighlightCursor(
                    const SearchHighlightSpec(query: 'world'),
                  ),
                  child: Builder(
                    builder: (ctx) =>
                        buildHighlightedPlainText(ctx, 'Hello world!'),
                  ),
                ),
              ),
            ],
          ),
        ),
        locale: 'ar',
      );

      final plainInRtl = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('plain_in_rtl')),
          matching: find.byType(Text),
        ),
      );
      expect(plainInRtl.textDirection, TextDirection.ltr);

      final richInRtl = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('rich_in_rtl')),
          matching: find.byType(Text),
        ),
      );
      expect(richInRtl.textSpan, isNotNull);
      expect(richInRtl.textDirection, TextDirection.ltr);

      await pumpFresh(
        tester,
        Builder(
          builder: (context) => Column(
            children: [
              KeyedSubtree(
                key: const Key('plain_in_ltr'),
                child: buildHighlightedPlainText(context, 'مرحبا بالعالم!'),
              ),
              KeyedSubtree(
                key: const Key('rich_in_ltr'),
                child: SearchHighlightScope(
                  cursor: SearchHighlightCursor(
                    const SearchHighlightSpec(query: 'بالعالم'),
                  ),
                  child: Builder(
                    builder: (ctx) =>
                        buildHighlightedPlainText(ctx, 'مرحبا بالعالم!'),
                  ),
                ),
              ),
            ],
          ),
        ),
      );

      final plainInLtr = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('plain_in_ltr')),
          matching: find.byType(Text),
        ),
      );
      expect(plainInLtr.textDirection, TextDirection.rtl);

      final richInLtr = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('rich_in_ltr')),
          matching: find.byType(Text),
        ),
      );
      expect(richInLtr.textSpan, isNotNull);
      expect(richInLtr.textDirection, TextDirection.rtl);
    },
  );

  testWidgets(
    'GlobalSearchHitCard applies contentDirection in RTL mode with and without highlights',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      await pumpFresh(
        tester,
        Column(
          children: [
            GlobalSearchHitCard(
              key: const Key('hit_en_plain'),
              controller: ctrl,
              hit: const EngineSearchHit(
                nodeId: 'n1',
                threadId: 't1',
                threadTitle: 'WAL',
                role: 'user',
                snippet: 'How should we keep WAL fast?',
                createdAtMs: 1710411660000,
              ),
              isSelected: false,
              use24Hour: false,
              onHoverEnter: () {},
              onTap: () {},
            ),
            GlobalSearchHitCard(
              key: const Key('hit_en_hl'),
              controller: ctrl,
              hit: const EngineSearchHit(
                nodeId: 'n2',
                threadId: 't1',
                threadTitle: 'WAL',
                role: 'user',
                snippet: 'How should we keep WAL fast?',
                highlightRanges: [(start: 19, end: 22)],
                createdAtMs: 1710411660000,
              ),
              isSelected: true,
              use24Hour: false,
              onHoverEnter: () {},
              onTap: () {},
            ),
            GlobalSearchHitCard(
              key: const Key('hit_ar_hl'),
              controller: ctrl,
              hit: const EngineSearchHit(
                nodeId: 'n3',
                threadId: 't1',
                threadTitle: 'محادثة',
                role: 'user',
                snippet: 'ملخص نتائج البحث في النظام؟',
                highlightRanges: [(start: 11, end: 16)],
                createdAtMs: 1710411660000,
              ),
              isSelected: false,
              use24Hour: false,
              onHoverEnter: () {},
              onTap: () {},
            ),
          ],
        ),
        locale: 'ar',
      );
      final enPlain = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('hit_en_plain')),
          matching: find.text('How should we keep WAL fast?'),
        ),
      );
      expect(enPlain.textDirection, TextDirection.ltr);
      final enHl = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('hit_en_hl')),
          matching: find.byWidgetPredicate(
            (w) => w is Text && w.textSpan != null,
          ),
        ),
      );
      expect(enHl.textDirection, TextDirection.ltr);
      final arHl = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const Key('hit_ar_hl')),
          matching: find.byWidgetPredicate(
            (w) => w is Text && w.textSpan != null,
          ),
        ),
      );
      expect(arHl.textDirection, TextDirection.rtl);
    },
  );

  testWidgets(
    'ContextMenuRegion opens leftward from pointer in RTL and clamps within margin',
    (tester) async {
      Future<void> openAt(Offset pointer) async {
        await pumpFresh(
          tester,
          ContextMenuRegion(
            entriesBuilder: () => [
              ContextMenuEntry(
                label: 'نسخ',
                icon: BistreUiIcon.copy,
                onSelected: () {},
              ),
            ],
            child: const SizedBox.expand(),
          ),
          size: const Size(800, 600),
          locale: 'ar',
        );
        final gesture = await tester.startGesture(
          pointer,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await gesture.up();
        await tester.pumpAndSettle();
      }

      const midPointer = Offset(500, 200);
      await openAt(midPointer);
      final midSurface = find.byType(FolioSurface);
      expect(midSurface, findsOneWidget);
      final midRect = tester.getRect(midSurface);
      expect(midRect.right, closeTo(midPointer.dx, 0.5));
      expect(midRect.left, closeTo(midPointer.dx - midRect.width, 0.5));
      expect(midRect.top, closeTo(midPointer.dy, 0.5));

      await openAt(const Offset(40, 200));
      final clampedRect = tester.getRect(find.byType(FolioSurface));
      expect(clampedRect.left, closeTo(8.0, 0.5));
    },
  );

  testWidgets(
    'BistreSlider paints unclipped keyboard-only dual-color focus ring in LTR and RTL',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final t = preset.theme;
        expect(
          contrastOf(dualFocusHaloColor(t), t.accentBrass),
          greaterThanOrEqualTo(3.0),
        );
        for (final bg in [t.bgCanvas, t.bgSurface, t.bgElevated]) {
          expect(contrastOf(t.borderControl, bg), greaterThanOrEqualTo(3.0));
        }
      }
      final theme = BistreThemeData.resolve(isDark: true);
      final sliderPaint = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is BistreSliderPainter,
      );
      BistreSliderPainter painterOf() =>
          tester.widget<CustomPaint>(sliderPaint).painter!
              as BistreSliderPainter;
      for (final (locale, val) in const [
        ('en', 0.0),
        ('en', 100.0),
        ('ar', 0.0),
        ('ar', 100.0),
      ]) {
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpThemed(
          tester,
          Shortcuts(
            shortcuts: const <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
            },
            child: Actions(
              actions: <Type, Action<Intent>>{
                NextFocusIntent: NextFocusAction(),
              },
              child: FocusScope(
                autofocus: true,
                child: SizedBox(
                  width: 220,
                  child: BistreSlider(
                    value: val,
                    min: 0,
                    max: 100,
                    semanticsLabel: 'Limit',
                    onChanged: (_) {},
                  ),
                ),
              ),
            ),
          ),
          theme: theme,
          locale: locale,
          settle: true,
        );
        expect(painterOf().focusHaloColor, isNull);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        final p = painterOf();
        expect(p.focusHaloColor, dualFocusHaloColor(theme));
        expect(p.fillColor, theme.accentBrass);
        final outerR =
            8.0 * p.thumbScale + kDualFocusInnerWidth + kDualFocusOuterWidth;
        final cx = p.thumbCenterXForWidth(220);
        expect(cx - outerR, greaterThanOrEqualTo(0.0));
        expect(cx + outerR, lessThanOrEqualTo(220.0));
        expect(15.0 - outerR, greaterThanOrEqualTo(0.0));
        expect(15.0 + outerR, lessThanOrEqualTo(30.0));
      }

      await pumpThemed(
        tester,
        const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(width: 200, child: FolioProgressBar(progress: 0.4)),
          ],
        ),
        theme: theme,
        withOverlay: false,
        settle: true,
      );
      Color borderOf(Type t) {
        final f = find.descendant(
          of: find.byType(t),
          matching: find.byType(DecoratedBox),
        );
        final dec = tester.widget<DecoratedBox>(f.first).decoration;
        return ((dec as BoxDecoration).border! as Border).top.color;
      }

      expect(borderOf(FolioProgressBar), theme.borderControl);
    },
  );

  testWidgets(
    'ContextMenuRegion opens via Shift+F10 and ContextMenu key, traps Tab/Shift+Tab, restores focus on Escape and action, and respects intentional focus transfer',
    (tester) async {
      final triggerFocus = FocusNode(debugLabel: 'ctx_trigger');
      final bgFocus = FocusNode(debugLabel: 'ctx_bg');
      final targetFocus = FocusNode(debugLabel: 'ctx_target');
      addTearDown(() {
        triggerFocus.dispose();
        bgFocus.dispose();
        targetFocus.dispose();
      });

      var copyCount = 0;
      await pumpThemed(
        tester,
        Column(
          children: [
            _focusBtn(bgFocus, 'Outside Button', () {}),
            _focusBtn(targetFocus, 'Move Target', () {}),
            ContextMenuRegion(
              entriesBuilder: () => <ContextMenuEntry>[
                ContextMenuEntry(
                  label: 'Copy',
                  icon: BistreUiIcon.copy,
                  onSelected: () => copyCount++,
                ),
                ContextMenuEntry(
                  label: 'Focus Target',
                  icon: BistreUiIcon.edit,
                  onSelected: targetFocus.requestFocus,
                ),
              ],
              child: _focusBtn(triggerFocus, 'Target Region', () {}),
            ),
          ],
        ),
        size: const Size(800, 600),
        settle: true,
      );

      // Open via Shift+F10, trap Tab/Shift+Tab, dismiss via Escape.
      triggerFocus.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Focus Target'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(bgFocus.hasFocus, isFalse);
      expect(triggerFocus.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsNothing);
      expect(triggerFocus.hasFocus, isTrue);

      // Open via ContextMenu key, select action without focus change -> restores to trigger.
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.text('Copy'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(copyCount, 1);
      expect(triggerFocus.hasFocus, isTrue);

      // Open again and select action that intentionally moves focus -> keeps new focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(targetFocus.hasFocus, isTrue);
    },
  );

  testWidgets(
    'hidden MessageNavRail excludes offscreen controls from Tab traversal',
    (tester) async {
      final beforeFocus = FocusNode(debugLabel: 'before_rail');
      final afterFocus = FocusNode(debugLabel: 'after_rail');
      addTearDown(() {
        beforeFocus.dispose();
        afterFocus.dispose();
      });

      final nodes = <EngineNode>[
        const EngineNode(
          id: 'n-0',
          threadId: 't-1',
          role: 'user',
          content: 'First',
          createdAtMs: 1,
        ),
        const EngineNode(
          id: 'n-1',
          threadId: 't-1',
          role: 'assistant',
          content: 'Second',
          createdAtMs: 2,
        ),
      ];

      await pumpThemed(
        tester,
        Shortcuts(
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.tab): NextFocusIntent(),
          },
          child: Actions(
            actions: <Type, Action<Intent>>{NextFocusIntent: NextFocusAction()},
            child: Column(
              children: [
                _focusBtn(beforeFocus, 'Before Rail', () {}),
                MessageNavRail(
                  nodes: nodes,
                  visible: false,
                  reduceMotionOverride: true,
                  onJumpTop: () {},
                  onJumpPrev: () {},
                  onJumpNext: () {},
                  onJumpLatest: () {},
                  onJumpToIndex: (_) {},
                ),
                _focusBtn(afterFocus, 'After Rail', () {}),
              ],
            ),
          ),
        ),
        size: const Size(800, 600),
        settle: true,
      );

      final railExcludeFocus = tester.widget<ExcludeFocus>(
        find
            .descendant(
              of: find.byType(MessageNavRail),
              matching: find.byType(ExcludeFocus),
            )
            .first,
      );
      expect(railExcludeFocus.excluding, isTrue);

      beforeFocus.requestFocus();
      await tester.pump();
      expect(beforeFocus.hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(afterFocus.hasFocus, isTrue);
    },
  );

  registerPanelHeaderSemanticsTests();
  registerResponsivePrimitivesCases();

  testWidgets(
    'ComposerTriggerMenu and localized technical summaries isolate LTR runs in Arabic RTL',
    (tester) async {
      late BistreLocalizationController arL10n;
      await pumpFresh(
        tester,
        Builder(
          builder: (context) {
            arL10n = BistreLocalizations.of(context);
            return ComposerTriggerMenu(
              title: 'الأوامر',
              selectedIndex: 0,
              reduceMotionOverride: true,
              onSelect: (_) {},
              onHoverIndex: (_) {},
              items: const [
                ComposerTriggerItem(
                  token: '/rewind',
                  label: '/rewind',
                  description: 'العودة إلى نقطة سابقة',
                  icon: BistreUiIcon.rewind,
                ),
                ComposerTriggerItem(
                  token: 'main.dart ',
                  label: 'main.dart',
                  description: '/workspace/bistre/apps',
                  icon: BistreUiIcon.document,
                  descriptionDirection: TextDirection.ltr,
                ),
              ],
            );
          },
        ),
        locale: 'ar',
      );
      TextDirection? dirOf(String text) =>
          tester.widget<Text>(find.text(text)).textDirection;
      expect(dirOf('/rewind'), TextDirection.ltr);
      expect(dirOf('العودة إلى نقطة سابقة'), isNull);
      expect(dirOf('main.dart'), TextDirection.ltr);
      expect(dirOf('/workspace/bistre/apps'), TextDirection.ltr);
      final reqUrl = arL10n.t(L10nKey.settingsProviderRequestsGoTo, {
        'url': arL10n.isolateLtr('https://api.example.test/v1/chat'),
      });
      final unreachable = arL10n.t(L10nKey.providerSetupErrorUnreachable, {
        'provider': 'Ollama',
        'host': arL10n.isolateLtr('127.0.0.1:11434'),
      });
      expect(reqUrl, contains('\u2066https://api.example.test/v1/chat\u2069'));
      expect(unreachable, contains('\u2066127.0.0.1:11434\u2069'));
      String headerFor(String tool, String argsJson) => consequenceHeaderLabel(
        steps: [
          ToolTimelineStep(
            entry: ToolActivityEntry(
              id: 't-$tool',
              toolName: tool,
              summary: '',
              status: 'done',
              argumentsJson: argsJson,
            ),
          ),
        ],
        totalDurationMs: 1000,
        isStreaming: false,
        l10n: arL10n,
      );
      for (final (tool, args, expected) in const [
        ('edit_file', '{"path":"lib/main.dart"}', 'main.dart'),
        ('shell', '{"command":"cargo test --locked"}', 'cargo test --locked'),
        ('read_file', '{"path":"docs/DESIGN.md"}', 'DESIGN.md'),
        ('mcp_lookup', '{"path":"src/app.rs"}', 'src/app.rs'),
      ]) {
        expect(headerFor(tool, args), contains('\u2066$expected\u2069'));
      }
    },
  );

  two_press_suite.main();
}
