/// Settings tab and sub-tab gallery scenes (including hidden `mcp`, `memory`,
/// `profile`, `storage`, and `sync` sub-tabs) for `gallery_test.dart`.
library;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/settings/providers/local_stt_settings_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'support/gallery_gateway.dart';
import 'support/gallery_scenes.dart';

/// Captures all Settings tab and sub-tab scenes.
Future<void> shootSettingsGalleryScenes(GalleryShooter g) async {
  await g.shoot(
    'settings-providers',
    fixtures: seedMultiKeyProvider,
    prepare: (s) => _openTab(s, SettingsTab.providers),
  );
  await g.shoot(
    'settings-default-models-stt',
    fixtures: seedGalleryLocalSttStatus,
    prepare: (s) async {
      await _openTab(s, SettingsTab.defaultModels);
      final stt = find.byType(LocalSttSettingsSection);
      if (stt.evaluate().isNotEmpty) {
        await s.tester.ensureVisible(stt.first);
        await s.tester.pumpAndSettle();
      }
    },
  );
  await g.shoot(
    'settings-appearance-desktop-200',
    theme: 'night',
    textScale: 2.0,
    prepare: (s) => _openTab(s, SettingsTab.appearance),
  );
  await g.shoot(
    'settings-appearance-phone-200',
    size: GallerySize.phone,
    textScale: 2.0,
    theme: 'day',
    prepare: (s) => _openTab(s, SettingsTab.appearance),
  );
  await g.shoot(
    'settings-appearance-profile',
    theme: 'sepia',
    prepare: (s) => _openTab(s, SettingsTab.general),
  );
  await g.shoot(
    'settings-trust-capped',
    prepare: (s) async {
      await s.ctrl.applySettingMutation(
        const EngineSettingMutation.intValue(
          'wallet_daily_ceiling_micros',
          5000000,
        ),
        quiet: true,
      );
      await _openTab(s, SettingsTab.trust);
    },
  );
  await g.shoot(
    'settings-agent',
    fixtures: seedContextAndSkills,
    prepare: (s) async {
      await (
        s.ctrl.threadWorkspaceController.setWorkspaceRootPath(
          '/workspace/bistre',
        ),
        s.ctrl.libraryController.ensureLibraryLoaded(),
      ).wait;
      await s.ctrl.memoryCronController.refreshMemorySkillsAndCron();
      await _openTab(s, SettingsTab.agent);
    },
  );
  await g.shoot(
    'settings-agent-mcp',
    fixtures: seedMcpGalleryServers,
    prepare: (s) async {
      await s.ctrl.libraryController.ensureLibraryLoaded();
      await _openSubTab(s, SettingsTab.agent, 'mcp');
    },
  );
  await g.shoot(
    'settings-agent-background',
    prepare: (s) => _openSubTab(s, SettingsTab.agent, 'sleep'),
  );
  await g.shoot(
    'settings-agent-memory',
    fixtures: seedContextAndSkills,
    prepare: (s) async {
      await s.ctrl.libraryController.ensureLibraryLoaded();
      await s.ctrl.memoryCronController.refreshMemorySkillsAndCron();
      await _openSubTab(s, SettingsTab.agent, 'memory');
    },
  );
  await g.shoot(
    'settings-agent-schedules',
    fixtures: seedContextAndSkills,
    prepare: (s) async {
      await s.ctrl.libraryController.ensureLibraryLoaded();
      await s.ctrl.memoryCronController.refreshMemorySkillsAndCron();
      await _openSubTab(s, SettingsTab.agent, 'schedules');
    },
  );
  await g.shoot(
    'settings-updates',
    theme: 'day',
    prepare: (s) => _openSubTab(s, SettingsTab.data, 'updates'),
  );
  await g.shoot(
    'settings-updates-storage',
    theme: 'day',
    prepare: (s) => _openSubTab(s, SettingsTab.data, 'storage'),
  );
}

/// Seeds deterministic 3-model offline STT status for Default Models gallery scenes.
void seedGalleryLocalSttStatus(GalleryGateway gw) {
  gw.on<EngineLocalSttStatus>(
    'localSttStatus',
    (_) => const EngineLocalSttStatus(
      selectedModelId: 'whisper-tiny',
      activeLoadedModelId: 'whisper-tiny',
      totalDiskBytes: 32177911,
      models: <EngineLocalSttModel>[
        EngineLocalSttModel(
          id: 'whisper-tiny',
          tier: EngineLocalSttTier.fast,
          displayLabel: 'Whisper Tiny (Q5_1)',
          sizeBytes: 32177911,
          installedBytes: 32177911,
          state: EngineLocalSttInstallState.installed,
        ),
        EngineLocalSttModel(
          id: 'whisper-base',
          tier: EngineLocalSttTier.balanced,
          displayLabel: 'Whisper Base (Q5_1)',
          sizeBytes: 59707625,
          state: EngineLocalSttInstallState.notInstalled,
        ),
        EngineLocalSttModel(
          id: 'whisper-small',
          tier: EngineLocalSttTier.highAccuracy,
          displayLabel: 'Whisper Small (Q5_1)',
          sizeBytes: 190085487,
          state: EngineLocalSttInstallState.notInstalled,
        ),
      ],
    ),
  );
}

/// Seeds sample MCP servers for Settings > Agent > MCP scenes.
void seedMcpGalleryServers(GalleryGateway gw) {
  gw.on<List<EngineMcpServerConfig>>(
    'listMcpServers',
    (_) => const <EngineMcpServerConfig>[
      EngineMcpServerConfig(
        id: 'mcp-sqlite',
        name: 'SQLite Inspector',
        transport: 'stdio',
        command: 'npx',
        args: <String>['-y', '@modelcontextprotocol/server-sqlite', 'app.db'],
      ),
      EngineMcpServerConfig(
        id: 'mcp-docs',
        name: 'Internal Docs',
        transport: 'http',
        url: 'https://mcp.internal.example.com/v1',
        enabled: false,
      ),
    ],
  );
}

Future<void> _openTab(GalleryScene s, SettingsTab tab) async {
  s.ctrl.settingsController.openSettings(tab);
  await s.tester.pumpAndSettle();
}

Future<void> _openSubTab(
  GalleryScene s,
  SettingsTab tab,
  String sectionKey,
) async {
  s.ctrl.settingsController.openSettingsAt(tab, sectionKey: sectionKey);
  await s.tester.pumpAndSettle();
}
