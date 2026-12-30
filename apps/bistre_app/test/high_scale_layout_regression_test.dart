import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/motion/scroll_edge_fade.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/model_picker/model_picker_popover.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/controller/folio_controller_models.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart'
    show HeaderTitleRow;
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/chat_fixtures.dart';
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';
import 'support/shell_harness.dart' show ShellLayout;
import 'support/test_helpers.dart';

double _centerY(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAlignedCenterY(List<Rect> rects, {double tolerance = 1.5}) {
  expect(rects.length, greaterThanOrEqualTo(2));
  final centers = rects.map(_centerY).toList();
  final minY = centers.reduce((a, b) => a < b ? a : b);
  final maxY = centers.reduce((a, b) => a > b ? a : b);
  expect(maxY - minY, lessThanOrEqualTo(tolerance));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadBundledFonts();
  });

  testWidgets(
    'ModelPickerPopover pins footer with visible BistreScrollbar at 200% scale and stays bounded on short viewports',
    (t) async {
      for (final layout in const [ShellLayout.phone, ShellLayout.desktop]) {
        final gw = seedTripGateway();
        await openChatShell(t, gw, layout: layout, scale: 2.0, (s) async {
          await t.tap(find.byKey(const Key('composer_model_switcher')));
          await t.pumpAndSettle();

          final popover = find.byType(ModelPickerPopover);
          final scrollbar = t.widget<BistreScrollbar>(
            find
                .descendant(of: popover, matching: find.byType(BistreScrollbar))
                .first,
          );
          expect(scrollbar.thumbVisibility, isTrue);

          final popoverRect = t.getRect(
            find
                .descendant(of: popover, matching: find.byType(LayoutBuilder))
                .first,
          );
          final reasoningRect = t.getRect(
            find.byKey(const Key('model_picker_reasoning_row')),
          );
          final providersRect = t.getRect(
            find.descendant(
              of: popover,
              matching: find.text(s.t(L10nKey.settingsTabProviders)),
            ),
          );
          expect(reasoningRect.top, greaterThanOrEqualTo(popoverRect.top));
          expect(
            reasoningRect.bottom,
            lessThanOrEqualTo(popoverRect.bottom + 0.5),
          );
          expect(
            providersRect.bottom,
            lessThanOrEqualTo(popoverRect.bottom + 0.5),
          );
          expect(t.takeException(), isNull);
        });
      }

      // Short viewport (< 320 dp popover height): list never collapses to 0 height.
      final (ctrl, _, _) = await bootGalleryController(clock: galleryClock);
      addTearDown(ctrl.dispose);
      final link = LayerLink();
      await pumpFresh(
        t,
        Stack(
          children: [
            CompositedTransformTarget(
              link: link,
              child: const SizedBox(width: 40, height: 24),
            ),
            ModelPickerPopover(controller: ctrl, link: link, onDismiss: () {}),
          ],
        ),
        size: const Size(480, 320),
        textScale: 2.0,
        settle: true,
      );
      final listRect = t.getRect(find.byKey(const Key('model_picker_list')));
      expect(listRect.height, greaterThan(0));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Desktop chat header stays single-row with <= 1.5dp alignment at 200% scale and stacks only on narrow overflow',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      resetGalleryView(t);
      t.view.physicalSize = const Size(1280, 800);
      t.view.devicePixelRatio = 1.0;
      t.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);

      final (ctrl, _, l10n) = await bootGalleryController(clock: galleryClock);
      addTearDown(ctrl.dispose);
      l10n.setLocale('en');
      await t.pumpWidget(
        BistreApp(l10nController: l10n, folioController: ctrl),
      );
      await t.pumpAndSettle();

      final titleBand = find.byKey(
        const ValueKey<String>('shell.titlebar_band'),
      );
      final headerLayout = t.renderObject<RenderLabelControlLayout>(
        find
            .descendant(
              of: titleBand,
              matching: find.byType(LabelControlLayout),
            )
            .first,
      );
      expect(headerLayout.isStacked, isFalse);

      final titleRect = t.getRect(
        find.descendant(of: titleBand, matching: find.byType(HeaderTitleRow)),
      );
      final actionsRect = t.getRect(
        find.descendant(
          of: titleBand,
          matching: find.byType(ChatHeaderActions),
        ),
      );
      final studioRect = t.getRect(
        find.byKey(const ValueKey('chat_header_studio_btn')),
      );
      final overflowRect = t.getRect(
        find.byKey(const ValueKey<String>('chat_header_overflow')),
      );
      _expectAlignedCenterY([titleRect, actionsRect, studioRect, overflowRect]);

      // Shrink desktop width and increase scale so measured widths overflow.
      t.view.physicalSize = const Size(840, 800);
      t.platformDispatcher.textScaleFactorTestValue = 3.0;
      await t.pumpAndSettle();

      expect(headerLayout.isStacked, isTrue);
      final stackedTitleRect = t.getRect(
        find.descendant(of: titleBand, matching: find.byType(HeaderTitleRow)),
      );
      final stackedActionsRect = t.getRect(
        find.descendant(
          of: titleBand,
          matching: find.byType(ChatHeaderActions),
        ),
      );
      expect(
        stackedActionsRect.top,
        greaterThanOrEqualTo(stackedTitleRect.bottom),
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'AppearancePreviewCard wraps preview code vertically at 200% scale without horizontal ScrollEdgeFade',
    (t) async {
      final theme = BistreThemeData.resolve(isDark: true, themeId: 'night');
      await pumpFresh(
        t,
        const Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 390,
            child: AppearancePreviewCard(themeId: 'night'),
          ),
        ),
        theme: theme,
      );
      final surface = find.byKey(
        const ValueKey<String>('appearance_preview_surface'),
      );
      final codeFinder = find.descendant(
        of: surface,
        matching: find.textContaining('MoneyMicros'),
      );
      final singleScaleHeight = t.getRect(codeFinder).height;

      await pumpFresh(
        t,
        const Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 390,
            child: AppearancePreviewCard(themeId: 'night'),
          ),
        ),
        theme: theme,
        textScale: 2.0,
      );
      expect(
        find.descendant(of: surface, matching: find.byType(ScrollEdgeFade)),
        findsNothing,
      );
      final codeWidget = t.widget<Text>(codeFinder);
      expect(codeWidget.softWrap, isTrue);
      expect(
        t.getRect(codeFinder).height,
        greaterThan(singleScaleHeight * 2.5),
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'PassageItem keeps modelLabel intact inside a Wrap in Arabic RTL at 200% scale',
    (t) async {
      final theme = BistreThemeData.resolve(isDark: true, themeId: 'night');
      const node = EngineNode(
        id: 'n-rtl-1',
        threadId: 't-rtl',
        parentId: 'n-user-1',
        role: 'assistant',
        content: 'WAL checkpoints stay fast.',
        createdAtMs: 1735689600000,
        providerMetaJson:
            '{"input_tokens":120,"output_tokens":64,"cost_micros":100,'
            '"cost_known":true,"model_id":"test-pro-model","provider_name":"Google"}',
      );
      await pumpFresh(
        t,
        Align(
          alignment: Alignment.topRight,
          child: SizedBox(
            width: 480,
            child: PassageItem(
              node: node,
              assistantName: 'Rust Architect',
              activeProvider: null,
              showTokenMetrics: false,
              branchInfo: const BranchSlotInfo(
                parentKey: 'n-user-1',
                index: 1,
                total: 2,
              ),
              showBottomDivider: false,
              reduceMotionOverride: true,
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
          ),
        ),
        theme: theme,
        locale: 'ar',
        textScale: 2.0,
      );

      final speakerFinder = find.textContaining('Rust Architect');
      final modelFinder = find.textContaining('test-pro-model');
      expect(speakerFinder, findsOneWidget);
      expect(modelFinder, findsOneWidget);
      expect(
        find.ancestor(of: modelFinder, matching: find.byType(Wrap)),
        findsAtLeastNWidgets(1),
      );
      final modelText = t.widget<Text>(modelFinder);
      expect(modelText.maxLines, 1);
      expect(modelText.softWrap, isFalse);
      expect(
        t.getRect(modelFinder).top,
        greaterThanOrEqualTo(t.getRect(speakerFinder).bottom - 2.0),
      );
      expect(t.takeException(), isNull);
    },
  );
}
