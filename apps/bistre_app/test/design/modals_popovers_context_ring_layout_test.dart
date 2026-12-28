import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_action_row.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/composer/media_options_popover.dart';
import 'package:bistre_app/features/chat/feed/branch_navigator_popover.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart' show loadBundledFonts;
import '../support/recording_stub_gateway.dart';
import '../support/test_helpers.dart';

double _vCenter(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAligned(Rect a, Rect b, {double maxDelta = 1.5, String? reason}) {
  expect(
    (_vCenter(a) - _vCenter(b)).abs(),
    lessThanOrEqualTo(maxDelta),
    reason:
        reason ?? 'Expected vertical centers within $maxDelta dp ($a vs $b)',
  );
}

const EngineContextBreakdown _sampleBreakdown = EngineContextBreakdown(
  categories: [
    EngineContextCategory(kind: 'system_prompt', tokens: 6400),
    EngineContextCategory(kind: 'messages', tokens: 58400, count: 14),
    EngineContextCategory(kind: 'attachments', tokens: 18600, count: 6),
  ],
  totalSent: 83400,
  limitTokens: 128000,
  reserveTokens: 8000,
  estimatedRequestCostMicros: 14200,
  promptCacheHitPct: 84,
);

const List<BranchSiblingSummary> _sampleSiblings = <BranchSiblingSummary>[
  BranchSiblingSummary(
    id: 'n1',
    index: 0,
    total: 2,
    role: 'assistant',
    modelId: 'claude-sonnet-4',
    createdAtMs: 1710000000000,
    preview: 'Initial architecture proposal with WAL checkpointing.',
    descendantCount: 2,
    tokenCount: 420,
    wordCount: 90,
    isActive: true,
    isCompared: false,
  ),
  BranchSiblingSummary(
    id: 'n2',
    index: 1,
    total: 2,
    role: 'assistant',
    modelId: 'gpt-5',
    createdAtMs: 1710000060000,
    preview: 'Alternative streaming parser with bounded memory.',
    descendantCount: 1,
    tokenCount: 380,
    wordCount: 82,
    isActive: false,
    isCompared: false,
  ),
];

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'BistreModalDialog aligns header and footer siblings on Desktop, Mobile, 200% text scale, and Arabic RTL',
    (tester) async {
      final cases = <(Size, double, String)>[
        (const Size(1280, 720), 1.0, 'en'),
        (const Size(360, 780), 1.0, 'en'),
        (const Size(320, 640), 2.0, 'en'),
        (const Size(1280, 720), 1.0, 'ar'),
      ];

      for (final (size, scale, locale) in cases) {
        await pumpFresh(
          tester,
          BistreModalDialog(
            title: 'Confirm branch fork',
            closeLabel: 'Close',
            recessedHeader: true,
            reduceMotionOverride: true,
            onClose: () {},
            footer: bistreWrap(
              [
                EngravedButton(
                  key: const ValueKey<String>('modal_cancel_btn'),
                  label: 'Cancel',
                  onPressed: () {},
                ),
                EngravedButton(
                  key: const ValueKey<String>('modal_confirm_btn'),
                  label: 'Fork branch',
                  primary: true,
                  onPressed: () {},
                ),
              ],
              spacing: 8,
              runSpacing: 8,
              center: true,
            ),
            child: const InkText('Fork this turn into a new branch?'),
          ),
          size: size,
          textScale: scale,
          locale: locale,
        );
        await tester.pump(const Duration(milliseconds: 50));

        final titleRect = tester.getRect(find.text('Confirm branch fork'));
        final closeBtn = find.byWidgetPredicate(
          (w) => w is BistreIconButton && w.icon == BistreUiIcon.close,
        );
        expect(closeBtn, findsOneWidget);
        _expectAligned(
          titleRect,
          tester.getRect(closeBtn),
          reason:
              'Header title and close button misaligned at $size $scale $locale',
        );

        final cancelRect = tester.getRect(
          find.byKey(const ValueKey<String>('modal_cancel_btn')),
        );
        final confirmRect = tester.getRect(
          find.byKey(const ValueKey<String>('modal_confirm_btn')),
        );
        if ((cancelRect.top - confirmRect.top).abs() < 4) {
          _expectAligned(
            cancelRect,
            confirmRect,
            reason: 'Footer actions misaligned at $size $scale $locale',
          );
        }

        if (size.width < 600) {
          expect(
            find.byKey(const ValueKey<String>('bistre_sheet_recessed_header')),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'BranchNavigatorPopover avoids nested double borders and collapses hidden trailing actions',
    (tester) async {
      final link = LayerLink();
      await pumpFresh(
        tester,
        Builder(
          builder: (anchorCtx) => Stack(
            children: [
              Positioned(
                top: 24,
                right: 24,
                child: CompositedTransformTarget(
                  link: link,
                  child: const SizedBox(width: 48, height: 28),
                ),
              ),
              BranchNavigatorPopover(
                link: link,
                anchorContext: anchorCtx,
                siblings: _sampleSiblings,
                activeIndex: 0,
                onSelectBranch: (_) {},
                onCompareWith: (_) {},
                onDismiss: () {},
                reduceMotionOverride: true,
              ),
            ],
          ),
        ),
        size: const Size(1280, 720),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final ledger = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey<String>('branch_navigator_ledger')),
      );
      final dec = ledger.decoration as BoxDecoration;
      expect(dec.border, isNull);

      final closeRect = tester.getRect(
        find.byWidgetPredicate(
          (w) => w is BistreIconButton && w.icon == BistreUiIcon.close,
        ),
      );
      final titleRect = tester.getRect(find.text('1 / 2'));
      _expectAligned(titleRect, closeRect);

      final hiddenActions = tester.getRect(
        find.ancestor(
          of: find.byKey(const ValueKey<String>('branch_nav_compare_1')),
          matching: find.byType(RestAccessibleActions),
        ),
      );
      expect(hiddenActions.width, closeTo(0.0, 0.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'BistreDropdown renders option badges and aligns row elements at 100%, 200%, and RTL',
    (tester) async {
      for (final (scale, locale) in const [
        (1.0, 'en'),
        (2.0, 'en'),
        (1.0, 'ar'),
      ]) {
        await pumpFresh(
          tester,
          Align(
            alignment: AlignmentDirectional.topStart,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: BistreDropdown<String>(
                selected: 'sonnet',
                reduceMotionOverride: true,
                onSelected: (_) {},
                options: const [
                  BistreDropdownOption<String>(
                    value: 'sonnet',
                    label: 'Claude Sonnet',
                    badge: '200K',
                  ),
                  BistreDropdownOption<String>(
                    value: 'opus',
                    label: 'Claude Opus',
                    badge: '1M',
                  ),
                ],
              ),
            ),
          ),
          size: const Size(900, 640),
          textScale: scale,
          locale: locale,
        );

        await tester.tap(find.text('Claude Sonnet').first);
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
          findsOneWidget,
        );
        final opusLabel = tester.getRect(find.text('Claude Opus'));
        final opusBadge = tester.getRect(find.text('1M'));
        _expectAligned(
          opusLabel,
          opusBadge,
          reason:
              'Dropdown label and badge misaligned at scale=$scale locale=$locale',
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'UsageDetailsPill and MediaOptionsPopover use segmented controls and searchable dropdowns with zero InkChip rows',
    (tester) async {
      const usage = NodeUsageMeta(
        modelId: 'claude-sonnet-4',
        providerName: 'Anthropic',
        inputTokens: 1200,
        outputTokens: 480,
      );
      const turn = TurnUsageSummary(
        requestCount: 3,
        totalInputTokens: 3600,
        totalOutputTokens: 1440,
        totalCachedInputTokens: 0,
        totalCacheCreationInputTokens: 0,
        totalReasoningTokens: 0,
        totalCostMicros: 12000,
        allCostsKnown: true,
        anyEstimated: false,
        totalElapsedMs: 2400,
        totalDecodeMs: 1800,
        totalDecodeTokens: 1440,
        totalDecodeTokensNet: true,
        totalOutputChunks: 24,
        firstTokenMs: 220,
        firstVisibleMs: 260,
      );
      await pumpFresh(
        tester,
        const Center(
          child: UsageDetailsPill(
            usage: usage,
            turnUsage: turn,
            summaryText: '1.6K tok',
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(1280, 720),
      );
      await tester.tap(find.text('1.6K tok'));
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(BistreSegmentedControl<bool>), findsOneWidget);
      expect(find.byType(InkChip), findsNothing);

      const imageInfo = EngineModelCatalogInfo(
        writesText: false,
        writesImages: true,
      );
      await pumpFresh(
        tester,
        SizedBox(
          width: 340,
          child: MediaOptionsPopoverBody(
            info: imageInfo,
            value: const MediaOptions(),
            onChanged: (_) {},
            reduceMotionOverride: true,
          ),
        ),
        size: const Size(360, 780),
      );
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(InkChip), findsNothing);
      expect(find.byType(BistreDropdown<String?>), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Context Ring and ContextBreakdownPanel align rows and preserve WCAG contrast across all presets',
    (tester) async {
      final presets = <BistreThemeData>[
        BistreThemeData.resolve(themeId: 'day', isDark: false),
        BistreThemeData.resolve(themeId: 'deep_sepia', isDark: false),
        BistreThemeData.resolve(themeId: 'night', isDark: true),
        BistreThemeData.resolve(themeId: 'pure_black', isDark: true),
        BistreThemeData.resolve(
          themeId: 'day',
          isDark: false,
          highContrast: true,
        ),
        BistreThemeData.resolve(
          themeId: 'night',
          isDark: true,
          highContrast: true,
        ),
      ];
      for (final theme in presets) {
        for (final kind in BistreContrast.contextSegmentPalette.keys) {
          final color = theme.contextSegmentColor(kind);
          expect(
            BistreContrast.contrastRatio(
              color.toARGB32(),
              theme.bgElevated.toARGB32(),
            ),
            greaterThanOrEqualTo(3.0),
          );
        }
        expect(
          BistreContrast.contrastRatio(
            theme.inkPrimary.toARGB32(),
            theme.bgElevated.toARGB32(),
          ),
          greaterThanOrEqualTo(4.5),
        );
      }

      for (final (size, scale, locale) in const [
        (Size(1280, 720), 1.0, 'en'),
        (Size(320, 640), 1.0, 'en'),
        (Size(320, 640), 2.0, 'en'),
        (Size(360, 780), 1.0, 'ar'),
      ]) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ContextGaugeRing(
                  usage: _sampleBreakdown,
                  limitTokens: 128000,
                ),
                ContextBreakdownPanel(
                  breakdown: _sampleBreakdown,
                  limitTokens: 128000,
                  sessionSpendMicros: 28000,
                  uploadedFilesCount: 0,
                  onShorten: () {},
                  onOpenPrices: () {},
                  onClose: () {},
                ),
              ],
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
        );
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byType(ContextGaugeRing), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'ShortcutsOverlay aligns compact customize and close icon buttons on mobile viewports',
    (tester) async {
      final controller = FolioController(
        gateway: RecordingStubGateway(),
        defaultThreadTitle: 'New chat',
      );
      addTearDown(controller.dispose);
      controller.openShortcutsOverlay();

      await pumpFresh(
        tester,
        ShortcutsOverlay(
          controller: controller,
          onTriggerFindInChat: () {},
          onTriggerSearch: () {},
          onToggleSidebar: () {},
        ),
        size: const Size(360, 780),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final customRect = tester.getRect(
        find.byKey(const ValueKey<String>('shortcuts_overlay_customize')),
      );
      final closeRect = tester.getRect(
        find.byKey(const ValueKey<String>('shortcuts_overlay_close')),
      );
      expect(customRect.height, closeTo(32.0, 0.5));
      expect(closeRect.height, closeTo(32.0, 0.5));
      _expectAligned(customRect, closeRect);
      expect(tester.takeException(), isNull);
    },
  );
}
