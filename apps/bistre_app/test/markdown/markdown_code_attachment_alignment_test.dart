import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_attachments_tray.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/markdown/code_block_controller.dart';
import 'package:bistre_app/features/chat/markdown/code_block_header_layout.dart';
import 'package:bistre_app/features/chat/markdown/code_block_surface.dart';
import 'package:bistre_app/features/chat/markdown/diagram_lightbox_overlay.dart';
import 'package:bistre_app/features/chat/markdown/markdown_container_blocks.dart';
import 'package:bistre_app/features/chat/markdown/markdown_table_card.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_helpers.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import '../support/shell_harness.dart' show configureTestView;

DisplayTableCell _cell(String text) => DisplayTableCell(
  runs: <DisplayRun>[DisplayRun(kind: DisplayRunKind.text, text: text)],
  plain: text,
);

Widget _wrapHost({
  required Widget child,
  required BistreLocalizationController l10n,
  BistreThemeData? theme,
  Size size = const Size(1280, 720),
  double textScale = 1.0,
  TextDirection direction = TextDirection.ltr,
}) {
  final resolved = theme ?? BistreThemeData.warmSepia;
  return MediaQuery(
    data: MediaQueryData(size: size, textScaler: TextScaler.linear(textScale)),
    child: Directionality(
      textDirection: direction,
      child: BistreLocalizations(
        controller: l10n,
        child: BistreTheme(
          data: resolved,
          child: Align(
            alignment: Alignment.topCenter,
            child: Padding(padding: const EdgeInsets.all(16), child: child),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'alignment: CodeBlockSurface header actions stay centered at 200% and flush in LTR/RTL',
    (tester) async {
      final l10n = loadDiskCatalogs();
      for (final dir in const <TextDirection>[
        TextDirection.ltr,
        TextDirection.rtl,
      ]) {
        configureTestView(tester, const Size(1280, 720), textScale: 2.0);
        await tester.pumpWidget(
          _wrapHost(
            l10n: l10n,
            textScale: 2.0,
            direction: dir,
            child: SizedBox(
              width: 560,
              child: CodeBlockSurface(
                language: 'rust',
                code: 'fn main() {\n    println!("ok");\n}',
                onCopy: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final surfaceRect = tester.getRect(find.byType(CodeBlockSurface));
        final copyRect = tester.getRect(find.bySemanticsLabel('Copy code'));
        final foldRect = tester.getRect(find.bySemanticsLabel('Fold code'));

        // Copy and Fold buttons share the exact vertical center.
        expect((copyRect.center.dy - foldRect.center.dy).abs(), lessThan(1.5));

        // Semantics overlay matches CodeSurfaceChromeState.measureHeaderHeight center.
        final ctx = tester.element(find.byType(CodeBlockSurface));
        final expectedH = CodeSurfaceChromeState.measureHeaderHeight(
          CodeSurfaceEnv.of(ctx),
        );
        final expectedCenterY = surfaceRect.top + expectedH / 2.0;
        expect((copyRect.center.dy - expectedCenterY).abs(), lessThan(1.5));

        // Copy button is flush with trailing edge (within padEnd + 2 dp).
        if (dir == TextDirection.ltr) {
          expect(surfaceRect.right - copyRect.right, lessThanOrEqualTo(12.0));
        } else {
          expect(copyRect.left - surfaceRect.left, lessThanOrEqualTo(12.0));
        }
        expect(tester.takeException(), isNull);
      }
      await tester.pump();
    },
  );

  testWidgets(
    'alignment: MermaidCanvasView and DiagramLightboxOverlay keep flush headers and compact bottom zoom bar',
    (tester) async {
      final l10n = loadDiskCatalogs();
      configureTestView(tester, const Size(1280, 720));
      await tester.pumpWidget(
        _wrapHost(
          l10n: l10n,
          child: SizedBox(
            width: 640,
            child: MermaidCanvasView(
              source: 'flowchart LR\n  A[UI] --> B[Core]\n  B --> C[DB]',
              onCopySource: (_) {},
              reduceMotionOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Header actions are rest-visible with no RestAccessibleActions void.
      expect(find.byType(RestAccessibleActions), findsNothing);
      final cardRect = tester.getRect(find.byType(MermaidCanvasView));
      final copyRect = tester.getRect(
        find.byKey(const Key('diagram_copy_source')),
      );
      expect(cardRect.right - copyRect.right, lessThanOrEqualTo(18.0));

      // Compact 320 dp @ 200% DiagramLightboxOverlay puts zoom bar below canvas.
      configureTestView(tester, const Size(320, 640), textScale: 2.0);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2.0),
          ),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: BistreLocalizations(
              controller: l10n,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: DiagramLightboxOverlay(
                  title: 'Flowchart Architecture',
                  icon: BistreUiIcon.diagram,
                  canvasBg: BistreThemeData.warmSepia.bgCanvas,
                  copySource: 'flowchart LR\n  A --> B',
                  onCopySource: (_) {},
                  onClose: () {},
                  canvasBuilder: (_, _) =>
                      const SizedBox(width: 240, height: 120),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final titleRect = tester.getRect(find.text('Flowchart Architecture'));
      final zoomInRect = tester.getRect(
        find.byKey(const Key('diagram_lightbox_zoom_in')),
      );
      expect(zoomInRect.top, greaterThan(titleRect.bottom));
      expect(titleRect.width, greaterThan(80.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'alignment: MarkdownTableCard, ordered list 12+, and details disclosure hold at 320 dp @ 200% and RTL',
    (tester) async {
      final l10n = loadDiskCatalogs();
      configureTestView(tester, const Size(320, 640), textScale: 2.0);
      final tableBlock = TableDisplayBlock(
        id: 'tbl-align',
        header: <DisplayTableCell>[_cell('Mode'), _cell('Latency')],
        alignments: const <TextAlign>[TextAlign.start, TextAlign.end],
        rows: <List<DisplayTableCell>>[
          <DisplayTableCell>[_cell('PASSIVE'), _cell('1.4 ms')],
          <DisplayTableCell>[_cell('TRUNCATE'), _cell('9.1 ms')],
        ],
        csv: 'Mode,Latency\nPASSIVE,1.4 ms\nTRUNCATE,9.1 ms',
        markdown: '| Mode | Latency |\n|---|---:|\n| PASSIVE | 1.4 ms |',
      );
      final listItems = List<DisplayListItem>.generate(
        12,
        (i) => DisplayListItem(
          blocks: <DisplayBlock>[
            ParagraphDisplayBlock(
              id: 'p-$i',
              runs: <DisplayRun>[
                DisplayRun(kind: DisplayRunKind.text, text: 'Item ${i + 1}'),
              ],
              plain: 'Item ${i + 1}',
            ),
          ],
        ),
      );
      await tester.pumpWidget(
        _wrapHost(
          l10n: l10n,
          theme: BistreThemeData.warmDark,
          size: const Size(320, 640),
          textScale: 2.0,
          direction: TextDirection.rtl,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                MarkdownTableCard(
                  block: tableBlock,
                  renderMath: false,
                  onCopyCode: (_) {},
                  onOpenLink: (_) {},
                ),
                Builder(
                  builder: (ctx) => buildMarkdownList(
                    ctx,
                    BistreTheme.of(ctx),
                    BistreLocalizations.maybeOf(ctx),
                    ordered: true,
                    start: 1,
                    items: listItems,
                    baseStyle: const TextStyle(fontSize: 14),
                    gap: 6,
                    blockBuilder: (_, _, _, _, _, {required gap}) =>
                        const Text('Row'),
                  ),
                ),
                MarkdownDetailsBlock(
                  summary: 'Details summary',
                  baseStyle: const TextStyle(fontSize: 14),
                  bodyBuilder: (_) => const Text('Body'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final csvRect = tester.getRect(find.bySemanticsLabel('Copy CSV'));
      final mdRect = tester.getRect(find.bySemanticsLabel('Copy Markdown'));
      expect((csvRect.center.dy - mdRect.center.dy).abs(), lessThan(1.5));
      expect(find.byType(VSyncDisclosureChevron), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'alignment: ComposerAttachmentsTray chevron and rows stay flush on desktop and mobile',
    (tester) async {
      final (ctrl, gw, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      for (var i = 1; i <= 4; i++) {
        ctrl.attachmentController.addAttachment(
          ComposerAttachment(
            id: 'att-$i',
            name: 'crates/bistre-core/src/file_$i.rs',
            mimeType: 'text/x-rust',
            sizeBytes: 2048 * i,
            path: '',
          ),
        );
      }

      configureTestView(tester, const Size(1280, 720));
      await tester.pumpWidget(
        _wrapHost(
          l10n: l10n,
          child: SizedBox(
            width: 680,
            child: ComposerAttachmentsTray(controller: ctrl),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final trayRect = tester.getRect(find.byType(ComposerAttachmentsTray));
      final chevronRect = tester.getRect(find.byType(VSyncDisclosureChevron));
      // Disclosure chevron must be flush with the trailing edge (never floating mid-bar).
      expect(trayRect.right - chevronRect.right, lessThanOrEqualTo(18.0));

      // No RestAccessibleActions invisible trailing void on desktop rows.
      expect(find.byType(RestAccessibleActions), findsNothing);
      final inspectRect = tester.getRect(
        find.byKey(const ValueKey<String>('composer_att_inspect_att-1')),
      );
      final removeRect = tester.getRect(find.bySemanticsLabel('Remove').first);
      expect(
        (inspectRect.center.dy - removeRect.center.dy).abs(),
        lessThan(1.5),
      );
      expect(trayRect.right - removeRect.right, lessThanOrEqualTo(18.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'alignment: SentAttachmentCard and buildChatFileRow keep trailing controls flush at rest',
    (tester) async {
      final l10n = loadDiskCatalogs();
      configureTestView(tester, const Size(1280, 720));
      await tester.pumpWidget(
        _wrapHost(
          l10n: l10n,
          child: SizedBox(
            width: 600,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SentAttachmentCard(
                  name: 'crates/bistre-storage/src/wal.rs',
                  mimeType: 'text/x-rust',
                  sizeBytes: 4280,
                  onOpen: () {},
                  reduceMotionOverride: true,
                ),
                Builder(
                  builder: (ctx) => buildChatFileRow(
                    BistreTheme.of(ctx),
                    l10n,
                    const EngineChatFile(
                      nodeId: 'n-1',
                      name: 'migration_v18.sql',
                      mimeType: 'text/plain',
                      sizeBytes: 2048,
                      blobRelPath: '',
                      fromUser: true,
                      createdAtMs: 1700000000000,
                    ),
                    onOpen: () {},
                    onShowInChat: () {},
                    reduceMotionOverride: true,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(RestAccessibleActions), findsNothing);
      final fileOpenRect = tester.getRect(
        find.bySemanticsLabel('Open migration_v18.sql'),
      );
      final showInChatRect = tester.getRect(
        find.bySemanticsLabel('Show in chat'),
      );
      expect(
        (fileOpenRect.center.dy - showInChatRect.center.dy).abs(),
        lessThan(1.5),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
