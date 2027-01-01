/// Parallel Linux gallery golden shard 2: popovers, stress layout, and
/// composite reference sheets (`just test-goldens`).
@Tags(<String>['gallery'])
library;

import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/shell/android_setup_modals.dart';
import 'package:bistre_app/features/shell/controller/media_voice_store.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_manifest.dart';
import 'gallery_sheets.dart';
import 'support/fake_context.dart' show kTestChatModel;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';

void main() {
  testWidgets('gallery popovers, stress, composite sheets', (tester) async {
    await loadBundledFonts();
    resetGalleryView(tester);
    final g = GalleryShooter(tester);

    await _shootPopovers(g);
    await _shootStress(g);
    await _shootCompositeSheets(tester, g);

    verifyGalleryShard(g, 'popovers_sheets');
  });
}

Future<void> _shootPopovers(GalleryShooter g) async {
  await g.shoot(
    'popover-composer-tools-desktop-600h',
    size: GallerySize.desktop600,
    prepare: (s) async {
      await s.tap(find.byType(ComposerAddControl));
      await s.tap(find.byKey(const Key('composer_add_tools')));
    },
  );
  await g.shoot(
    'popover-composer-tools-phone',
    size: GallerySize.phone,
    prepare: (s) async {
      await s.openComposerTray();
      await s.tap(find.byType(ComposerAddControl));
      await s.tap(find.byKey(const Key('composer_add_tools')));
    },
  );
  await g.shoot(
    'popover-model-picker-desktop-200',
    textScale: 2.0,
    fixtures: seedExtraGalleryProviders,
    prepare: (s) => s.tap(find.byKey(const Key('composer_model_switcher'))),
  );
  await g.shoot(
    'popover-model-picker-phone-200',
    size: GallerySize.phone,
    textScale: 2.0,
    fixtures: seedExtraGalleryProviders,
    prepare: (s) async {
      await s.openComposerTray();
      await s.tap(find.byKey(const Key('composer_model_switcher')));
    },
  );
  await g.shoot(
    'popover-thinking-context-sepia-200',
    theme: 'sepia',
    textScale: 2.0,
    fixtures: seedContextAndSkills,
    prepare: (s) => s.ctrl.memoryCronController
        .refreshMemorySkillsAndCron()
        .then((_) => s.tap(find.byType(ContextGaugeRing))),
  );
  await g.shoot(
    'overlay-command-palette-desktop',
    prepare: (s) async => s.ctrl.settingsController.toggleCommandPalette(),
  );
}

Future<void> _shootStress(GalleryShooter g) async {
  await g.shoot(
    'stress-long-strings-phone-200',
    size: GallerySize.phone,
    textScale: 2.0,
    fixtures: seedStressFixtures,
    prepare: openLongChatScene,
  );
}

Future<void> _shootCompositeSheets(
  WidgetTester tester,
  GalleryShooter g,
) async {
  final l10n = loadDiskCatalogs();
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-icons-and-split-diff.png',
    const Size(1160, 620),
    BistreThemeData.warmDark,
    _buildIconsAndDiffSheet(),
    afterPump: () async {
      await tester.tap(find.textContaining('process_util.rs').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.t(L10nKey.toolDiffSplit)));
      await tester.pumpAndSettle();
    },
  );
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-high-contrast-4-presets.png',
    const Size(1280, 760),
    BistreThemeData.warmSepia,
    buildHighContrastGrid(),
  );
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-syntax-presets.png',
    const Size(1280, 760),
    BistreThemeData.warmDark,
    buildFourPresetsSyntaxGrid(),
  );
  await _shootAsidesSheet(tester, l10n, g);
  await _shootSettingsControlsSheet(tester, l10n, g);
}

Future<void> _shootAsidesSheet(
  WidgetTester tester,
  BistreLocalizationController l10n,
  GalleryShooter g,
) async {
  final (ctrl, gw, _) = await bootGalleryController();
  ctrl.session.chatState
    ..sideQuestion = 'Why keep WAL synchronous = FULL?'
    ..sideAnswer = 'FULL prevents silent frame loss on abrupt OS power loss while keeping warm readers lock-free.';
  ctrl.media
    ..liveVoiceLifecycle = const LiveVoiceActive(1, 'lv-1')
    ..liveVoiceTranscript = 'Checking WAL checkpoints';
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-asides-and-overlays.png',
    const Size(1360, 1020),
    BistreThemeData.warmSepia,
    buildAsidesSheet(ctrl),
    afterPump: () async {
      final tap = find.descendant(
        of: find.byType(InlineSourcesDrawer),
        matching: find.byType(GestureDetector),
      );
      if (tap.evaluate().isNotEmpty) {
        await tester.tap(tap.first);
        await tester.pump(const Duration(milliseconds: 250));
      }
    },
    settle: false,
  );
  ctrl.dispose();
  await gw.shutdown();
}

Future<void> _shootSettingsControlsSheet(
  WidgetTester tester,
  BistreLocalizationController l10n,
  GalleryShooter g,
) async {
  final (ctrl, gw, _) = await bootGalleryController();
  final headersCtrl = TextEditingController(text: '{"X-Trace":"bistre"}');
  final bodyCtrl = TextEditingController(text: '{"temperature":0.4}');
  final modelCtrl = TextEditingController(text: kTestChatModel);
  final headersFocus = FocusNode();
  final bodyFocus = FocusNode();
  final modelFocus = FocusNode();
  final navKey = GlobalKey<NavigatorState>();
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-settings-pickers-subpages-modals.png',
    const Size(1380, 960),
    BistreThemeData.warmSepia,
    buildSettingsControlsSheet(
      ctrl: ctrl,
      headersCtrl: headersCtrl,
      bodyCtrl: bodyCtrl,
      modelCtrl: modelCtrl,
      headersFocus: headersFocus,
      bodyFocus: bodyFocus,
      modelFocus: modelFocus,
      navKey: navKey,
    ),
    afterPump: () async {
      final ctx = navKey.currentContext;
      if (ctx != null) {
        showAndroidTermuxSetupModal(ctx, controller: ctrl).ignore();
        await tester.pumpAndSettle();
      }
      final tap = find.descendant(
        of: find.byType(AppearanceThemeCustomizer),
        matching: find.byType(GestureDetector),
      );
      if (tap.evaluate().isNotEmpty) {
        await tester.tap(tap.first);
        await tester.pumpAndSettle();
      }
    },
  );
  headersCtrl.dispose();
  bodyCtrl.dispose();
  modelCtrl.dispose();
  headersFocus.dispose();
  bodyFocus.dispose();
  modelFocus.dispose();
  ctrl.dispose();
  await gw.shutdown();
}

Widget _buildIconsAndDiffSheet() => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    for (final size in const <double>[22, 12])
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final icon in BistreUiIcon.values)
              BistreIcon(
                icon,
                size: size,
                color: BistreThemeData.warmDark.inkPrimary,
              ),
          ],
        ),
      ),
    Expanded(
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: ColoredBox(
          color: BistreThemeData.warmSepia.bgCanvas,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: UnifiedThinkingToolDrawer(
              autoCollapse: false,
              onCopyCode: (_) {},
              onApproveOnce: (_) {},
              onDeny: (_) {},
              steps: const <TurnTimelineStep>[
                ToolTimelineStep(
                  entry: ToolActivityEntry(
                    id: 'gallery-edit',
                    toolName: 'edit',
                    summary: 'edit crates/bistre-core/src/process_util.rs',
                    status: 'awaiting_approval',
                    riskTier: 'tier1_reversible_edit',
                    diffText:
                        '--- a/process_util.rs\n+++ b/process_util.rs\n@@ -12,6 +12,7 @@\n'
                        ' pub async fn run_bounded(mut cmd: Command, timeout: Duration) {\n'
                        '-    let child = cmd.spawn()?;\n+    let (mut child, containment) = spawn_contained(&mut cmd)?;\n'
                        '     let pid = child.id();\n+    containment.kill_tree();\n }',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  ],
);
