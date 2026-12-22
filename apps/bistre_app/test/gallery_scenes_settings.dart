/// Settings tab and sub-tab gallery scenes (including hidden `mcp`, `memory`,
/// `profile`, `storage`, and `sync` sub-tabs) for `gallery_test.dart`.
library;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';

import 'gallery_sheets.dart' show seedMultiKeyProvider;
import 'gallery_spend_fixture.dart';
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
    'settings-assistants-narrow-640',
    size: GallerySize.narrow640,
    prepare: (s) => _openTab(s, SettingsTab.assistants),
  );
  await g.shoot(
    'settings-projects-editor-phone-ar-200',
    size: GallerySize.phone,
    textScale: 2.0,
    locale: 'ar',
    fixtures: (gw) => gw.seedProject(),
    prepare: (s) async {
      s.ctrl.openProjectSettings('p-novel');
      await s.tester.pumpAndSettle();
    },
  );
  await g.shoot(
    'settings-appearance-desktop-200',
    theme: 'dark_slate',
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
    theme: 'clean_paper',
    prepare: (s) => _openSubTab(s, SettingsTab.appearance, 'profile'),
  );
  await g.shoot(
    'settings-trust-capped',
    fixtures: (gw) => gw.on<EngineWalletSpendBreakdown>(
      'getWalletSpendBreakdown',
      (_) => kGalleryCappedSpendBreakdown,
    ),
    prepare: (s) async {
      await s.ctrl.updateSettings(
        s.ctrl.settings.copyWith(walletDailyCeilingMicros: 5000000),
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
        s.ctrl.setWorkspaceRootPath('/workspace/bistre'),
        s.ctrl.ensureLibraryLoaded(),
      ).wait;
      await s.ctrl.refreshMemorySkillsAndCron();
      await _openTab(s, SettingsTab.agent);
    },
  );
  await g.shoot(
    'settings-agent-mcp',
    fixtures: seedMcpGalleryServers,
    prepare: (s) async {
      await s.ctrl.ensureLibraryLoaded();
      await _openSubTab(s, SettingsTab.agent, 'mcp');
    },
  );
  await g.shoot(
    'settings-agent-memory',
    fixtures: seedContextAndSkills,
    prepare: (s) async {
      await s.ctrl.ensureLibraryLoaded();
      await s.ctrl.refreshMemorySkillsAndCron();
      await _openSubTab(s, SettingsTab.agent, 'memory');
    },
  );
  await g.shoot(
    'settings-updates',
    theme: 'warm_ivory',
    prepare: (s) => _openTab(s, SettingsTab.updates),
  );
  await g.shoot(
    'settings-updates-storage',
    theme: 'warm_ivory',
    prepare: (s) => _openSubTab(s, SettingsTab.updates, 'storage'),
  );
  await g.shoot(
    'settings-updates-sync',
    theme: 'blue_cream',
    prepare: (s) => _openSubTab(s, SettingsTab.updates, 'sync'),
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
  s.ctrl.openSettings(tab);
  await s.tester.pumpAndSettle();
}

Future<void> _openSubTab(
  GalleryScene s,
  SettingsTab tab,
  String sectionKey,
) async {
  s.ctrl.openSettingsAt(tab, sectionKey: sectionKey);
  await s.tester.pumpAndSettle();
}
