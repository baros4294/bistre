import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_model_pill.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/overlays/attachment_lightbox_viewer.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/shell_harness.dart' show configureTestView;
import 'support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedCenterY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final centers = rects.map(_centerY).toList();
  final minY = centers.reduce((a, b) => a < b ? a : b);
  final maxY = centers.reduce((a, b) => a > b ? a : b);
  expect(
    maxY - minY,
    lessThanOrEqualTo(tolerance),
    reason: 'Expected vertical center delta <= $tolerance dp, got $centers',
  );
}

const String _sampleUnifiedDiff = '''
--- a/lib/features/chat/composer/folio_composer.dart
+++ b/lib/features/chat/composer/folio_composer.dart
@@ -1,4 +1,5 @@
 import 'dart:async';
-import 'package:flutter/widgets.dart';
+import 'package:flutter/services.dart';
+import 'package:flutter/widgets.dart';
 // end
''';

List<ComposerAttachment> _sampleAttachments() => const <ComposerAttachment>[
  ComposerAttachment(
    id: 'att-1',
    name: 'migration_notes.sql',
    mimeType: 'text/plain',
    path: '',
    sizeBytes: 2048,
    inlineReference: 'SELECT count(*) FROM passages;',
  ),
  ComposerAttachment(
    id: 'att-2',
    name: 'schema_overview.txt',
    mimeType: 'text/plain',
    path: '',
    sizeBytes: 1024,
    inlineReference: 'WAL mode enabled.',
  ),
];

EngineNode _sampleAssistantNode() => const EngineNode(
  id: 'n-assistant-1',
  threadId: 't-1',
  parentId: 'n-user-1',
  role: 'assistant',
  content: 'Verified the decomposed conversation surface layout.',
  createdAtMs: 1735689600000,
  providerMetaJson: '{"input_tokens":420,"output_tokens":128,"cost_micros":320,"cost_known":true,"model_id":"gpt-4.1","provider_name":"OpenAI"}',
);

Widget _buildSamplePassage({required bool disableAnimations}) =>
    SingleChildScrollView(
      child: PassageItem(
        node: _sampleAssistantNode(),
        assistantName: 'Bistre',
        activeProvider: null,
        showTokenMetrics: true,
        branchInfo: const BranchSlotInfo(
          parentKey: 'n-user-1',
          index: 1,
          total: 3,
        ),
        showBottomDivider: true,
        reduceMotionOverride: disableAnimations,
        showActionsAtRest: true,
        onOpenAttachment: (_) {},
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
    );

int _countProdSloc(File file) {
  var prod = 0;
  var inBlock = false;
  for (final line in file.readAsLinesSync()) {
    final s = line.trim();
    if (inBlock) {
      if (s.contains('*/')) inBlock = false;
      continue;
    }
    if (s.isEmpty || s.startsWith('//')) continue;
    if (s.startsWith('/*')) {
      if (!s.contains('*/')) inBlock = true;
      continue;
    }
    prod++;
  }
  return prod;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'Desktop 1280x800: composer toolbar, passage action bar, diff header, and lightbox align within 1.5 dp',
    (tester) async {
      resetGalleryView(tester);
      configureTestView(tester, const Size(1280, 800));
      tester.view.devicePixelRatio = 1.0;

      final (ctrl, _, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );
      addTearDown(ctrl.dispose);
      l10n.setLocale('en');
      await tester.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await tester.pumpAndSettle();

      _expectAlignedCenterY([
        tester.getRect(find.byType(ComposerAddControl).first),
        tester.getRect(find.byType(ComposerModelPill).first),
        tester.getRect(find.byType(ContextGaugeRing).first),
        tester.getRect(find.byType(ComposerCircleAction).first),
      ]);

      await pumpFresh(
        tester,
        _buildSamplePassage(disableAnimations: false),
        size: const Size(1280, 800),
        settle: true,
      );
      final actionBtns = find.descendant(
        of: find.byType(PassageItem),
        matching: find.byType(BistreIconButton),
      );
      expect(actionBtns.evaluate().length, greaterThanOrEqualTo(3));
      _expectAlignedCenterY([
        for (var i = 0; i < actionBtns.evaluate().length; i++)
          tester.getRect(actionBtns.at(i)),
      ]);

      await pumpFresh(
        tester,
        const SizedBox(
          width: 840,
          child: ToolDiffViewer(
            diffText: _sampleUnifiedDiff,
            callId: 'align-diff',
            horizontalScroll: true,
          ),
        ),
        size: const Size(1280, 800),
        settle: true,
      );
      expect(find.byType(IntrinsicWidth), findsNothing);
      expect(find.byType(IntrinsicHeight), findsNothing);
      _expectAlignedCenterY([
        tester.getRect(
          find.byKey(const ValueKey<String>('tool_diff_copy_button')),
        ),
        tester.getRect(
          find.byKey(const ValueKey<String>('tool_diff_mode_toggle')),
        ),
      ]);

      final items = _sampleAttachments();
      await pumpFresh(
        tester,
        AttachmentViewerModal(
          attachment: items.first,
          attachments: items,
          reduceMotionOverride: false,
          onClose: () {},
          onSaveCopy: () {},
        ),
        size: const Size(1280, 800),
        settle: true,
      );
      _expectAlignedCenterY([
        tester.getRect(find.byKey(const Key('lightbox_copy_text'))),
        tester.getRect(find.byKey(const Key('lightbox_index_toggle'))),
      ]);
      _expectAlignedCenterY([
        tester.getRect(find.byKey(const Key('lightbox_prev_item'))),
        tester.getRect(find.byKey(const Key('lightbox_next_item'))),
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Mobile 390x844, 200% text scale, RTL, and disableAnimations settle cleanly without overflow',
    (tester) async {
      resetGalleryView(tester);
      await pumpFresh(
        tester,
        _buildSamplePassage(disableAnimations: true),
        size: const Size(390, 844),
        textScale: 2.0,
        locale: 'ar',
      );
      expect(tester.takeException(), isNull);

      final items = _sampleAttachments();
      await pumpFresh(
        tester,
        AttachmentViewerModal(
          attachment: items.first,
          attachments: items,
          reduceMotionOverride: true,
          onClose: () {},
        ),
        size: const Size(390, 844),
        textScale: 2.0,
        locale: 'ar',
      );
      await tester.tap(find.byKey(const Key('lightbox_index_toggle')));
      await tester.pump();
      expect(
        find.byKey(const Key('lightbox_attachment_index')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      await pumpFresh(
        tester,
        const ToolDiffViewer(
          diffText: _sampleUnifiedDiff,
          callId: 'rtl-diff',
          reduceMotionOverride: true,
        ),
        size: const Size(390, 844),
        textScale: 2.0,
        locale: 'ar',
      );
      expect(tester.takeException(), isNull);
    },
  );

  test('Conversation surface decomposition stays within SLOC, net subtraction, and hygiene budgets', () {
    const files = <String>[
      'lib/features/chat/timeline/tool_timeline_model.dart',
      'lib/features/chat/timeline/tool_diff_rows.dart',
      'lib/features/chat/timeline/tool_timeline_view.dart',
      'lib/features/chat/composer/composer_input_session.dart',
      'lib/features/chat/composer/composer_compact_bar.dart',
      'lib/features/chat/composer/folio_composer.dart',
      'lib/features/chat/feed/folio_passage_sections.dart',
      'lib/features/chat/feed/folio_passage_action_bar.dart',
      'lib/features/chat/feed/folio_passage_item.dart',
      'lib/features/chat/overlays/attachment_lightbox_bars.dart',
      'lib/features/chat/overlays/attachment_lightbox_viewer.dart',
    ];
    var totalProd = 0;
    var totalRaw = 0;
    for (final rel in files) {
      final file = File(rel);
      expect(file.existsSync(), isTrue, reason: 'Missing module $rel');
      final content = file.readAsStringSync();
      expect(
        content.contains('\u2014'),
        isFalse,
        reason: 'Em dash found in $rel',
      );
      expect(
        content.contains('package:flutter/material.dart'),
        isFalse,
        reason: 'Material import found in $rel',
      );
      expect(
        content.contains('package:flutter/cupertino.dart'),
        isFalse,
        reason: 'Cupertino import found in $rel',
      );
      final prod = _countProdSloc(file);
      final raw = file.readAsLinesSync().length;
      expect(
        prod,
        inInclusiveRange(30, 450),
        reason: '$rel prod SLOC ($prod) outside [30, 450]',
      );
      totalProd += prod;
      totalRaw += raw;
    }
    expect(
      totalProd,
      lessThan(3429),
      reason: 'Expected net prod SLOC subtraction (< 3429), got $totalProd',
    );
    expect(
      totalRaw,
      lessThan(3672),
      reason: 'Expected net raw line subtraction (< 3672), got $totalRaw',
    );
  });
}
