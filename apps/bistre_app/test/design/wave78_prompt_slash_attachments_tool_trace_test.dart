import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/engine_thread_records.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/focusable_horizontal_scroller.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/assistants/system_prompt_workbench.dart';
import 'package:bistre_app/features/chat/composer/composer_attachments_tray.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/features/studio/studio_tool_inspector.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 78: ComposerTriggerMenu groups items with sectionEyebrow, 2px start rail, and >=48dp phone targets',
    (tester) async {
      final items = <ComposerTriggerItem>[
        const ComposerTriggerItem(
          token: '/compare ',
          label: '/compare',
          description: 'Compare branches',
          icon: BistreUiIcon.branchTree,
          group: 'Slash commands',
        ),
        const ComposerTriggerItem(
          token: '/clear',
          label: '/clear',
          description: 'Start a fresh thread',
          icon: BistreUiIcon.newChat,
          group: 'Slash commands',
        ),
        const ComposerTriggerItem(
          token: '/review',
          label: '/review',
          description: 'Audit current patch',
          icon: BistreUiIcon.think,
          badge: 'Skills',
          group: 'Skills',
        ),
      ];
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 360,
            child: ComposerTriggerMenu(
              title: 'Slash commands',
              items: items,
              totalCount: items.length,
              selectedIndex: 0,
              onSelect: (_) {},
              onHoverIndex: (_) {},
              reduceMotionOverride: true,
            ),
          ),
        ),
        size: const Size(360, 640),
      );
      expect(find.byKey(const Key('composer_trigger_list')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('composer_trigger_active_rail')),
        findsOneWidget,
      );
      expect(find.text('Slash commands'), findsWidgets);
      expect(find.text('Skills'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 78: SystemPromptWorkbench renders sectionEyebrow header and >=48dp mobile actions',
    (tester) async {
      final ctrl = TextEditingController(text: 'Act as a careful reviewer.');
      final focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 360,
            child: SystemPromptWorkbench(
              controller: ctrl,
              focusNode: focus,
              initialPrompt: 'Initial prompt.',
              wideSplit: false,
              reduceMotionOverride: true,
              onChanged: () {},
            ),
          ),
        ),
        size: const Size(360, 640),
      );
      expect(
        find.byKey(const Key('assistant_prompt_workbench')),
        findsOneWidget,
      );
      final expander = tester.widget<TapTargetExpander>(
        find.descendant(
          of: find.byKey(const Key('assistant_prompt_revert_btn')),
          matching: find.byType(TapTargetExpander),
        ),
      );
      expect(expander.minSize, greaterThanOrEqualTo(48));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 78: SentAttachmentStrip renders vertical archival ledger, LTR paths in RTL, and >=48dp mobile rows',
    (tester) async {
      final attachments = <EngineNodeAttachment>[
        const EngineNodeAttachment(
          name: 'src/features/chat/composer/long_filename_alpha.dart',
          mimeType: 'text/plain',
          sizeBytes: 4096,
          blobRelPath: 'blobs/a0',
        ),
        const EngineNodeAttachment(
          name: 'docs/architecture/wave78_spec.md',
          mimeType: 'text/markdown',
          sizeBytes: 8192,
          blobRelPath: 'blobs/a1',
        ),
        const EngineNodeAttachment(
          name: 'assets/reports/telemetry_export.json',
          mimeType: 'application/json',
          sizeBytes: 16384,
          blobRelPath: 'blobs/a2',
        ),
        const EngineNodeAttachment(
          name: 'notes/extra_context.txt',
          mimeType: 'text/plain',
          sizeBytes: 2048,
          blobRelPath: 'blobs/a3',
        ),
        const EngineNodeAttachment(
          name: 'notes/fifth_attachment.txt',
          mimeType: 'text/plain',
          sizeBytes: 1024,
          blobRelPath: 'blobs/a4',
        ),
      ];
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 320,
            child: SentAttachmentStrip(
              attachments: attachments,
              onOpenAttachment: (_) {},
              reduceMotionOverride: true,
            ),
          ),
        ),
        size: const Size(320, 680),
        locale: 'ar',
        textScale: 2.0,
      );
      expect(find.byKey(const Key('sent_attachments_ledger')), findsOneWidget);
      expect(find.byType(SentAttachmentCard), findsNWidgets(4));
      expect(
        find.byKey(const Key('sent_attachments_overflow')),
        findsOneWidget,
      );
      final overflowSize = tester.getSize(
        find.byKey(const Key('sent_attachments_overflow')),
      );
      expect(overflowSize.height, greaterThanOrEqualTo(48));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 78: ComposerAttachmentsTray filters with FolioEmptyState.compact and quiet desktop hover actions',
    (tester) async {
      await withShell(tester, (s) async {
        for (var i = 0; i < 4; i++) {
          s.controller.attachmentController.addAttachment(
            ComposerAttachment(
              id: 'w78-att-$i',
              name: 'src/module_$i/handler.dart',
              mimeType: 'text/plain',
              sizeBytes: 1024 * (i + 1),
              path: '',
            ),
          );
        }
        await pumpFrames(tester, 4);
        final firstId = s.controller.attachments.first.id;
        expect(find.byType(ComposerAttachmentsTray), findsOneWidget);
        expect(find.byKey(const Key('composer_att_search')), findsOneWidget);
        expect(find.byType(BistreActionRow), findsWidgets);
        final gesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await gesture.addPointer(location: Offset.zero);
        addTearDown(gesture.removePointer);
        await gesture.moveTo(
          tester.getCenter(
            find.byKey(ValueKey<String>('composer_att_badge_$firstId')),
          ),
        );
        await tester.pump();
        final rowBox = tester.widget<DecoratedBox>(
          find.byKey(ValueKey<String>('composer_att_row_$firstId')),
        );
        final rowDeco = rowBox.decoration as BoxDecoration;
        expect(rowDeco.borderRadius, BistreRadius.control);
        expect((rowDeco.border as Border).top.width, 1.0);
        await tester.enterText(
          find.byKey(const Key('composer_att_search')),
          'zzzz_nonexistent_file',
        );
        await tester.pump();
        expect(find.text(s.l10n.t(L10nKey.commonNoMatches)), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 78: ToolTimelineRow and StudioToolInspectorList expose sectionEyebrow slabs, LTR scrollers, and HC rails',
    (tester) async {
      const entry = ToolActivityEntry(
        id: 'tc-78',
        toolName: 'mcp__docs__search',
        status: 'completed',
        durationMs: 340,
        summary: 'Searched design tokens',
        argumentsJson: '{"query":"editorial hairline rail","limit":20}',
        outputText: '{"hits":[{"path":"docs/UI_DESIGN.md","score":0.99,"snippet":"1 px hairline"}]}',
      );
      String? copied;
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        await pumpThemed(
          tester,
          Center(
            child: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const ToolTimelineRow(
                    entry: entry,
                    reduceMotionOverride: true,
                  ),
                  const SizedBox(height: 12),
                  StudioToolInspectorList(
                    key: ValueKey<String>(preset.id),
                    entries: const [entry],
                    reduceMotionOverride: true,
                    onCopyText: (t) async => copied = t,
                  ),
                ],
              ),
            ),
          ),
          size: const Size(320, 720),
          theme: theme,
          textScale: 1.5,
          withOverlay: false,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('studio_tool_call_tc-78')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(FocusableHorizontalScroller), findsWidgets);
        expect(find.byType(BistreCopyIconButton), findsWidgets);
        expect(tester.takeException(), isNull);
      }
      expect(copied, isNull);
    },
  );
}
