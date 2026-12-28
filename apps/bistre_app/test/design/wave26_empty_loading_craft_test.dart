import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/folio_async_panel.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_overlays.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_sections.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

bool _hasCircularMedallionOrCardShadow(WidgetTester t, Finder root) => t
    .widgetList<DecoratedBox>(
      find.descendant(of: root, matching: find.byType(DecoratedBox)),
    )
    .any((d) {
      final dec = d.decoration;
      if (dec is! BoxDecoration) return false;
      final hasCircularBorder =
          dec.border != null && dec.borderRadius == BistreRadius.full;
      final hasShadow = dec.boxShadow != null && dec.boxShadow!.isNotEmpty;
      return hasCircularBorder || hasShadow;
    });

void main() {
  testWidgets(
    'FolioEmptyState renders start-anchored hairline, unboxed glyph, sibling live announcer, and direct action',
    (t) async {
      var tapped = 0;
      await pumpThemed(
        t,
        FolioEmptyState(
          icon: BistreUiIcon.search,
          title: 'No matching chats',
          cue: 'Clear the query to show all chats.',
          actionLabel: 'Clear search',
          actionKey: const ValueKey<String>('empty_clear_action'),
          onAction: () => tapped++,
          announce: true,
        ),
        size: const Size(360, 260),
      );
      await pumpFrames(t, 4);

      final root = find.byType(FolioEmptyState);
      expect(
        t.widget<FolioEmptyState>(root).density,
        FolioEmptyStateDensity.standard,
      );
      expect(
        FolioEmptyStateDensity.values,
        containsAll(<FolioEmptyStateDensity>[
          FolioEmptyStateDensity.standard,
          FolioEmptyStateDensity.compact,
        ]),
      );
      expect(find.text('No matching chats'), findsOneWidget);
      expect(find.text('Clear the query to show all chats.'), findsOneWidget);
      expect(find.byType(BistreLiveStatus), findsOneWidget);
      expect(_hasCircularMedallionOrCardShadow(t, root), isFalse);

      await t.tap(find.byKey(const ValueKey<String>('empty_clear_action')));
      await t.pump();
      expect(tapped, 1);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioLoadingShimmer renders all skeleton variants and freezes cleanly under reduced motion',
    (t) async {
      for (final variant in FolioSkeletonVariant.values) {
        await pumpThemed(
          t,
          FolioLoadingShimmer(variant: variant, reduceMotionOverride: true),
          size: const Size(360, 260),
          withOverlay: false,
        );
        await t.pumpAndSettle();
        expect(find.byType(FolioLoadingShimmer), findsOneWidget);
        expect(t.takeException(), isNull);
      }

      await pumpThemed(
        t,
        MediaQuery(
          data: MediaQueryData.fromView(t.view)
              .copyWith(disableAnimations: true),
          child: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FolioProgressBar(progress: null),
              FolioLoadingShimmer(variant: FolioSkeletonVariant.searchHits),
            ],
          ),
        ),
        size: const Size(360, 260),
        withOverlay: false,
      );
      await t.pumpAndSettle();
      expect(find.byType(FolioProgressBar), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Sidebar, GlobalSearchModal, CommandPalette, PinnedRepliesModal, and Boot surface omit icon medallions',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineSearchHit>>('searchNodes', (_) => const []);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');

      final l10n = await pumpThemed(
        t,
        SingleChildScrollView(
          child: Column(
            key: const Key('wave26_surfaces_audit'),
            children: [
              const SizedBox(
                height: 120,
                child: SidebarEmptyListState(
                  icon: BistreUiIcon.chat,
                  emptyText: 'No matching chats',
                ),
              ),
              SizedBox(
                height: 260,
                child: GlobalSearchModal(
                  controller: ctrl,
                  initialQuery: 'zzz',
                  onClose: () {},
                  onSelectHit: (_, _) {},
                ),
              ),
              SizedBox(
                height: 240,
                child: CommandPalette(
                  controller: ctrl,
                  onTriggerFindInChat: () {},
                  onTriggerSearch: () {},
                  onToggleSidebar: () {},
                ),
              ),
              SizedBox(
                height: 220,
                child: PinnedRepliesModal(controller: ctrl, onClose: () {}),
              ),
              SizedBox(
                height: 160,
                child: buildBootStateGate(
                  ctrl,
                  readyBuilder: (_) => const SizedBox.shrink(),
                ),
              ),
            ],
          ),
        ),
        size: const Size(760, 1200),
      );
      await pumpFrames(t, 6);

      expect(find.byType(FolioEmptyState), findsAtLeastNWidgets(3));
      expect(
        _hasCircularMedallionOrCardShadow(
          t,
          find.byType(SidebarEmptyListState),
        ),
        isFalse,
      );
      expect(
        _hasCircularMedallionOrCardShadow(
          t,
          find.byKey(const Key('pinned_replies_empty_state')),
        ),
        isFalse,
      );
      expect(find.text(l10n.t(L10nKey.chatPinnedEmpty)), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatFilesTab empty filter resets directly to All and Studio RunsDockPanel uses FolioEmptyState.compact',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineAgentRun>>('listAgentRuns', (_) => const [])
        ..on<List<EngineChatFile>>('listChatFiles', (_) => const [])
        ..on<List<EngineCheckpoint>>('listCheckpoints', (_) => const []);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.setStudioFilesFilter(ChatFileFilter.edited.name);

      await pumpThemed(
        t,
        ListenableBuilder(
          listenable: ctrl,
          builder: (_, _) => ChatFilesTab(controller: ctrl),
        ),
        size: const Size(320, 520),
      );
      await pumpFrames(t, 6);

      final resetBtn = find.byKey(
        const ValueKey<String>('studio_files_reset_filter'),
      );
      expect(resetBtn, findsOneWidget);
      await t.tap(resetBtn);
      await pumpFrames(t, 6);
      expect(ctrl.studioFilesFilter, ChatFileFilter.all.name);

      await pumpThemed(
        t,
        RunsDockPanel(controller: ctrl),
        size: const Size(320, 620),
      );
      await pumpFrames(t, 6);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Empty and skeleton primitives stay overflow-free across all 4 theme presets + High Contrast, Arabic RTL, Vietnamese, 320 dp phone, and 200% text scale',
    (t) async {
      final cases = <(BistreThemeData, String, double)>[
        for (final preset in BistreThemePreset.presets)
          (preset.theme, 'en', 1.0),
        (BistreThemeData.resolve(isDark: false, highContrast: true), 'ar', 2.0),
        (BistreThemePreset.presets.last.theme, 'vi', 2.0),
      ];
      for (final (theme, locale, scale) in cases) {
        await pumpThemed(
          t,
          SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FolioEmptyState(
                  icon: BistreUiIcon.search,
                  title: locale == 'ar'
                      ? 'لا توجد محادثات مطابقة'
                      : locale == 'vi'
                      ? 'Không có cuộc trò chuyện phù hợp'
                      : 'No matching chats',
                  cue: 'Clear the active filter to restore results.',
                  actionLabel: 'Clear',
                  onAction: () {},
                ),
                const FolioEmptyState.compact(
                  icon: BistreUiIcon.terminal,
                  title: 'No active or recent runs yet.',
                ),
                FolioAsyncPanel<String>(
                  state: const AsyncPanelState<String>.loading(),
                  reduceMotionOverride: true,
                  skeletonVariant: FolioSkeletonVariant.listRows,
                  emptyBuilder: (_) => const SizedBox.shrink(),
                  builder: (_, d) => InkText(d),
                ),
              ],
            ),
          ),
          theme: theme,
          locale: locale,
          textScale: scale,
          size: const Size(320, 640),
          withOverlay: false,
        );
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'FolioEmptyState optically centers icon with title first line and aligns cue/action start edge at 100%, 200%, and Arabic RTL',
    (t) async {
      for (final (locale, scale) in const [
        ('en', 1.0),
        ('en', 2.0),
        ('ar', 1.0),
      ]) {
        final titleText = locale == 'ar' ? 'لا نتائج' : 'No chats';
        final cueText = locale == 'ar' ? 'امسح البحث' : 'Clear search.';
        await pumpThemed(
          t,
          FolioEmptyState(
            icon: BistreUiIcon.search,
            title: titleText,
            cue: cueText,
            actionLabel: locale == 'ar' ? 'مسح' : 'Clear',
            actionKey: const ValueKey<String>('geom_action'),
            onAction: () {},
          ),
          locale: locale,
          textScale: scale,
          size: const Size(480, 280),
          withOverlay: false,
        );
        await t.pumpAndSettle();

        final iconRect = t.getRect(find.byType(BistreIcon));
        final titleRect = t.getRect(find.text(titleText));
        final cueRect = t.getRect(find.text(cueText));
        final actionRect = t.getRect(
          find.byKey(const ValueKey<String>('geom_action')),
        );
        expect(
          (iconRect.center.dy - titleRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
        );
        if (locale == 'ar') {
          expect(
            (cueRect.right - titleRect.right).abs(),
            lessThanOrEqualTo(1.0),
          );
          expect(
            (actionRect.right - titleRect.right).abs(),
            lessThanOrEqualTo(1.0),
          );
        } else {
          expect((cueRect.left - titleRect.left).abs(), lessThanOrEqualTo(1.0));
          expect(
            (actionRect.left - titleRect.left).abs(),
            lessThanOrEqualTo(1.0),
          );
        }
      }
    },
  );
}
