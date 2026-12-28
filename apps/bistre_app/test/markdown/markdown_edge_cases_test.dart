import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/plain_preview.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Widget _withKeyboardHost(Widget child) => Shortcuts(
  shortcuts: WidgetsApp.defaultShortcuts,
  child: Actions(
    actions: WidgetsApp.defaultActions,
    child: FocusScope(
      autofocus: true,
      child: FocusTraversalGroup(child: child),
    ),
  ),
);

List<SemanticsNode> _collectSemantics(WidgetTester tester) {
  final root =
      tester.binding.renderViews.first.owner?.semanticsOwner?.rootSemanticsNode;
  final out = <SemanticsNode>[];
  void walk(SemanticsNode node) {
    out.add(node);
    node.visitChildren((child) {
      walk(child);
      return true;
    });
  }

  if (root != null) walk(root);
  return out;
}

bool _hasFocusRing(WidgetTester tester, Finder scope) {
  const theme = BistreThemeData.warmSepia;
  return tester
      .widgetList<DecoratedBox>(
        find.descendant(of: scope, matching: find.byType(DecoratedBox)),
      )
      .any((box) {
        final dec = box.decoration;
        if (dec is! BoxDecoration) return false;
        final shadows = dec.boxShadow;
        if (shadows != null && shadows.length >= 2) {
          final outer = shadows[shadows.length - 2];
          if (outer.color == focusRingColor(theme) &&
              outer.spreadRadius ==
                  kDualFocusInnerWidth + kDualFocusOuterWidth) {
            return true;
          }
        }
        if (dec.border is! Border) return false;
        final top = (dec.border! as Border).top;
        return top.width == 2 && top.color == theme.accentBrass;
      });
}

void main() {
  late BistreLocalizationController l10n;
  late CodeWrapOverrides overrides;

  setUp(() {
    l10n = loadShellCatalogs();
    overrides = CodeWrapOverrides();
  });
  tearDown(() => overrides.dispose());

  Widget host(
    String markdown, {
    ValueChanged<String>? onOpenLink,
    bool isStreaming = false,
    bool renderMath = true,
    TextDirection direction = TextDirection.ltr,
    double textScale = 1.0,
    double width = 640,
  }) => MediaQuery(
    data: MediaQueryData(
      size: Size(width, 900),
      textScaler: TextScaler.linear(textScale),
    ),
    child: BistreLocalizations(
      controller: l10n,
      child: Directionality(
        textDirection: direction,
        child: BistreTheme(
          data: BistreThemeData.warmSepia,
          child: CodeWrapScope(
            wrapByDefault: false,
            overrides: overrides,
            child: SingleChildScrollView(
              child: SizedBox(
                width: width,
                child: MarkdownFolioView(
                  markdown: markdown,
                  onCopyCode: (_) {},
                  onOpenLink: onOpenLink,
                  isStreaming: isStreaming,
                  renderMath: renderMath,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  group('syntax highlighter and plain preview', () {
    test('language-aware syntax highlighter does not color C/Rust # lines as comments', () {
      final rustSpan = highlightCodeSpans(
        '#[derive(Debug)]\nfn main() {}',
        BistreThemeData.warmSepia,
        language: 'rust',
      );
      final palette = BistreSyntaxPalette.forId(
        BistreThemeData.warmSepia.syntaxThemeId,
        isDark: false,
      );
      final rustCommentSpans = (rustSpan.children ?? const <InlineSpan>[])
          .whereType<TextSpan>()
          .where((s) => s.style?.color == palette.comment)
          .toList();
      expect(rustCommentSpans, isEmpty);

      final pySpan = highlightCodeSpans(
        '# python comment\nx = 1',
        BistreThemeData.warmSepia,
        language: 'python',
      );
      final pyCommentSpans = (pySpan.children ?? const <InlineSpan>[])
          .whereType<TextSpan>()
          .where((s) => s.style?.color == palette.comment)
          .toList();
      expect(pyCommentSpans, isNotEmpty);
    });

    test('markdownToPlainText handles nested emphasis, balanced-paren links, and 4-tick fences', () {
      const md =
          'See [**Rust**](https://en.wikipedia.org/wiki/Rust_(programming_language)) and \\*lit\\*.\n\n````md\n```rs\nfn a() {}\n```\n````';
      final plain = markdownToPlainText(md);
      expect(plain, contains('See Rust and *lit*.'));
      expect(plain, contains('```rs'));
      expect(plain, contains('fn a() {}'));
    });
  });

  group('MarkdownFolioView widget rendering edge cases', () {
    testWidgets(
      'renders H4 inline code, nested lists, task boxes, rich table cells, callouts, and details without overflow',
      (tester) async {
        String? openedUrl;
        const md = '''
#### Heading with `code` and **bold**

- [x] Done task with [Rust](https://en.wikipedia.org/wiki/Rust_(programming_language))
  - Nested sub-item with ***bold italic***
- [ ] Pending task

| Feature | Expression |
| - | -: |
| **Union** | `a | b`<br>and [ref][r1] |

> [!TIP]
> Quotes keep *italic* visually distinct from body text.

<details>
<summary>Toggle details</summary>

Revealed body inside details.

</details>

[r1]: https://example.invalid/spec
''';
        for (final cfg in <(double, double, TextDirection)>[
          (640, 1.0, TextDirection.ltr),
          (360, 2.0, TextDirection.ltr),
          (640, 1.0, TextDirection.rtl),
        ]) {
          await tester.pumpWidget(
            host(
              md,
              onOpenLink: (u) => openedUrl = u,
              width: cfg.$1,
              textScale: cfg.$2,
              direction: cfg.$3,
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text(l10n.t(L10nKey.chatCalloutTip)), findsOneWidget);
          expect(find.text('Toggle details'), findsOneWidget);
        }

        await tester.tap(find.text('Toggle details'));
        await tester.pumpAndSettle();
        expect(find.text('Revealed body inside details.'), findsOneWidget);

        await tester.tap(find.text('Rust'));
        await tester.pump();
        expect(
          openedUrl,
          'https://en.wikipedia.org/wiki/Rust_(programming_language)',
        );
      },
    );

    testWidgets(
      'isStreaming stabilizes unclosed bold without showing raw asterisks',
      (tester) async {
        await tester.pumpWidget(
          host('Answer: **still typing this conclusion', isStreaming: true),
        );
        await tester.pump();
        final text = tester
            .widgetList<RichText>(find.byType(RichText))
            .map((r) => r.text.toPlainText())
            .join();
        expect(text, contains('still typing this conclusion'));
        expect(text, isNot(contains('**')));
      },
    );

    testWidgets(
      'MdLink and MdImage accept Tab focus, show 2px focus ring, expose link semantics, and activate on Enter and Space',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          final opened = <String>[];
          await pumpThemed(
            tester,
            _withKeyboardHost(
              MarkdownFolioView(
                markdown: 'Read [Bistre guide](https://example.org/guide) and ![Architecture](https://example.org/arch.png).',
                onCopyCode: (_) {},
                onOpenLink: opened.add,
              ),
            ),
            size: const Size(520, 800),
            withOverlay: false,
            settle: true,
          );

          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          final firstLink = find.byType(PressableArea).first;
          expect(_hasFocusRing(tester, firstLink), isTrue);
          final firstSem = tester.getSemantics(firstLink).getSemanticsData();
          expect(firstSem.flagsCollection.isLink, isTrue);
          expect(firstSem.flagsCollection.isButton, isFalse);
          expect(firstSem.label, 'Bistre guide');

          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          expect(opened, <String>['https://example.org/guide']);

          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          final secondLink = find.byType(PressableArea).last;
          expect(_hasFocusRing(tester, secondLink), isTrue);
          final secondSem = tester.getSemantics(secondLink).getSemanticsData();
          expect(secondSem.flagsCollection.isLink, isTrue);
          expect(secondSem.flagsCollection.isButton, isFalse);
          expect(secondSem.label, 'Architecture');

          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pump();
          expect(opened, <String>[
            'https://example.org/guide',
            'https://example.org/arch.png',
          ]);
        } finally {
          handle.dispose();
        }
      },
    );

    testWidgets(
      'inline links preserve RTL bidi isolation and SelectableRegion copy of surrounding prose',
      (tester) async {
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied =
                  (call.arguments as Map<Object?, Object?>)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );

        await pumpThemed(
          tester,
          Overlay(
            initialEntries: <OverlayEntry>[
              OverlayEntry(
                builder: (_) => SelectableRegion(
                  selectionControls: emptyTextSelectionControls,
                  child: MarkdownFolioView(
                    markdown:
                        'Before [Docs](https://example.org/docs) after link.',
                    onCopyCode: (_) {},
                  ),
                ),
              ),
            ],
          ),
          withOverlay: false,
          settle: true,
        );

        tester.binding.scheduleFrame();
        await tester.pump();
        final el = tester.element(find.byType(MarkdownFolioView));
        Actions.invoke(
          el,
          const SelectAllTextIntent(SelectionChangedCause.keyboard),
        );
        await tester.pump();
        Actions.invoke(el, CopySelectionTextIntent.copy);
        await tester.pump();
        expect(copied, contains('Before'));
        expect(copied, contains('Docs'));
        expect(copied, contains('after link.'));

        await pumpThemed(
          tester,
          _withKeyboardHost(
            MarkdownFolioView(
              markdown: 'راجع https://example.org/ar هنا',
              onCopyCode: (_) {},
            ),
          ),
          locale: 'ar',
          textScale: 2.0,
          size: const Size(360, 800),
          withOverlay: false,
          settle: true,
        );
        expect(tester.takeException(), isNull);
        final linkText = tester.widget<RichText>(
          find
              .descendant(
                of: find.byType(PressableArea).first,
                matching: find.byType(RichText),
              )
              .first,
        );
        expect(linkText.text.toPlainText(), contains('\u2066'));
        expect(linkText.text.toPlainText(), contains('\u2069'));
      },
    );

    testWidgets(
      'MdHeading, GfmTableCard headers and data cells, and TaskCheckbox expose structural semantics',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          await pumpThemed(
            tester,
            SingleChildScrollView(
              child: MarkdownFolioView(
                markdown: '''
## Summary heading

- [x] Completed task
- [ ] Pending task

| Name | Status |
| - | - |
| Alpha | Ready |
''',
                onCopyCode: (_) {},
              ),
            ),
            size: const Size(520, 800),
            withOverlay: false,
            settle: true,
          );

          final nodes = _collectSemantics(tester);
          final headerLabels = <String>[
            for (final n in nodes)
              if (n.getSemanticsData().flagsCollection.isHeader) n.label,
          ];
          expect(headerLabels, contains('Summary heading'));
          expect(headerLabels, contains('Name'));
          expect(headerLabels, contains('Status'));
          expect(
            nodes.any(
              (n) => n.label.contains('Name') && n.label.contains('Alpha'),
            ),
            isTrue,
          );
        } finally {
          handle.dispose();
        }
      },
    );
  });

  testWidgets('Standalone Provider and Budget cards expose header semantics', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final gw = wireShareCodeGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap(
      '/tmp/bistre_provider_budget_headers',
    );
    final l10n = loadShellCatalogs();
    Finder ink(String s) =>
        find.byWidgetPredicate((w) => w is InkText && w.data == s);
    bool isHdr(Finder f) =>
        tester.getSemantics(f).getSemanticsData().flagsCollection.isHeader;
    try {
      await pumpFresh(
        tester,
        const BudgetTodaySpendCard(
          spendBadgeLabel: r'$0.00 / $5.00',
          isUnlimited: false,
          ratio: 0.25,
          reduceMotionOverride: true,
        ),
        size: const Size(800, 300),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.settingsBudgetTodaySpend))), isTrue);

      await pumpFresh(
        tester,
        ProvidersSettingsView(controller: ctrl),
        size: const Size(1280, 900),
        settle: true,
      );
      await tester.tap(find.byType(ProviderListRow).first);
      await tester.pumpAndSettle();
      final name = ctrl.providers.first.name;
      expect(
        isHdr(
          find.byWidgetPredicate(
            (w) => w is SettingsPageHeader && w.title == name,
          ),
        ),
        isTrue,
      );

      await pumpFresh(
        tester,
        Builder(
          builder: (context) => buildProviderEmptyState(
            BistreTheme.of(context),
            BistreLocalizations.of(context),
            onOpenCreate: (_) {},
          ),
        ),
        size: const Size(800, 400),
        settle: true,
      );
      expect(isHdr(ink(l10n.t(L10nKey.providerEmptyTitle))), isTrue);
    } finally {
      handle.dispose();
    }
  });
}
