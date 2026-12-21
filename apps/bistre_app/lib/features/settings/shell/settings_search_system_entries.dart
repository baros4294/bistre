import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search_registry.dart';

typedef _E = SettingsSearchEntry;
typedef _K = L10nKey;
const _t = SettingsTab.trust;
const _g = SettingsTab.agent;
const _s = SettingsTab.updates;
const _mr = SettingsDisclosureIds.mcpRegistry;
const _dl = SettingsDisclosureIds.diagnosticLog;
const _dnw = SettingsSearchPlatform.desktopNonWayland;
const _win = SettingsSearchPlatform.windows;
const _and = SettingsSearchPlatform.android;

/// Search registry entries for Safety & Budget, Agent/Tools/Memory, and Updates & Storage.
const List<SettingsSearchEntry> kSystemSearchEntries = [
  // 5. Safety & Budget
  _E(_t, 'budget', 'trust.unlimited', _K.settingsBudgetUnlimitedToggle),
  _E(_t, 'budget', 'trust.custom_amount', _K.settingsBudgetCustomAmount),
  _E(_t, 'prices', 'trust.prices', _K.settingsPricesHeading),
  _E(
    _t,
    'prices',
    'trust.prices_auto_refresh',
    _K.settingsPricesAutoRefresh,
    descriptionKey: _K.settingsPricesAutoRefreshHint,
  ),
  _E(
    _t,
    'privacy',
    'trust.stateless',
    _K.settingsTrustStateless,
    descriptionKey: _K.settingsTrustStatelessHint,
  ),
  _E(
    _t,
    'privacy',
    'trust.mask_titles',
    _K.settingsTrustMaskTitles,
    descriptionKey: _K.settingsTrustMaskTitlesHint,
  ),
  _E(_t, 'preset', 'trust.preset', _K.settingsTrustPresetRowLabel),
  // 6. Agent, Tools & Memory
  _E(
    _g,
    'agent',
    'agent.persistent_mode',
    _K.settingsAgentPersistentMode,
    descriptionKey: _K.settingsAgentPersistentModeHint,
  ),
  _E(_g, 'agent', 'agent.workspace_dir', _K.settingsAgentWorkspaceDir),
  _E(_g, 'agent', 'agent.permissions', _K.settingsAgentPermissionsTitle),
  _E(_g, 'mcp', 'agent.mcp', _K.settingsAgentMcpTitle),
  _E(
    _g,
    'mcp',
    'agent.mcp.registry',
    _K.settingsAgentMcpRegistryOpen,
    disclosureId: _mr,
  ),
  _E(_g, 'agent', 'agent.web_search', _K.settingsAgentWebSearch),
  _E(
    _g,
    'sleep',
    'agent.keep_awake',
    _K.settingsSleepKeepAwake,
    descriptionKey: _K.settingsSleepSectionSubtitle,
  ),
  _E(
    _g,
    'sleep',
    'agent.windows_battery',
    _K.settingsSleepWindowsBattery,
    descriptionKey: _K.settingsSleepWindowsBatteryDesc,
    platform: _win,
  ),
  _E(_g, 'sleep', 'agent.unattended_policy', _K.settingsSleepUnattendedPolicy),
  _E(
    _g,
    'sleep',
    'agent.computer_use',
    _K.settingsAgentComputerUse,
    descriptionKey: _K.settingsAgentComputerUseHint,
    platform: _dnw,
  ),
  _E(
    _g,
    'sleep',
    'agent.phone_use',
    _K.settingsAgentPhoneUse,
    descriptionKey: _K.settingsAgentPhoneUseHint,
    platform: _and,
  ),
  _E(
    _g,
    'sleep',
    'agent.android_keep_ready',
    _K.settingsSleepAndroidKeepReady,
    descriptionKey: _K.settingsSleepAndroidKeepReadyDesc,
    platform: _and,
  ),
  _E(
    _g,
    'sleep',
    'agent.android_battery',
    _K.settingsSleepAndroidBattery,
    platform: _and,
  ),
  _E(_g, 'agent', 'agent.termux', _K.settingsAgentTermuxTitle, platform: _and),
  _E(_g, 'memory', 'agent.memory', _K.memoryTitle),
  _E(_g, 'memory', 'agent.automations', _K.automationsTitle),
  _E(_g, 'memory', 'agent.skills', _K.skillsTitle),
  _E(
    _g,
    'memory',
    'agent.app_skills',
    _K.skillsAppTitle,
    descriptionKey: _K.skillsAppHint,
  ),
  // 7. Updates & Storage
  _E(
    _s,
    'updates',
    'updates.current_version',
    _K.settingsOtaCurrentVersion,
    descriptionKey: _K.settingsOtaSectionSubtitle,
  ),
  _E(_s, 'updates', 'updates.auto_check', _K.settingsOtaAutoCheck),
  _E(_s, 'updates', 'updates.channel', _K.settingsOtaChannel),
  _E(
    _s,
    'updates',
    'updates.feed_url',
    _K.settingsOtaFeedUrl,
    descriptionKey: _K.settingsOtaRepoHint,
  ),
  _E(
    _s,
    'storage',
    'updates.export_chats',
    _K.settingsStorageChatsDataLabel,
    descriptionKey: _K.settingsStorageExportImportHint,
  ),
  _E(
    _s,
    'storage',
    'updates.export_settings',
    _K.settingsStorageSettingsDataLabel,
  ),
  _E(_s, 'storage', 'updates.data_dir', _K.settingsStorageDataDir),
  _E(_s, 'storage', 'updates.db_size', _K.settingsStorageDbSize),
  _E(
    _s,
    'storage',
    'updates.reset_settings',
    _K.settingsStorageResetSettings,
    descriptionKey: _K.settingsStorageResetSettingsHint,
  ),
  _E(
    _s,
    'storage',
    'updates.erase_all',
    _K.settingsStorageEraseAll,
    descriptionKey: _K.settingsStorageEraseHint,
  ),
  _E(
    _s,
    'storage',
    'updates.diagnostic_log',
    _K.settingsStorageAppLogTitle,
    descriptionKey: _K.settingsStorageAppLogHint,
  ),
  _E(
    _s,
    'storage',
    'updates.diagnostic_log_clear',
    _K.settingsStorageAppLogClear,
    disclosureId: _dl,
  ),
  _E(_s, 'storage', 'updates.file_manager', _K.settingsStorageFileManagerTitle),
  _E(
    _s,
    'storage',
    'updates.sync',
    _K.settingsSyncTitle,
    descriptionKey: _K.settingsSyncSubtitle,
  ),
];
