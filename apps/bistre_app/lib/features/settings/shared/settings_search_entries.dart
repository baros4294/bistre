import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search.dart' show SettingsDisclosureIds, SettingsSearchEntry;

const _gen = SettingsTab.general;
const _app = SettingsTab.appearance;
const _prv = SettingsTab.providers;
const _dm = SettingsTab.defaultModels;
const _tru = SettingsTab.trust;
const _agt = SettingsTab.agent;
const _dat = SettingsTab.data;

SettingsSearchEntry _ui(
  SettingsTab tab,
  String sec,
  String anchor,
  L10nKey label, {
  L10nKey? desc,
  String? disc,
  EngineSettingPlatform platform = EngineSettingPlatform.all,
}) => SettingsSearchEntry(
  tab: tab,
  sectionKey: sec,
  anchorKey: anchor,
  labelL10nKey: label,
  descriptionL10nKey: desc,
  disclosureId: disc,
  platform: platform,
);

const _plainUiGroups = <(SettingsTab, String, List<(String, L10nKey)>)>[
  (
    _gen,
    'general',
    [('appearance.profile_avatar', L10nKey.settingsProfileAvatar)],
  ),
  (_gen, 'shortcuts', [('appearance.shortcuts', L10nKey.settingsTabShortcuts)]),
  (
    _app,
    'appearance',
    [
      ('appearance.prose_font', L10nKey.settingsAppearanceProseFont),
      ('appearance.mono_font', L10nKey.settingsAppearanceMonoFont),
      (
        'appearance.custom_surfaces',
        L10nKey.settingsAppearanceCustomizeSurfaces,
      ),
    ],
  ),
  (
    _app,
    'custom_surfaces',
    [('appearance.prefs.syntax_theme', L10nKey.settingsPrefsSyntaxTheme)],
  ),
  (
    _prv,
    'provider',
    [
      ('providers.enabled', L10nKey.providerEnabledToggle),
      ('providers.name', L10nKey.providerFieldName),
      ('providers.base_url', L10nKey.providerFieldBaseUrl),
      ('providers.model', L10nKey.providerFieldModel),
    ],
  ),
  (
    _dm,
    'default_models',
    [
      ('providers.default_model', L10nKey.settingsAssistantsDefaultModel),
      ('providers.title_prompt', L10nKey.settingsDefaultModelsTitlePrompt),
      ('providers.target_lang', L10nKey.settingsDefaultModelsTargetLang),
      ('providers.speech', L10nKey.settingsDefaultModelsSpeechHeading),
    ],
  ),
  (_tru, 'prices', [('trust.prices', L10nKey.settingsPricesHeading)]),
  (
    _agt,
    'workspace',
    [
      ('agent.workspace_dir', L10nKey.settingsAgentWorkspaceDir),
      ('agent.permissions', L10nKey.settingsAgentPermissionsTitle),
      ('agent.web_search', L10nKey.settingsAgentWebSearch),
    ],
  ),
  (_agt, 'mcp', [('agent.mcp', L10nKey.settingsAgentMcpTitle)]),
  (_agt, 'memory', [('agent.memory', L10nKey.memoryTitle)]),
  (_agt, 'schedules', [('agent.automations', L10nKey.automationsTitle)]),
  (_agt, 'skills', [('agent.skills', L10nKey.skillsTitle)]),
  (
    _dat,
    'storage',
    [
      ('updates.export_settings', L10nKey.settingsStorageSettingsDataLabel),
      ('updates.data_dir', L10nKey.settingsStorageDataDir),
      ('updates.db_size', L10nKey.settingsStorageDbSize),
      ('updates.file_manager', L10nKey.settingsStorageFileManagerTitle),
    ],
  ),
];

const _descUiGroups = <(SettingsTab, String, List<(String, L10nKey, L10nKey)>)>[
  (
    _dm,
    'default_models',
    [
      (
        'providers.default_provider',
        L10nKey.settingsAssistantsDefaultProvider,
        L10nKey.settingsDefaultModelsGlobalHint,
      ),
      (
        'providers.disabled_thinking_levels',
        L10nKey.settingsDefaultModelsThinkingLevelsHeading,
        L10nKey.settingsDefaultModelsThinkingLevelsHint,
      ),
      (
        'providers.history_limit',
        L10nKey.settingsHistoryLimit,
        L10nKey.settingsHistoryLimitHint,
      ),
      (
        'providers.stt',
        L10nKey.settingsDefaultModelsSttHeading,
        L10nKey.settingsDefaultModelsSttHint,
      ),
    ],
  ),
  (
    _agt,
    'skills',
    [('agent.app_skills', L10nKey.skillsAppTitle, L10nKey.skillsAppHint)],
  ),
  (
    _dat,
    'updates',
    [
      (
        'updates.current_version',
        L10nKey.settingsOtaCurrentVersion,
        L10nKey.settingsOtaSectionSubtitle,
      ),
    ],
  ),
  (
    _dat,
    'storage',
    [
      (
        'updates.export_chats',
        L10nKey.settingsStorageChatsDataLabel,
        L10nKey.settingsStorageExportImportHint,
      ),
      (
        'updates.erase_all',
        L10nKey.settingsStorageEraseAll,
        L10nKey.settingsStorageEraseHint,
      ),
      (
        'updates.diagnostic_log',
        L10nKey.settingsStorageAppLogTitle,
        L10nKey.settingsStorageAppLogHint,
      ),
    ],
  ),
];

/// Non-schema UI-only settings controls not projected by Rust `SettingId`.
final List<SettingsSearchEntry> kUiOnlySettingsSearchEntries =
    List.unmodifiable([
      for (final (tab, sec, items) in _plainUiGroups)
        for (final (anchor, label) in items) _ui(tab, sec, anchor, label),
      for (final (tab, sec, items) in _descUiGroups)
        for (final (anchor, label, desc) in items)
          _ui(tab, sec, anchor, label, desc: desc),
      _ui(
        _dm,
        'default_models',
        'providers.local_stt',
        L10nKey.settingsDefaultModelsSttLocalHeading,
        desc: L10nKey.settingsDefaultModelsSttLocalHint,
        platform: EngineSettingPlatform.desktop,
      ),
      _ui(
        _agt,
        'mcp',
        'agent.mcp.registry',
        L10nKey.settingsAgentMcpRegistryOpen,
        disc: SettingsDisclosureIds.mcpRegistry,
      ),
      _ui(
        _agt,
        'sleep',
        'agent.phone_use',
        L10nKey.settingsAgentPhoneUse,
        desc: L10nKey.settingsAgentPhoneUseHint,
        platform: EngineSettingPlatform.android,
      ),
      _ui(
        _agt,
        'sleep',
        'agent.android_battery',
        L10nKey.settingsSleepAndroidBattery,
        platform: EngineSettingPlatform.android,
      ),
      _ui(
        _dat,
        'storage',
        'updates.diagnostic_log_clear',
        L10nKey.settingsStorageAppLogClear,
        disc: SettingsDisclosureIds.diagnosticLog,
      ),
    ]);
