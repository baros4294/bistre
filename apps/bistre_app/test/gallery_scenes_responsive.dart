/// Responsive breakpoint (320dp, 760dp narrowSplit), Arabic RTL popovers/modals/
/// desktop Settings, and full-app `highContrast` gallery scenes for `gallery_test.dart`.
library;

import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/settings/providers/local_stt_settings_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_scenes_settings.dart'
    show seedGalleryLocalSttStatus, seedMcpGalleryServers;
import 'gallery_scenes_surfaces.dart' show seedGallerySearchHits;
import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/gallery_gateway.dart';
import 'support/gallery_scenes.dart';

/// Captures 320dp, 760dp (`narrowSplit`), Arabic RTL, and full-app `highContrast` scenes.
Future<void> shootResponsiveAndAccessibilityGalleryScenes(
  GalleryShooter g,
) async {
  await _shootPhone320(g);
  await _shootNarrowSplit760(g);
  await _shootRtlPopoversModalsSettings(g);
  await _shootFullAppHighContrast(g);
}

Future<void> _shootPhone320(GalleryShooter g) async {
  await g.shoot(
    'responsive-phone320-chat-day',
    size: GallerySize.phone320,
    theme: 'day',
  );
  await g.shoot(
    'responsive-phone320-chat-200',
    size: GallerySize.phone320,
    textScale: 2.0,
    theme: 'night',
  );
  await g.shoot(
    'responsive-phone320-settings',
    size: GallerySize.phone320,
    theme: 'day',
    prepare: (s) async {
      s.ctrl.settingsController.openSettings(SettingsTab.providers);
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'responsive-phone320-sidebar',
    size: GallerySize.phone320,
    theme: 'day',
    fixtures: (gw) => gw.seedProject(),
    prepare: (s) => s.openPhoneDrawer(),
  );
  await g.shoot(
    'responsive-phone320-composer-tools',
    size: GallerySize.phone320,
    prepare: (s) async {
      await s.openComposerTray();
      await s.tap(find.byType(ComposerAddControl));
      await s.tap(find.byKey(const Key('composer_add_tools')));
    },
  );
}

Future<void> _shootNarrowSplit760(GalleryShooter g) async {
  await g.shoot(
    'responsive-narrow-split-chat',
    size: GallerySize.narrowSplit,
    theme: 'day',
  );
  await g.shoot(
    'responsive-narrow-split-settings',
    size: GallerySize.narrowSplit,
    theme: 'sepia',
    fixtures: seedMultiKeyProvider,
    prepare: (s) async {
      s.ctrl.settingsController.openSettings(SettingsTab.providers);
      await s.tester.pumpAndSettle();
    },
  );
}

Future<void> _shootRtlPopoversModalsSettings(GalleryShooter g) async {
  await g.shoot(
    'rtl-popover-composer-tools-ar',
    locale: 'ar',
    prepare: (s) async {
      await s.tap(find.byType(ComposerAddControl));
      await s.tap(find.byKey(const Key('composer_add_tools')));
    },
  );
  await g.shoot(
    'rtl-popover-model-picker-ar',
    locale: 'ar',
    fixtures: seedExtraGalleryProviders,
    prepare: (s) => s.tap(find.byKey(const Key('composer_model_switcher'))),
  );
  await g.shoot(
    'rtl-popover-context-gauge-ar',
    locale: 'ar',
    theme: 'sepia',
    fixtures: seedContextAndSkills,
    prepare: (s) => s.ctrl.memoryCronController
        .refreshMemorySkillsAndCron()
        .then((_) => s.tap(find.byType(ContextGaugeRing))),
  );
  await g.shoot(
    'rtl-modal-command-palette-ar',
    locale: 'ar',
    prepare: (s) async {
      s.ctrl.settingsController.toggleCommandPalette();
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'rtl-modal-global-search-ar',
    locale: 'ar',
    fixtures: seedGallerySearchHits,
    prepare: (s) async {
      s.ctrl.settingsController.openGlobalSearch();
      await s.tester.pumpAndSettle();
      final field = find.byType(EditableText).first;
      await s.tester.enterText(field, 'WAL');
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'rtl-inline-branch-compare-ar',
    locale: 'ar',
    prepare: (s) async {
      s.ctrl.branchCompareController.toggleLatestForkCompare();
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'rtl-settings-providers-desktop-ar',
    locale: 'ar',
    fixtures: seedMultiKeyProvider,
    prepare: (s) async {
      s.ctrl.settingsController.openSettings(SettingsTab.providers);
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'rtl-settings-appearance-desktop-ar',
    locale: 'ar',
    theme: 'night',
    prepare: (s) async {
      s.ctrl.settingsController.openSettings(SettingsTab.appearance);
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'rtl-settings-agent-mcp-desktop-ar',
    locale: 'ar',
    fixtures: seedMcpGalleryServers,
    prepare: (s) async {
      await s.ctrl.libraryController.ensureLibraryLoaded();
      s.ctrl.settingsController.openSettingsAt(
        SettingsTab.agent,
        sectionKey: 'mcp',
      );
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'rtl-settings-default-models-stt-ar',
    locale: 'ar',
    fixtures: seedGalleryLocalSttStatus,
    prepare: (s) async {
      s.ctrl.settingsController.openSettings(SettingsTab.defaultModels);
      await s.tester.pumpAndSettle();
      final stt = find.byType(LocalSttSettingsSection);
      if (stt.evaluate().isNotEmpty) {
        await s.tester.ensureVisible(stt.first);
        await s.tester.pumpAndSettle();
      }
    },
  );
}

Future<void> _shootFullAppHighContrast(GalleryShooter g) async {
  await g.shoot('hc-chat-day-desktop', theme: 'day', highContrast: true);
  await g.shoot('hc-chat-night-desktop', theme: 'night', highContrast: true);
  await g.shoot(
    'hc-settings-day-desktop',
    theme: 'day',
    highContrast: true,
    prepare: (s) async {
      s.ctrl.settingsController.openSettings(SettingsTab.appearance);
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'hc-settings-night-desktop',
    theme: 'night',
    highContrast: true,
    fixtures: seedMultiKeyProvider,
    prepare: (s) async {
      s.ctrl.settingsController.openSettings(SettingsTab.providers);
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'hc-chat-day-phone',
    size: GallerySize.phone,
    theme: 'day',
    highContrast: true,
  );
}
