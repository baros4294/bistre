import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search_registry.dart';

const _t = SettingsTab.trust;
const _g = SettingsTab.agent;
const _s = SettingsTab.updates;
const _mr = SettingsDisclosureIds.mcpRegistry;
const _dl = SettingsDisclosureIds.diagnosticLog;
const _dnw = SettingsSearchPlatform.desktopNonWayland;
const _win = SettingsSearchPlatform.windows;
const _and = SettingsSearchPlatform.android;

/// Search registry entries for Safety & Budget, Agent/Tools/Memory, and Updates & Storage.
const List<SettingsSearchEntry> kSystemSearchEntries = <SettingsSearchEntry>[
  // 5. Safety & Budget
  SettingsSearchEntry(
    _t,
    'budget',
    'trust.unlimited',
    L10nKey.settingsBudgetUnlimitedToggle,
  ),
  SettingsSearchEntry(
    _t,
    'budget',
    'trust.custom_amount',
    L10nKey.settingsBudgetCustomAmount,
  ),
  SettingsSearchEntry(
    _t,
    'prices',
    'trust.prices',
    L10nKey.settingsPricesHeading,
  ),
  SettingsSearchEntry(
    _t,
    'prices',
    'trust.prices_auto_refresh',
    L10nKey.settingsPricesAutoRefresh,
    descriptionKey: L10nKey.settingsPricesAutoRefreshHint,
  ),
  SettingsSearchEntry(
    _t,
    'privacy',
    'trust.stateless',
    L10nKey.settingsTrustStateless,
    descriptionKey: L10nKey.settingsTrustStatelessHint,
  ),
  SettingsSearchEntry(
    _t,
    'privacy',
    'trust.mask_titles',
    L10nKey.settingsTrustMaskTitles,
    descriptionKey: L10nKey.settingsTrustMaskTitlesHint,
  ),
  SettingsSearchEntry(
    _t,
    'preset',
    'trust.preset',
    L10nKey.settingsTrustPresetRowLabel,
  ),
  // 6. Agent, Tools & Memory
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.persistent_mode',
    L10nKey.settingsAgentPersistentMode,
    descriptionKey: L10nKey.settingsAgentPersistentModeHint,
  ),
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.workspace_dir',
    L10nKey.settingsAgentWorkspaceDir,
  ),
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.permissions',
    L10nKey.settingsAgentPermissionsTitle,
  ),
  SettingsSearchEntry(_g, 'mcp', 'agent.mcp', L10nKey.settingsAgentMcpTitle),
  SettingsSearchEntry(
    _g,
    'mcp',
    'agent.mcp.registry',
    L10nKey.settingsAgentMcpRegistryOpen,
    disclosureId: _mr,
  ),
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.web_search',
    L10nKey.settingsAgentWebSearch,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.keep_awake',
    L10nKey.settingsSleepKeepAwake,
    descriptionKey: L10nKey.settingsSleepSectionSubtitle,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.windows_battery',
    L10nKey.settingsSleepWindowsBattery,
    descriptionKey: L10nKey.settingsSleepWindowsBatteryDesc,
    platform: _win,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.unattended_policy',
    L10nKey.settingsSleepUnattendedPolicy,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.computer_use',
    L10nKey.settingsAgentComputerUse,
    descriptionKey: L10nKey.settingsAgentComputerUseHint,
    platform: _dnw,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.phone_use',
    L10nKey.settingsAgentPhoneUse,
    descriptionKey: L10nKey.settingsAgentPhoneUseHint,
    platform: _and,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.android_keep_ready',
    L10nKey.settingsSleepAndroidKeepReady,
    descriptionKey: L10nKey.settingsSleepAndroidKeepReadyDesc,
    platform: _and,
  ),
  SettingsSearchEntry(
    _g,
    'sleep',
    'agent.android_battery',
    L10nKey.settingsSleepAndroidBattery,
    platform: _and,
  ),
  SettingsSearchEntry(
    _g,
    'agent',
    'agent.termux',
    L10nKey.settingsAgentTermuxTitle,
    platform: _and,
  ),
  SettingsSearchEntry(_g, 'memory', 'agent.memory', L10nKey.memoryTitle),
  SettingsSearchEntry(
    _g,
    'memory',
    'agent.automations',
    L10nKey.automationsTitle,
  ),
  SettingsSearchEntry(_g, 'memory', 'agent.skills', L10nKey.skillsTitle),
  SettingsSearchEntry(
    _g,
    'memory',
    'agent.app_skills',
    L10nKey.skillsAppTitle,
    descriptionKey: L10nKey.skillsAppHint,
  ),
  // 7. Updates & Storage
  SettingsSearchEntry(
    _s,
    'updates',
    'updates.current_version',
    L10nKey.settingsOtaCurrentVersion,
    descriptionKey: L10nKey.settingsOtaSectionSubtitle,
  ),
  SettingsSearchEntry(
    _s,
    'updates',
    'updates.auto_check',
    L10nKey.settingsOtaAutoCheck,
  ),
  SettingsSearchEntry(
    _s,
    'updates',
    'updates.channel',
    L10nKey.settingsOtaChannel,
  ),
  SettingsSearchEntry(
    _s,
    'updates',
    'updates.feed_url',
    L10nKey.settingsOtaFeedUrl,
    descriptionKey: L10nKey.settingsOtaRepoHint,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.export_chats',
    L10nKey.settingsStorageChatsDataLabel,
    descriptionKey: L10nKey.settingsStorageExportImportHint,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.export_settings',
    L10nKey.settingsStorageSettingsDataLabel,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.data_dir',
    L10nKey.settingsStorageDataDir,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.db_size',
    L10nKey.settingsStorageDbSize,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.reset_settings',
    L10nKey.settingsStorageResetSettings,
    descriptionKey: L10nKey.settingsStorageResetSettingsHint,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.erase_all',
    L10nKey.settingsStorageEraseAll,
    descriptionKey: L10nKey.settingsStorageEraseHint,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.diagnostic_log',
    L10nKey.settingsStorageAppLogTitle,
    descriptionKey: L10nKey.settingsStorageAppLogHint,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.diagnostic_log_clear',
    L10nKey.settingsStorageAppLogClear,
    disclosureId: _dl,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.file_manager',
    L10nKey.settingsStorageFileManagerTitle,
  ),
  SettingsSearchEntry(
    _s,
    'storage',
    'updates.sync',
    L10nKey.settingsSyncTitle,
    descriptionKey: L10nKey.settingsSyncSubtitle,
  ),
];
