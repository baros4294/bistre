import 'package:bistre_app/design/bistre_icons.dart';
import 'package:bistre_app/design/bistre_theme.dart';
import 'package:bistre_app/design/context_menu.dart';
import 'package:bistre_app/design/ink_primitives.dart';
import 'package:bistre_app/features/chat/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/svg_preview_painter.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';

/// Streaming Markdown regressions (Spec 08 "Code Fences"): long fences render as independent
/// line chunks whose finished widgets are reused while the reply grows, and the open-fence
/// parse memo falls back to a full parse as soon as a fence marker arrives.
void main() {
  late BistreLocalizationController l10n;
  late CodeWrapOverrides overrides;

  setUp(() {
    l10n = loadDiskCatalogs();
    overrides = CodeWrapOverrides();
  });
  tearDown(() => overrides.dispose());

  Widget host(String markdown) => BistreLocalizations(
    controller: l10n,
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: CodeWrapScope(
          wrapByDefault: false,
          overrides: overrides,
          child: SingleChildScrollView(
            child: MarkdownFolioView(markdown: markdown, onCopyCode: (_) {}),
          ),
        ),
      ),
    ),
  );

  Finder codeParagraphs() => find.descendant(
    of: find.byWidgetPredicate(
      (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
    ),
    matching: find.byType(RichText),
  );

  String codeOf(String body) => '```rust\n$body';

  testWidgets('long fences render as exact line chunks', (tester) async {
    final lines = List<String>.generate(100, (i) => 'let v$i = $i;');
    final code = lines.join('\n');
    await tester.pumpWidget(host('${codeOf(code)}\n```\n'));
    final chunks = tester.widgetList<RichText>(codeParagraphs()).toList();
    expect(chunks, hasLength((100 / kCodeChunkLines).ceil()));
    expect(chunks.map((c) => c.text.toPlainText()).join('\n'), code);
    expect(tester.takeException(), isNull);
  });

  testWidgets('finished chunks are reused while the fence streams', (
    tester,
  ) async {
    final buffer = StringBuffer();
    for (var i = 0; i < kCodeChunkLines + 4; i++) {
      buffer.write('let v$i = $i;\n');
    }
    await tester.pumpWidget(host(codeOf(buffer.toString())));
    final firstBefore = tester.widgetList<RichText>(codeParagraphs()).first;
    final paragraphBefore = tester.renderObject(codeParagraphs().first);

    buffer.write('let grown = 1;\n');
    await tester.pumpWidget(host(codeOf(buffer.toString())));
    final firstAfter = tester.widgetList<RichText>(codeParagraphs()).first;
    expect(identical(firstBefore, firstAfter), isTrue);
    expect(
      identical(paragraphBefore, tester.renderObject(codeParagraphs().first)),
      isTrue,
    );
    expect(
      tester.widgetList<RichText>(codeParagraphs()).last.text.toPlainText(),
      contains('let grown = 1;'),
    );
  });

  testWidgets('a closing fence ends the streaming fast path', (tester) async {
    var md = codeOf('fn a() {}\n');
    await tester.pumpWidget(host(md));
    md = '$md``';
    await tester.pumpWidget(host(md));
    // The closing marker straddles two deltas.
    md = '$md`\nAfter the fence.';
    await tester.pumpWidget(host(md));
    expect(find.text('After the fence.', findRichText: true), findsOneWidget);
    final code = tester
        .widgetList<RichText>(codeParagraphs())
        .map((c) => c.text.toPlainText())
        .join('\n');
    expect(code, 'fn a() {}');
  });

  testWidgets(
    'cached code card shell preserves header controls across streaming deltas',
    (tester) async {
      final buffer = StringBuffer();
      for (var i = 0; i < 10; i++) {
        buffer.write('let line_$i = compute_value($i);\n');
      }
      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: CodeWrapScope(
                wrapByDefault: false,
                overrides: overrides,
                child: SingleChildScrollView(
                  child: MarkdownFolioView(
                    markdown: codeOf(buffer.toString()),
                    onCopyCode: (_) {},
                    onSaveCode: (_, _) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final menuBefore = tester.widget<ContextMenuRegion>(
        find.byType(ContextMenuRegion),
      );
      final buttonsBefore = tester
          .widgetList<BistreIconButton>(find.byType(BistreIconButton))
          .toList();
      expect(buttonsBefore, hasLength(4));
      expect(
        find.text(
          l10n.t(L10nKey.chatCodeHeader, <String, Object?>{
            'language': 'rust',
            'count': 10,
          }),
        ),
        findsOneWidget,
      );

      for (var i = 10; i < 15; i++) {
        buffer.write('let line_$i = compute_value($i);\n');
      }
      await tester.pumpWidget(
        BistreLocalizations(
          controller: l10n,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: CodeWrapScope(
                wrapByDefault: false,
                overrides: overrides,
                child: SingleChildScrollView(
                  child: MarkdownFolioView(
                    markdown: codeOf(buffer.toString()),
                    onCopyCode: (_) {},
                    onSaveCode: (_, _) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      final menuAfter = tester.widget<ContextMenuRegion>(
        find.byType(ContextMenuRegion),
      );
      final buttonsAfter = tester
          .widgetList<BistreIconButton>(find.byType(BistreIconButton))
          .toList();
      expect(
        identical(menuBefore, menuAfter),
        isTrue,
        reason: 'streaming deltas must reuse the cached code card shell',
      );
      expect(buttonsAfter, hasLength(buttonsBefore.length));
      for (var i = 0; i < buttonsBefore.length; i++) {
        expect(
          identical(buttonsBefore[i], buttonsAfter[i]),
          isTrue,
          reason: 'header action button $i must stay cached across deltas',
        );
      }
      expect(
        find.text(
          l10n.t(L10nKey.chatCodeHeader, <String, Object?>{
            'language': 'rust',
            'count': 15,
          }),
        ),
        findsOneWidget,
      );
      expect(
        tester.widgetList<RichText>(codeParagraphs()).last.text.toPlainText(),
        contains('let line_14 = compute_value(14);'),
      );
    },
  );

  testWidgets(
    'cached code card shell updates on wrap, fold, copy, save, SVG preview, theme, and locale changes',
    (tester) async {
      String? copiedCode;
      String? savedCode;
      String? savedLang;

      Widget buildCard({
        required String markdown,
        required BistreThemeData theme,
        bool foldCodeBlocks = false,
        bool includeSave = true,
      }) => BistreLocalizations(
        controller: l10n,
        child: Directionality(
          textDirection: l10n.textDirection,
          child: BistreTheme(
            data: theme,
            child: CodeWrapScope(
              wrapByDefault: false,
              overrides: overrides,
              child: SingleChildScrollView(
                child: MarkdownFolioView(
                  markdown: markdown,
                  foldCodeBlocks: foldCodeBlocks,
                  onCopyCode: (code) => copiedCode = code,
                  onSaveCode: includeSave
                      ? (code, lang) {
                          savedCode = code;
                          savedLang = lang;
                        }
                      : null,
                ),
              ),
            ),
          ),
        ),
      );

      Finder iconButtonByLabel(L10nKey key) => find.byWidgetPredicate(
        (w) => w is BistreIconButton && w.semanticsLabel == l10n.t(key),
      );

      var body =
          'fn alpha() -> i32 { 1 }\nfn beta() -> i32 { 2 }\nfn gamma() -> i32 { 3 }\n';
      await tester.pumpWidget(
        buildCard(markdown: codeOf(body), theme: BistreThemeData.warmSepia),
      );

      // Wrap toggle switches horizontal scroll to soft-wrapped body and updates button state.
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SingleChildScrollView &&
              w.scrollDirection == Axis.horizontal,
        ),
        findsOneWidget,
      );
      await tester.tap(iconButtonByLabel(L10nKey.chatCodeWrap));
      await tester.pump();
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SingleChildScrollView &&
              w.scrollDirection == Axis.horizontal,
        ),
        findsNothing,
      );
      final noWrapBtn = tester.widget<BistreIconButton>(
        iconButtonByLabel(L10nKey.chatCodeNoWrap),
      );
      expect(noWrapBtn.active, isTrue);
      final wrappedCode = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(ContextMenuRegion),
              matching: find.byType(RichText),
            ),
          )
          .where((r) => r.text.toPlainText().contains('fn alpha()'))
          .first;
      expect(wrappedCode.softWrap, isTrue);

      // Fold toggle collapses and expands the code body; startFolded prop change also applies.
      await tester.tap(iconButtonByLabel(L10nKey.chatCodeFold));
      await tester.pumpAndSettle();
      expect(iconButtonByLabel(L10nKey.chatCodeUnfold), findsOneWidget);
      expect(
        find.textContaining('fn alpha()', findRichText: true),
        findsNothing,
      );
      await tester.tap(iconButtonByLabel(L10nKey.chatCodeUnfold));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('fn alpha()', findRichText: true),
        findsOneWidget,
      );

      await tester.pumpWidget(
        buildCard(
          markdown: codeOf(body),
          theme: BistreThemeData.warmSepia,
          foldCodeBlocks: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(iconButtonByLabel(L10nKey.chatCodeUnfold), findsOneWidget);
      await tester.pumpWidget(
        buildCard(markdown: codeOf(body), theme: BistreThemeData.warmSepia),
      );
      await tester.pumpAndSettle();

      // Stream another line with cached shell, then Copy and Save must receive the latest text.
      body = '${body}fn delta() -> i32 { 4 }\n';
      await tester.pumpWidget(
        buildCard(markdown: codeOf(body), theme: BistreThemeData.warmSepia),
      );

      await tester.tap(iconButtonByLabel(L10nKey.chatCodeCopy));
      await tester.pump();
      expect(copiedCode, contains('fn delta()'));
      expect(iconButtonByLabel(L10nKey.chatActionCopied), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1500));
      expect(iconButtonByLabel(L10nKey.chatCodeCopy), findsOneWidget);

      await tester.tap(iconButtonByLabel(L10nKey.chatCodeSave));
      await tester.pump();
      expect(savedCode, contains('fn delta()'));
      expect(savedLang, 'rust');

      // Removing onSave hides the save button from the cached shell.
      await tester.pumpWidget(
        buildCard(
          markdown: codeOf(body),
          theme: BistreThemeData.warmSepia,
          includeSave: false,
        ),
      );
      expect(iconButtonByLabel(L10nKey.chatCodeSave), findsNothing);

      // Theme switch updates code surface background and border on the cached shell.
      await tester.pumpWidget(
        buildCard(markdown: codeOf(body), theme: BistreThemeData.warmDark),
      );
      final darkSurface = BistreSyntaxPalette.forId(
        BistreThemeData.warmDark.syntaxThemeId,
        isDark: true,
      ).background;
      final cardDecorated = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(ContextMenuRegion),
              matching: find.byType(DecoratedBox),
            ),
          )
          .first;
      final boxDec = cardDecorated.decoration as BoxDecoration;
      expect(boxDec.color, darkSurface);
      expect(
        (boxDec.border as Border?)?.top.color,
        BistreThemeData.warmDark.borderHairline,
      );

      // Locale switch updates header labels and button semantics on the cached shell.
      l10n.setLocale('ar');
      await tester.pumpWidget(
        buildCard(markdown: codeOf(body), theme: BistreThemeData.warmDark),
      );
      expect(iconButtonByLabel(L10nKey.chatCodeCopy), findsOneWidget);
      expect(iconButtonByLabel(L10nKey.chatCodeFold), findsOneWidget);
      expect(iconButtonByLabel(L10nKey.chatCodeNoWrap), findsOneWidget);
      expect(
        tester.widget<InkText>(find.byType(InkText)).data,
        l10n.t(L10nKey.chatCodeHeader, <String, Object?>{
          'language': 'rust',
          'count': 4,
        }),
      );
      l10n.setLocale('en');

      // SVG preview toggle mounts SafeSvgPreviewPainter and updates when SVG source streams.
      var svg =
          '<svg viewBox="0 0 100 100"><circle cx="20" cy="20" r="10" fill="#8B5014"/>';
      await tester.pumpWidget(
        buildCard(markdown: '```svg\n$svg', theme: BistreThemeData.warmSepia),
      );
      await tester.tap(find.text(l10n.t(L10nKey.chatSvgPreview)));
      await tester.pump();
      expect(find.text(l10n.t(L10nKey.chatSvgSource)), findsOneWidget);
      SafeSvgPreviewPainter findSvgPainter() {
        final paint = tester.widget<CustomPaint>(
          find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is SafeSvgPreviewPainter,
          ),
        );
        return paint.painter! as SafeSvgPreviewPainter;
      }

      expect(findSvgPainter().svgSource, contains('<circle'));

      svg = '$svg<rect x="40" y="40" width="20" height="20"/></svg>';
      await tester.pumpWidget(
        buildCard(markdown: '```svg\n$svg', theme: BistreThemeData.warmSepia),
      );
      expect(findSvgPainter().svgSource, contains('<rect'));

      await tester.tap(find.text(l10n.t(L10nKey.chatSvgSource)));
      await tester.pump();
      expect(find.text(l10n.t(L10nKey.chatSvgPreview)), findsOneWidget);
      expect(find.textContaining('<rect', findRichText: true), findsOneWidget);
    },
  );
}
