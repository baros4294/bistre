import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_helpers.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

Widget _host(BistreLocalizationController l10n, Widget child) => Directionality(
  textDirection: TextDirection.ltr,
  child: BistreLocalizations(
    controller: l10n,
    child: BistreTheme(
      data: BistreThemeData.warmSepia,
      child: MediaQuery(
        data: const MediaQueryData(size: Size(900, 700)),
        child: child,
      ),
    ),
  ),
);

void main() {
  final l10n = loadShellCatalogs();

  group('activity timeline helpers (ADR-0022)', () {
    test('consequenceHeaderLabel ranks edit > run > tool > explore', () {
      const readStep = ToolTimelineStep(
        entry: ToolActivityEntry(
          id: 'r1',
          toolName: 'read',
          summary: 'read a.rs',
          status: 'completed',
          argumentsJson: '{"path":"crates/core/src/tools.rs"}',
        ),
      );
      const runStep = ToolTimelineStep(
        entry: ToolActivityEntry(
          id: 's1',
          toolName: 'shell',
          summary: 'shell cargo test',
          status: 'completed',
          argumentsJson: '{"command":"cargo test"}',
        ),
      );
      const editStep = ToolTimelineStep(
        entry: ToolActivityEntry(
          id: 'e1',
          toolName: 'edit',
          summary: 'edit tools.rs',
          status: 'completed',
          argumentsJson: '{"path":"crates/core/src/tools.rs"}',
        ),
      );

      final editLead = consequenceHeaderLabel(
        steps: const <TurnTimelineStep>[readStep, runStep, editStep],
        totalDurationMs: 2400,
        isStreaming: false,
        l10n: l10n,
      );
      expect(editLead, contains('Edited tools.rs'));
      expect(editLead, contains('1 command'));
      expect(editLead, contains('1 read'));

      final runLead = consequenceHeaderLabel(
        steps: const <TurnTimelineStep>[readStep, runStep],
        totalDurationMs: 1200,
        isStreaming: false,
        l10n: l10n,
      );
      expect(runLead, contains('Ran cargo test'));
      expect(runLead, contains('1 read'));

      final exploreLead = consequenceHeaderLabel(
        steps: const <TurnTimelineStep>[readStep],
        totalDurationMs: 300,
        isStreaming: false,
        l10n: l10n,
      );
      expect(exploreLead, 'Read tools.rs');
    });

    test('humanToolName never leaks raw snake_case identifiers', () {
      expect(humanToolName('web_search', l10n), 'Search web');
      expect(humanToolName('web_fetch', l10n), 'Fetch web');
      expect(
        humanToolName(
          'skill_load',
          l10n,
          args: const <String, Object?>{'name': 'rust-audit'},
        ),
        'Loaded rust-audit skill',
      );
      expect(humanToolName('mcp__github__create_issue', l10n), 'Create issue');
      expect(mcpServerNamespace('mcp__github__create_issue'), 'github');
    });

    test('synthesizePendingEditDiff builds unified diff from args', () {
      final diff = synthesizePendingEditDiff('edit', const <String, Object?>{
        'path': 'lib/main.dart',
        'old_string': 'oldLine()',
        'new_string': 'newLine()',
      });
      expect(diff, isNotNull);
      expect(diff, contains('--- lib/main.dart'));
      expect(diff, contains('-oldLine()'));
      expect(diff, contains('+newLine()'));
    });

    test('parseWebSearchResults extracts clickable title, host, and url', () {
      const sample = '''
1. [Flutter Docs](https://docs.flutter.dev/ui)
2. [Rust Book](https://doc.rust-lang.org/book/)
''';
      final hits = parseWebSearchResults(sample);
      expect(hits.length, 2);
      expect(hits[0].title, 'Flutter Docs');
      expect(hits[0].host, 'docs.flutter.dev');
      expect(hits[0].url, 'https://docs.flutter.dev/ui');
    });
  });

  testWidgets(
    'UnifiedThinkingToolDrawer shows live diff on awaiting_approval edit, clickable web search dropdown, and ToolResultImages',
    (tester) async {
      String? openedUrl;
      EngineNodeAttachment? openedImg;

      final steps = <TurnTimelineStep>[
        const ThoughtTimelineStep(
          id: 'th-1',
          index: 1,
          text: 'Inspecting files and searching docs.',
          durationMs: 2100,
        ),
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'ws-1',
            toolName: 'web_search',
            summary: 'web_search flutter',
            status: 'completed',
            argumentsJson: '{"query":"flutter widgets"}',
            outputText:
                '[Flutter Widgets](https://docs.flutter.dev/ui/widgets)\n'
                '[Dart Guide](https://dart.dev/language)',
          ),
        ),
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'rd-img',
            toolName: 'read',
            summary: 'read diagram.png',
            status: 'completed',
            argumentsJson: '{"path":"docs/diagram.png"}',
            attachments: <EngineNodeAttachment>[
              EngineNodeAttachment(
                name: 'diagram.png',
                mimeType: 'image/png',
                blobRelPath: 'blobs/diagram.png',
                sizeBytes: 128,
              ),
            ],
          ),
        ),
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'ed-1',
            toolName: 'edit',
            summary: 'edit lib/app.dart',
            status: 'awaiting_approval',
            argumentsJson: '{"path":"lib/app.dart","old_string":"oldVal","new_string":"newVal"}',
          ),
        ),
      ];

      await tester.pumpWidget(
        _host(
          l10n,
          SingleChildScrollView(
            child: UnifiedThinkingToolDrawer(
              steps: steps,
              totalDurationMs: 3200,
              onCopyCode: (_) {},
              onApproveOnce: (_) {},
              onOpenLink: (u) => openedUrl = u,
              onOpenAttachment: (a) => openedImg = a,
              attachmentPathResolver: (a) => '/nonexistent/${a.blobRelPath}',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Auto-opened because of awaiting_approval; no Thought #1 numbering.
      expect(find.textContaining('Thought #1'), findsNothing);
      expect(find.textContaining('web_search'), findsNothing);
      expect(find.text('Search web'), findsOneWidget);
      // Pending edit shows synthesized diff lines, not raw JSON.
      expect(find.text('-oldVal'), findsOneWidget);
      expect(find.text('+newVal'), findsOneWidget);
      expect(find.text(l10n.t(L10nKey.toolApproveOnce)), findsOneWidget);

      // Expand Search web dropdown and click a result URL.
      await tester.tap(find.text('Search web'));
      await tester.pumpAndSettle();
      expect(find.text('Flutter Widgets'), findsOneWidget);
      await tester.tap(find.text('Flutter Widgets'));
      expect(openedUrl, 'https://docs.flutter.dev/ui/widgets');

      // ToolResultImages renders clickable thumbnail for workspace image read.
      expect(find.byType(ToolResultImages), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('diagram.png'));
      expect(openedImg?.name, 'diagram.png');
    },
  );

  test(
    'BistreThemeData.codeCardSurface harmonizes dark surface by default',
    () {
      final darkDefault = BistreThemeData.resolve(isDark: true);
      expect(darkDefault.syntaxThemeId, isEmpty);
      expect(
        darkDefault.codeCardSurface,
        isNot(BistreSyntaxPalette.espressoAmber.background),
      );
    },
  );
}
