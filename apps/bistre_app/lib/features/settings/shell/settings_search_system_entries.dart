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
final List<SettingsSearchEntry> kSystemSearchEntries =
    List<SettingsSearchEntry>.unmodifiable(<SettingsSearchEntry>[
      ...buildSearchEntries(_t, 'budget', const [
        ('trust.unlimited', L10nKey.settingsBudgetUnlimitedToggle),
        ('trust.custom_amount', L10nKey.settingsBudgetCustomAmount),
      ]),
      ...buildSearchEntries(_t, 'prices', const [
        ('trust.prices', L10nKey.settingsPricesHeading),
        ('trust.prices_auto_refresh', L10nKey.settingsPricesAutoRefresh),
      ]),
      ...buildSearchEntries(_t, 'privacy', const [
        ('trust.stateless', L10nKey.settingsTrustStateless),
        ('trust.mask_titles', L10nKey.settingsTrustMaskTitles),
      ]),
      ...buildSearchEntries(_t, 'preset', const [
        ('trust.preset', L10nKey.settingsTrustPresetRowLabel),
      ]),
      ...buildSearchEntries(_g, 'agent', const [
        ('agent.persistent_mode', L10nKey.settingsAgentPersistentMode),
        ('agent.workspace_dir', L10nKey.settingsAgentWorkspaceDir),
        ('agent.permissions', L10nKey.settingsAgentPermissionsTitle),
      ]),
      ...buildSearchEntries(_g, 'mcp', const [
        ('agent.mcp', L10nKey.settingsAgentMcpTitle),
      ]),
      ...buildSearchEntries(_g, 'mcp', const [
        ('agent.mcp.registry', L10nKey.settingsAgentMcpRegistryOpen),
      ], disclosureId: _mr),
      ...buildSearchEntries(_g, 'agent', const [
        ('agent.web_search', L10nKey.settingsAgentWebSearch),
      ]),
      ...buildSearchEntries(_g, 'sleep', const [
        ('agent.keep_awake', L10nKey.settingsSleepKeepAwake),
      ]),
      ...buildSearchEntries(_g, 'sleep', const [
        ('agent.windows_battery', L10nKey.settingsSleepWindowsBattery),
      ], platform: _win),
      ...buildSearchEntries(_g, 'sleep', const [
        ('agent.unattended_policy', L10nKey.settingsSleepUnattendedPolicy),
      ]),
      ...buildSearchEntries(_g, 'sleep', const [
        ('agent.computer_use', L10nKey.settingsAgentComputerUse),
      ], platform: _dnw),
      ...buildSearchEntries(_g, 'sleep', const [
        ('agent.phone_use', L10nKey.settingsAgentPhoneUse),
        ('agent.android_keep_ready', L10nKey.settingsSleepAndroidKeepReady),
        ('agent.android_battery', L10nKey.settingsSleepAndroidBattery),
      ], platform: _and),
      ...buildSearchEntries(_g, 'agent', const [
        ('agent.termux', L10nKey.settingsAgentTermuxTitle),
      ], platform: _and),
      ...buildSearchEntries(_g, 'memory', const [
        ('agent.memory', L10nKey.memoryTitle),
        ('agent.automations', L10nKey.automationsTitle),
        ('agent.skills', L10nKey.skillsTitle),
        ('agent.app_skills', L10nKey.skillsAppTitle),
      ]),
      ...buildSearchEntries(_s, 'updates', const [
        ('updates.current_version', L10nKey.settingsOtaCurrentVersion),
        ('updates.auto_check', L10nKey.settingsOtaAutoCheck),
        ('updates.channel', L10nKey.settingsOtaChannel),
        ('updates.feed_url', L10nKey.settingsOtaFeedUrl),
      ]),
      ...buildSearchEntries(_s, 'storage', const [
        ('updates.export_chats', L10nKey.settingsStorageChatsDataLabel),
        ('updates.export_settings', L10nKey.settingsStorageSettingsDataLabel),
        ('updates.data_dir', L10nKey.settingsStorageDataDir),
        ('updates.db_size', L10nKey.settingsStorageDbSize),
        ('updates.reset_settings', L10nKey.settingsStorageResetSettings),
        ('updates.erase_all', L10nKey.settingsStorageEraseAll),
        ('updates.diagnostic_log', L10nKey.settingsStorageAppLogTitle),
      ]),
      ...buildSearchEntries(_s, 'storage', const [
        ('updates.diagnostic_log_clear', L10nKey.settingsStorageAppLogClear),
      ], disclosureId: _dl),
      ...buildSearchEntries(_s, 'storage', const [
        ('updates.file_manager', L10nKey.settingsStorageFileManagerTitle),
        ('updates.sync', L10nKey.settingsSyncTitle),
      ]),
    ]);
