import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/code_chunk_controller.dart';
import 'package:bistre_app/features/chat/markdown/code_syntax_highlighter.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_stream_cache.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void registerStreamingPanelIdlePerfTests() {
  test('MarkdownStreamCache skips stream memos for static messages and releases rope memos', () {
    MarkdownStreamCache.clear();
    addTearDown(MarkdownStreamCache.clear);

    final staticDoc = MarkdownStreamCache.parseStreaming(
      '# Static heading\n\nCommitted paragraph with `code`.\n',
      isStreaming: false,
    );
    expect(staticDoc.blocks.length, 2);
    expect(MarkdownStreamCache.debugProseMemoCount, 0);
    expect(MarkdownStreamCache.debugOpenFenceMemoCount, 0);

    final acc = ChunkedTextAccumulator()..append('```rust\nlet x = 1;\n');
    final streamId = Object();
    final liveDoc = MarkdownStreamCache.parseRopeStreaming(
      streamId: streamId,
      version: 1,
      rope: acc.snapshot(),
    );
    expect(liveDoc.blocks.length, 1);
    expect(MarkdownStreamCache.debugRopeMemoCount, 1);

    MarkdownStreamCache.releaseStream(streamId);
    expect(MarkdownStreamCache.debugRopeMemoCount, 0);
  });

  test('CodeChunkController reuses tail spans on chunk completion without polluting global cache', () {
    clearSyntaxHighlightCaches();
    addTearDown(clearSyntaxHighlightCaches);
    const theme = BistreThemeData.warmSepia;
    final ctrl = CodeChunkController();
    final acc = ChunkedTextAccumulator();
    final lines = <String>[
      for (var i = 0; i < kCodeChunkLines; i++)
        '    let value_$i = compute_checkpoint($i, budget);\n',
    ];

    for (var i = 0; i < kCodeChunkLines - 1; i++) {
      acc.append(lines[i]);
      final rope = acc.snapshot();
      ctrl.syncFromRope(
        rope,
        0,
        rope.length,
        theme,
        false,
        language: 'rust',
        isOpen: true,
      );
    }
    expect(ctrl.completedChunks, isEmpty);
    expect(debugCodeSpanCacheEntries, 0);

    final eighthLine = lines.last;
    acc.append(eighthLine);
    final finalRope = acc.snapshot();
    ctrl.syncFromRope(
      finalRope,
      0,
      finalRope.length,
      theme,
      false,
      language: 'rust',
      isOpen: true,
    );
    expect(ctrl.completedChunks.length, 1);
    expect(debugCodeSpanCacheEntries, 0);
    expect(debugLastHighlightWorkSteps, lessThan(eighthLine.length * 3));

    final rich = ctrl.completedChunks.single as CodeChunkRichText;
    final expected = lines.join();
    expect(rich.span.toPlainText(), expected.substring(0, expected.length - 1));
  });

  test('StoreMask.panel isolates studio and settings transitions from feed, composer, sidebar, and workspace', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.bootstrap('memory');
    await Future<void>.delayed(Duration.zero);

    var feedHits = 0;
    var composerHits = 0;
    var sidebarHits = 0;
    var workspaceHits = 0;
    var panesHits = 0;
    var modalHits = 0;
    var headerHits = 0;

    ctrl.stores.feed.addListener(() => feedHits++);
    ctrl.stores.composer.addListener(() => composerHits++);
    ctrl.stores.sidebar.addListener(() => sidebarHits++);
    ctrl.stores.workspace.addListener(() => workspaceHits++);
    ctrl.stores.panes.addListener(() => panesHits++);
    ctrl.stores.modal.addListener(() => modalHits++);
    ctrl.stores.header.addListener(() => headerHits++);

    ctrl.toggleStudioPane();
    await Future<void>.delayed(Duration.zero);
    ctrl.toggleStudioPane();
    ctrl.openSettings(SettingsTab.providers);
    ctrl.setSettingsTab(SettingsTab.appearance);
    ctrl.closeSettings();
    await Future<void>.delayed(Duration.zero);

    expect(feedHits, 0);
    expect(composerHits, 0);
    expect(sidebarHits, 0);
    expect(workspaceHits, 0);
    expect(panesHits, greaterThanOrEqualTo(5));
    expect(modalHits, greaterThanOrEqualTo(5));
    expect(headerHits, greaterThanOrEqualTo(5));
  });

  testWidgets(
    'idle HoverHint, PressFeedback, EaseDecoration, and CodeChunkRichText omit eager wrappers',
    (tester) async {
      const theme = BistreThemeData.warmSepia;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: theme,
            child: Overlay(
              initialEntries: [
                OverlayEntry(
                  builder: (_) => SelectableRegion(
                    selectionControls: emptyTextSelectionControls,
                    child: const Column(
                      children: [
                        HoverHint(
                          message: 'Copy code',
                          child: PressFeedback(
                            child: EaseDecoration(
                              decoration: BoxDecoration(
                                color: Color(0xFFFFFFFF),
                              ),
                              child: SizedBox(width: 24, height: 24),
                            ),
                          ),
                        ),
                        CodeChunkRichText(
                          span: TextSpan(text: 'let x = 1;'),
                          softWrap: false,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final hintScope = find.byType(HoverHint);
      expect(
        find.descendant(of: hintScope, matching: find.byType(OverlayPortal)),
        findsNothing,
      );
      expect(
        find.descendant(
          of: hintScope,
          matching: find.byType(CompositedTransformTarget),
        ),
        findsNothing,
      );
      expect(
        find.descendant(of: hintScope, matching: find.byType(AnimatedBuilder)),
        findsNothing,
      );
      expect(find.text('let x = 1;'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(CodeChunkRichText),
          matching: find.byType(Text),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(CodeChunkRichText),
          matching: find.byType(SelectionContainer),
        ),
        findsNothing,
      );
      final rich = tester.widget<RichText>(
        find.descendant(
          of: find.byType(CodeChunkRichText),
          matching: find.byType(RichText),
        ),
      );
      expect(rich.selectionRegistrar, isNotNull);
      expect(rich.selectionColor, isNotNull);
    },
  );
}
