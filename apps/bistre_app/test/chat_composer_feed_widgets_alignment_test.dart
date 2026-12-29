import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_model.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer_parts.dart';
import 'package:bistre_app/features/chat/feed/earlier_messages_button.dart';
import 'package:bistre_app/features/chat/feed/search_highlight_spans.dart';
import 'package:bistre_app/features/chat/feed/sent_attachment_strip.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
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

List<ComposerTriggerItem> _sampleTriggerItems(int count) => [
  for (var i = 0; i < count; i++)
    ComposerTriggerItem(
      token: i.isEven ? '/cmd_$i' : '@file:doc_$i.md',
      label: i.isEven ? '/cmd_$i' : '@file:doc_$i.md',
      description: i == 0 ? '' : 'Action description $i',
      icon: i.isEven ? BistreUiIcon.code : BistreUiIcon.document,
      badge: i.isEven ? 'Command' : 'File',
      group: i.isEven ? 'Commands' : 'Files',
    ),
];

const EngineContextBreakdown _sampleUsage = EngineContextBreakdown(
  totalSent: 3450,
  limitTokens: 10000,
  estimatedRequestCostMicros: 1250,
);

const List<EngineNodeAttachment> _sampleSentAttachments = [
  EngineNodeAttachment(
    name: 'architecture_notes.md',
    mimeType: 'text/markdown',
    sizeBytes: 4096,
    blobRelPath: 'blobs/a1',
  ),
  EngineNodeAttachment(
    name: 'query_plan.sql',
    mimeType: 'text/plain',
    sizeBytes: 1536,
    blobRelPath: 'blobs/a2',
  ),
  EngineNodeAttachment(
    name: 'budget_2026.csv',
    mimeType: 'text/csv',
    sizeBytes: 8192,
    blobRelPath: 'blobs/a3',
  ),
];

Widget _withReducedMotion(Widget child, {required bool disableAnimations}) =>
    Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(disableAnimations: disableAnimations),
        child: child,
      ),
    );

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'Desktop 1280x800: composer controls, trigger menu, branch pager, and attachment rows align within 1.5 dp',
    (tester) async {
      resetGalleryView(tester);
      configureTestView(tester, const Size(1280, 800));

      final (ctrl, _, l10n) = await bootGalleryController(
        clock: galleryClock,
        fixtures: seedMultiKeyProvider,
      );
      addTearDown(ctrl.dispose);
      l10n.setLocale('en');

      // 1. ContextGaugeRing + ComposerAddControl popover menu alignment.
      await pumpFresh(
        tester,
        Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (_) => Center(
                child: bistreRow([
                  ComposerAddControl(controller: ctrl, onInsertTrigger: (_) {}),
                  const ContextGaugeRing(usage: _sampleUsage),
                ], spacing: 12),
              ),
            ),
          ],
        ),
        size: const Size(1280, 800),
        settle: true,
      );
      _expectAlignedCenterY([
        tester.getRect(find.byType(ComposerAddControl)),
        tester.getRect(find.byType(ContextGaugeRing)),
      ]);
      // Gauge ring painter and its caption label align horizontally.
      final gaugePaint = find.descendant(
        of: find.byType(ContextGaugeRing),
        matching: find.byType(CustomPaint),
      );
      final gaugeLabel = find.descendant(
        of: find.byType(ContextGaugeRing),
        matching: find.byType(InkText),
      );
      _expectAlignedCenterY([
        tester.getRect(gaugePaint.first),
        tester.getRect(gaugeLabel.first),
      ]);

      // Open ComposerAddControl popover and check row alignment.
      await tester.tap(find.byKey(const Key('composer_add_button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer_add_tools')), findsOneWidget);
      final toolsRowIcons = find.descendant(
        of: find.byKey(const Key('composer_add_tools')),
        matching: find.byType(BistreIcon),
      );
      final toolsRowLabel = find.descendant(
        of: find.byKey(const Key('composer_add_tools')),
        matching: find.byType(InkText),
      );
      _expectAlignedCenterY([
        tester.getRect(toolsRowIcons.first),
        tester.getRect(toolsRowLabel.first),
        tester.getRect(toolsRowIcons.last),
      ]);
      expect(tester.takeException(), isNull);

      // 2. ComposerTriggerMenu: virtualized vertical list (50 items), header & single-line row alignment.
      final items = _sampleTriggerItems(50);
      await pumpFresh(
        tester,
        Center(
          child: SizedBox(
            width: 420,
            child: ComposerTriggerMenu(
              title: 'Commands',
              items: items,
              selectedIndex: 0,
              onSelect: (_) {},
              onHoverIndex: (_) {},
            ),
          ),
        ),
        size: const Size(1280, 800),
        settle: true,
      );
      expect(find.byKey(const Key('composer_trigger_list')), findsOneWidget);
      // Virtualization check: fewer than all 50 items mounted at once.
      expect(find.text('/cmd_48'), findsNothing);
      final headerWell = find.byKey(
        const ValueKey<String>('composer_trigger_header_well'),
      );
      final headerTexts = find.descendant(
        of: headerWell,
        matching: find.byType(InkText),
      );
      _expectAlignedCenterY([
        tester.getRect(headerTexts.first),
        tester.getRect(find.byKey(const Key('composer_trigger_match_count'))),
      ]);
      expect(tester.takeException(), isNull);

      // 3. ComposerBackoffNotice, DraftRecoveryBanner, QuoteBanner, PassageBranchPager, SentAttachmentStrip.
      await pumpFresh(
        tester,
        Builder(
          builder: (ctx) {
            final theme = BistreTheme.of(ctx);
            final loc = BistreLocalizations.of(ctx);
            return SingleChildScrollView(
              child: SizedBox(
                width: 640,
                child: bistreColumn([
                  ComposerBackoffNotice(
                    retryAt: DateTime.now().add(const Duration(seconds: 12)),
                    attempt: 2,
                    onRetryNow: () {},
                  ),
                  buildComposerDraftRecoveryBanner(ctx, onDiscard: () {}),
                  buildComposerQuoteBanner(
                    ctx,
                    quote: 'Quoted passage excerpt',
                    onClear: () {},
                  ),
                  buildPassageBranchPager(
                    theme,
                    loc,
                    index: 1,
                    total: 3,
                    onDelta: (_) {},
                    onToggleCompare: () {},
                  ),
                  SentAttachmentStrip(
                    attachments: _sampleSentAttachments,
                    onOpenAttachment: (_) {},
                  ),
                ], spacing: 12),
              ),
            );
          },
        ),
        size: const Size(1280, 800),
      );
      await tester.pump();
      final quoteIcons = find.descendant(
        of: find.byKey(const Key('composer_quote_banner')),
        matching: find.byType(BistreIcon),
      );
      final quoteText = find.descendant(
        of: find.byKey(const Key('composer_quote_banner')),
        matching: find.byType(InkText),
      );
      _expectAlignedCenterY([
        tester.getRect(quoteIcons.first),
        tester.getRect(quoteText.first),
        tester.getRect(quoteIcons.last),
      ]);
      final pagerButtons = find.descendant(
        of: find.byKey(const ValueKey<String>('passage_branch_pager')),
        matching: find.byType(BistreIconButton),
      );
      expect(pagerButtons.evaluate().length, 3);
      _expectAlignedCenterY([
        for (var i = 0; i < 3; i++) tester.getRect(pagerButtons.at(i)),
      ]);
      final firstCard = find.byType(SentAttachmentCard).first;
      final cardIcons = find.descendant(
        of: firstCard,
        matching: find.byType(BistreIcon),
      );
      _expectAlignedCenterY([
        tester.getRect(cardIcons.first),
        tester.getRect(cardIcons.last),
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Mobile 390x844, 200% text scale, Arabic RTL, and disableAnimations settle cleanly without overflow',
    (tester) async {
      resetGalleryView(tester);
      final items = _sampleTriggerItems(30);

      await pumpFresh(
        tester,
        _withReducedMotion(
          SingleChildScrollView(
            child: Builder(
              builder: (ctx) {
                final theme = BistreTheme.of(ctx);
                final loc = BistreLocalizations.of(ctx);
                return bistreColumn([
                  const ContextGaugeRing(usage: _sampleUsage),
                  ComposerBackoffNotice(
                    retryAt: DateTime.now().add(const Duration(seconds: 9)),
                    attempt: 1,
                    onRetryNow: () {},
                  ),
                  buildComposerDraftRecoveryBanner(ctx, onDiscard: () {}),
                  buildComposerQuoteBanner(
                    ctx,
                    quote: 'مقتطف عربي للاختبار',
                    onClear: () {},
                  ),
                  buildPassageBranchPager(
                    theme,
                    loc,
                    index: 0,
                    total: 4,
                    onDelta: (_) {},
                    onToggleCompare: () {},
                  ),
                  SentAttachmentStrip(
                    attachments: _sampleSentAttachments,
                    reduceMotionOverride: true,
                    onOpenAttachment: (_) {},
                  ),
                  ComposerTriggerMenu(
                    title: 'الأوامر',
                    items: items,
                    selectedIndex: 0,
                    reduceMotionOverride: true,
                    onSelect: (_) {},
                    onHoverIndex: (_) {},
                  ),
                ], spacing: 10);
              },
            ),
          ),
          disableAnimations: true,
        ),
        size: const Size(390, 844),
        textScale: 2.0,
        locale: 'ar',
      );
      await tester.pump();
      expect(find.byType(ContextGaugeRing), findsOneWidget);
      expect(find.byKey(const Key('composer_trigger_list')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test('Pure-core search match engine handles Unicode and surrogate pairs', () {
    final matches = findSearchMatchRanges('🚀 Bistre bistre', 'bistre');
    expect(matches, hasLength(2));
    expect(matches.first.start, 3);
    expect(matches.last.start, 10);
    expect(
      replaceComposerMentionToken('check @file:ma', '@file:main.dart '),
      'check @file:main.dart ',
    );
    final entries = buildTriggerEntries(
      _sampleTriggerItems(4),
      menuTitle: 'All',
    );
    expect(flatIndexForTriggerItem(entries, 0), greaterThanOrEqualTo(0));
    expect(contextGaugeFraction(5000, 10000), closeTo(0.5, 1e-6));
    expect(contextFillLevelFor(0.95), ContextFillLevel.critical);
  });

  test('Phase 2R composer and feed modules stay within 30..=450 prod SLOC with strict net subtraction and clean hygiene', () {
    const files = <String>[
      'lib/features/chat/composer/folio_composer_parts.dart',
      'lib/features/chat/composer/composer_trigger_catalog.dart',
      'lib/features/chat/composer/context_gauge_ring.dart',
      'lib/features/chat/composer/context_gauge_painter.dart',
      'lib/features/chat/composer/composer_trigger_menu.dart',
      'lib/features/chat/composer/composer_trigger_model.dart',
      'lib/features/chat/composer/composer_add_control.dart',
      'lib/features/chat/composer/composer_notice.dart',
      'lib/features/chat/composer/composer_asides.dart',
      'lib/features/chat/feed/sent_picture_thumb.dart',
      'lib/features/chat/feed/sent_attachment_strip.dart',
      'lib/features/chat/feed/search_highlight_spans.dart',
      'lib/features/chat/feed/search_match_engine.dart',
      'lib/features/chat/feed/earlier_messages_button.dart',
      'lib/features/chat/feed/folio_feed_row_builder.dart',
      'lib/features/chat/feed/inline_branch_compare.dart',
    ];
    var totalProd = 0;
    var totalRaw = 0;
    for (final rel in files) {
      final f = File(rel);
      expect(f.existsSync(), isTrue, reason: 'Missing $rel');
      final text = f.readAsStringSync();
      expect(
        text.contains('\u2014'),
        isFalse,
        reason: '$rel must not contain U+2014 em dashes',
      );
      expect(
        text.contains('package:flutter/material.dart') ||
            text.contains('package:flutter/cupertino.dart'),
        isFalse,
        reason: '$rel must not import material.dart or cupertino.dart',
      );
      final prod = _countProdSloc(f);
      final raw = f.readAsLinesSync().length;
      expect(
        prod,
        inInclusiveRange(30, 450),
        reason: '$rel has $prod prod SLOC (must be 30..=450)',
      );
      totalProd += prod;
      totalRaw += raw;
    }
    // Pure-core search_match_engine.dart must have zero Flutter imports.
    final engineText = File('lib/features/chat/feed/search_match_engine.dart')
        .readAsStringSync();
    expect(engineText.contains('package:flutter/'), isFalse);
    // Strict net subtraction against Phase 2R baseline (4,664 prod / 5,069 raw).
    expect(
      totalProd,
      lessThan(4664),
      reason: 'Expected strict prod SLOC reduction below 4664, got $totalProd',
    );
    expect(
      totalRaw,
      lessThan(5069),
      reason: 'Expected strict raw line reduction below 5069, got $totalRaw',
    );
  });
}
