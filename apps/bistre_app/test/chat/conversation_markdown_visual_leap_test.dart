import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_table_card.dart';
import 'package:bistre_app/features/chat/markdown/math_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_preview.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_split_button.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

Widget _surfaceHarness({
  required Widget child,
  BistreThemeData? theme,
  String locale = 'en',
  double width = 760,
  double height = 960,
  double textScale = 1.0,
  bool disableAnimations = false,
}) {
  final resolved = theme ?? BistreThemeData.resolve(isDark: false);
  final l10n = loadShellCatalogs()..setLocale(locale);
  return WidgetsApp(
    color: resolved.bgCanvas,
    pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
      settings: settings,
      pageBuilder: (ctx, _, _) => builder(ctx),
    ),
    home: Directionality(
      textDirection: l10n.textDirection,
      child: MediaQuery(
        data: MediaQueryData(
          size: Size(width, height),
          textScaler: TextScaler.linear(textScale),
          disableAnimations: disableAnimations,
        ),
        child: BistreLocalizations(
          controller: l10n,
          child: BistreTheme(
            data: resolved,
            child: ColoredBox(
              color: resolved.bgCanvas,
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: SizedBox(
                  width: width,
                  height: height,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: child,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

ToolActivityEntry _approvalStep({
  required String id,
  required String toolName,
  required String riskTier,
  String summary = 'git reset --hard HEAD~1',
  String argumentsJson = '{"command":"git reset --hard HEAD~1"}',
}) => ToolActivityEntry(
  id: id,
  threadId: 'th-wave2x',
  runId: 'run-wave2x',
  toolName: toolName,
  summary: summary,
  argumentsJson: argumentsJson,
  status: 'awaiting_approval',
  riskTier: riskTier,
  allowlistPrefix: '$toolName:workspace',
);

bool _hasForegroundBorder(WidgetTester tester, Finder root, Color expected) {
  final boxes = tester.widgetList<DecoratedBox>(
    find.descendant(of: root, matching: find.byType(DecoratedBox)),
  );
  return boxes.any((box) {
    if (box.position != DecorationPosition.foreground) return false;
    final dec = box.decoration;
    if (dec is! BoxDecoration) return false;
    final border = dec.border;
    return border is Border && border.top.color == expected;
  });
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await LazyFontGate.math.ensureLoaded();
    await LazyFontGate.mono.ensureLoaded();
    await LazyFontGate.arabic.ensureLoaded();
  });

  testWidgets(
    'Archival plates unify foreground hairline borders, table zebra rows, and Math LaTeX header',
    (tester) async {
      const md =
          '## Archival Overview\n\n'
          '| Layer | Status |\n'
          '| --- | --- |\n'
          '| Parser | Ready |\n'
          '| Painter | Ready |\n'
          '| Drawer | Ready |\n\n'
          '\$\$\nE = mc^2\n\$\$\n';

      String? copiedLatex;
      for (final isDark in const [false, true]) {
        final theme = BistreThemeData.resolve(isDark: isDark);
        await tester.pumpWidget(
          _surfaceHarness(
            theme: theme,
            child: MarkdownFolioView(
              markdown: md,
              onCopyCode: (v) => copiedLatex = v,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final tableFinder = find.byType(MarkdownTableCard);
        final mathFinder = find.byKey(const Key('math_display_plate'));
        expect(tableFinder, findsOneWidget);
        expect(mathFinder, findsOneWidget);
        expect(
          _hasForegroundBorder(tester, tableFinder, theme.borderHairline),
          isTrue,
        );
        expect(
          _hasForegroundBorder(
            tester,
            find.byType(MathFolioView),
            theme.borderHairline,
          ),
          isTrue,
        );

        final table = tester.widget<Table>(find.byType(Table));
        expect(table.children.length, 4);
        final oddRowDec = table.children[2].decoration as BoxDecoration?;
        expect(oddRowDec?.color, isNotNull);

        final labelRect = tester.getRect(
          find.descendant(of: mathFinder, matching: find.text('LaTeX')),
        );
        final copyBtn = find.byKey(const Key('math_copy_latex'));
        final copyRect = tester.getRect(copyBtn);
        expect((labelRect.center.dy - copyRect.center.dy).abs(), lessThan(4.0));
      }

      await tester.tap(find.byKey(const Key('math_copy_latex')));
      await tester.pumpAndSettle();
      expect(copiedLatex, contains('E = mc^2'));
    },
  );

  testWidgets(
    'Math plate hover action honors disableAnimations 0ms and Markdown rhythm scales at 200% RTL',
    (tester) async {
      const md =
          '# Primary Heading\n\n'
          'Use `wal_checkpoint(TRUNCATE)` for durability.\n\n'
          '> [!NOTE]\n'
          '> Archival callout with restrained inner rail.\n\n'
          '\$\$\n\\int_0^1 x^2 \\, dx\n\$\$\n';

      final dark = BistreThemeData.resolve(isDark: true);
      await tester.pumpWidget(
        _surfaceHarness(
          theme: dark,
          locale: 'ar',
          width: 420,
          textScale: 2.0,
          disableAnimations: true,
          child: MarkdownFolioView(markdown: md, onCopyCode: (_) {}),
        ),
      );
      await tester.pumpAndSettle();

      final firstHeading = tester.getRect(find.text('Primary Heading'));
      final viewTop = tester.getRect(find.byType(MarkdownFolioView)).top;
      expect((firstHeading.top - viewTop).abs(), lessThan(2.0));

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await gesture.moveTo(
        tester.getCenter(find.byKey(const Key('math_copy_latex'))),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      final chipBg = dark.recessedSurfaceOn(
        dark.bgCanvas,
        lightDepth: 0.085,
        darkDepth: 0.44,
      );
      final chipInk = BistreAccentOption.readableInk(
        dark.inkPrimary,
        <Color>[chipBg],
        dark.inkPrimary,
        minRatio: 5.5,
      );
      expect(
        BistreAccentOption.apcaAbsLc(chipInk, chipBg),
        greaterThanOrEqualTo(60.0),
      );
    },
  );

  testWidgets(
    'ToolApproval risk tiers isolate red to destructive actions and align action buttons within 1.5dp',
    (tester) async {
      final destructive = _approvalStep(
        id: 'ap-red',
        toolName: 'shell',
        riskTier: 'tier2_destructive',
      );
      final workspace = _approvalStep(
        id: 'ap-amber',
        toolName: 'fs_edit',
        riskTier: 'tier1_workspace_write',
        summary: 'Edit lib/main.dart',
        argumentsJson: '{"path":"lib/main.dart"}',
      );
      final standard = _approvalStep(
        id: 'ap-brass',
        toolName: 'web_fetch',
        riskTier: 'tier1_standard',
        summary: 'Fetch docs',
        argumentsJson: '{"url":"https://example.com"}',
      );

      expect(
        classifyToolApprovalRisk(destructive),
        ToolApprovalRiskLevel.destructive,
      );
      expect(
        classifyToolApprovalRisk(workspace),
        ToolApprovalRiskLevel.workspaceWrite,
      );
      expect(
        classifyToolApprovalRisk(standard),
        ToolApprovalRiskLevel.standard,
      );

      for (final isDark in const [false, true]) {
        final theme = BistreThemeData.resolve(isDark: isDark);
        await tester.pumpWidget(
          _surfaceHarness(
            theme: theme,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                UnifiedThinkingToolDrawer(
                  steps: [ToolTimelineStep(entry: destructive)],
                  onCopyCode: (_) {},
                  onToolApproval: (_, _, {feedback, saveAllowlist = false}) {},
                  onStop: (_) {},
                ),
                const SizedBox(height: 16),
                UnifiedThinkingToolDrawer(
                  steps: [ToolTimelineStep(entry: workspace)],
                  onCopyCode: (_) {},
                  onToolApproval: (_, _, {feedback, saveAllowlist = false}) {},
                  onStop: (_) {},
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        final drawers = find.byType(UnifiedThinkingToolDrawer);
        expect(drawers, findsNWidgets(2));
        final strokeAlpha = theme.isDark ? 0.44 : 0.34;
        final errStroke = BistreHsv.blendOver(
          theme.statusErr.withValues(alpha: strokeAlpha),
          theme.borderHairline,
        );
        final warnStroke = BistreHsv.blendOver(
          theme.statusWarn.withValues(alpha: strokeAlpha),
          theme.borderHairline,
        );
        expect(_hasForegroundBorder(tester, drawers.first, errStroke), isTrue);
        expect(_hasForegroundBorder(tester, drawers.last, warnStroke), isTrue);
        expect(_hasForegroundBorder(tester, drawers.last, errStroke), isFalse);

        final splitRect = tester.getRect(
          find.descendant(
            of: drawers.first,
            matching: find.byType(ApproveSplitButton),
          ),
        );
        final firstSecondary = tester.getRect(
          find
              .descendant(
                of: drawers.first,
                matching: find.byType(EngravedButton),
              )
              .first,
        );
        expect(
          (splitRect.center.dy - firstSecondary.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
      }
    },
  );

  testWidgets(
    'ToolApproval controls stay overflow-free on phone 390dp and 200% Arabic RTL',
    (tester) async {
      final step = _approvalStep(
        id: 'ap-rtl',
        toolName: 'shell',
        riskTier: 'tier2_destructive',
      );
      await tester.pumpWidget(
        _surfaceHarness(
          theme: BistreThemeData.resolve(isDark: true),
          locale: 'ar',
          width: 390,
          height: 844,
          textScale: 2.0,
          child: UnifiedThinkingToolDrawer(
            steps: [ToolTimelineStep(entry: step)],
            onCopyCode: (_) {},
            onToolApproval: (_, _, {feedback, saveAllowlist = false}) {},
            onStop: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ApproveSplitButton), findsOneWidget);
      expect(find.byType(FolioDivider), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
}
