import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'stores/thread_workspace_helpers.dart';

/// Manages assistants (selection, CRUD, greetings) and per-assistant tool
/// overrides including effective trust preset and web search endpoint.
class AssistantCatalogController {
  AssistantCatalogController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  CatalogStore get _cat => _folio.catalog;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  EngineAssistant? _assistantById(String id) =>
      _cat.assistants.where((a) => a.id == id).firstOrNull;

  Future<void> _reloadAssistants() async =>
      _cat.assistants = await _gw.listAssistants();

  Future<void> selectAssistant(String assistantId) async {
    _cat.activeAssistantId = assistantId;
    final assistant = _assistantById(assistantId);
    final active = _ts.activeThread;
    if (active != null && assistant != null) {
      if (_prefs.uiPrefs.newChatOnAssistantSwitch &&
          active.assistantId != assistantId &&
          _folio.visibleBranchNodes.isNotEmpty) {
        return _folio.createNewFolio(assistantId: assistantId);
      }
      try {
        final updated = await _gw.updateThread(
          threadId: active.id,
          assistantId: assistant.id,
        );
        if (_ses.disposed) return;
        _ts.upsertThread(updated);
      } catch (e) {
        _ses.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      }
    }
    _folio.notify(
      StoreMask.provider |
          StoreMask.thread |
          StoreMask.session |
          _folio.settingsController.dismissSettingsForChatMask(),
    );
  }

  Future<bool> createCustomAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String iconSlug = '',
    String defaultProviderId = '',
    String defaultModelId = '',
    int? temperatureMilli,
    int? maxOutputTokens,
    int? topPMilli,
    AssistantToolConfig? toolConfig,
  }) async {
    if (name.trim().isEmpty) return false;
    return _folio.guardBool(() async {
      final created = await _gw.createAssistant(
        name: name.trim(),
        roleSubtitle: roleSubtitle.trim(),
        systemPrompt: systemPrompt.trim(),
        defaultMode: 'act',
        badgeCode: '',
      );
      if ((iconSlug + defaultProviderId + defaultModelId).isNotEmpty ||
          (temperatureMilli ?? maxOutputTokens ?? topPMilli) != null) {
        await _gw.updateAssistant(
          assistantId: created.id,
          iconSlug: iconSlug,
          defaultProviderId: defaultProviderId,
          defaultModelId: defaultModelId,
          temperatureMilli: temperatureMilli,
          maxOutputTokens: maxOutputTokens,
          topPMilli: topPMilli,
        );
      }
      if (toolConfig != null && toolConfig.hasCustomOverrides) {
        await saveAssistantTools(created.id, toolConfig);
      }
      await _reloadAssistants();
      await selectAssistant(created.id);
      if (defaultProviderId.trim().isNotEmpty &&
          defaultModelId.trim().isNotEmpty) {
        unawaited(
          _folio.modelCatalogController.autoFillModelFromCatalog(
            defaultProviderId,
            defaultModelId,
          ),
        );
      }
      _folio.showToast(L10nKey.toastAssistantCreated);
    });
  }

  Future<bool> updateAssistant({
    required String assistantId,
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    String? iconSlug,
    String? defaultProviderId,
    String? defaultModelId,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
    AssistantToolConfig? toolConfig,
  }) async {
    if (name.trim().isEmpty) return false;
    return _folio.guardBool(() async {
      await _gw.updateAssistant(
        assistantId: assistantId,
        name: name.trim(),
        roleSubtitle: roleSubtitle.trim(),
        systemPrompt: systemPrompt.trim(),
        iconSlug: iconSlug,
        defaultProviderId: defaultProviderId,
        defaultModelId: defaultModelId,
        temperatureMilli: temperatureMilli,
        clearTemperature: clearTemperature,
        maxOutputTokens: maxOutputTokens,
        clearMaxOutputTokens: clearMaxOutputTokens,
        topPMilli: topPMilli,
        clearTopP: clearTopP,
      );
      if (toolConfig != null) {
        await saveAssistantTools(assistantId, toolConfig);
      }
      await _reloadAssistants();
      final pid = defaultProviderId?.trim() ?? '';
      final mid = defaultModelId?.trim() ?? '';
      if (pid.isNotEmpty && mid.isNotEmpty) {
        unawaited(
          _folio.modelCatalogController.autoFillModelFromCatalog(pid, mid),
        );
      }
      _folio.showToast(L10nKey.toastAssistantUpdated);
      _folio.notify(StoreMask.provider);
    });
  }

  Future<bool> duplicateAssistant(String assistantId, String name) async =>
      switch (_assistantById(assistantId)) {
        final s? => createCustomAssistant(
          name: name,
          roleSubtitle: s.roleSubtitle,
          systemPrompt: s.systemPrompt,
          iconSlug: s.iconSlug,
          defaultProviderId: s.defaultProviderId,
          defaultModelId: s.defaultModelId,
          temperatureMilli: s.temperatureMilli,
          maxOutputTokens: s.maxOutputTokens,
          topPMilli: s.topPMilli,
        ),
        null => false,
      };

  Future<bool> deleteAssistant(String assistantId) => _folio.guardBool(
    () async {
      await _gw.deleteAssistant(assistantId);
      _cat.assistantTools.remove(assistantId);
      await _reloadAssistants();
      _ts.threads = await _gw.listThreads();
      _ts.syncActiveThreadFromList();
      final fallbackId = _cat.assistants.firstOrNull?.id ?? 'default_assistant';
      final activeThreadAssistant = _ts.activeThread?.assistantId;
      if (_cat.activeAssistantId == assistantId ||
          !_cat.assistants.any((a) => a.id == _cat.activeAssistantId)) {
        _cat.activeAssistantId =
            (activeThreadAssistant != null &&
                _cat.assistants.any((a) => a.id == activeThreadAssistant))
            ? activeThreadAssistant
            : fallbackId;
      }
      _folio.showToast(L10nKey.toastAssistantDeleted);
      _folio.notify(StoreMask.provider | StoreMask.thread);
    },
  );

  Future<void> setAssistantGreeting(String assistantId, String text) =>
      _folio.guardVoid(
        () => _gw.setKvMeta('$kGreetingKvPrefix$assistantId', text.trim()),
      );

  AssistantToolConfig assistantToolsFor(String assistantId) =>
      _cat.assistantTools[assistantId] ?? AssistantToolConfig.empty;

  AssistantToolConfig get activeAssistantTools {
    final id = _folio.activeAssistant?.id ?? '';
    return id.isEmpty ? AssistantToolConfig.empty : assistantToolsFor(id);
  }

  bool get activeAssistantHasToolOverrides =>
      activeAssistantTools.hasCustomOverrides;

  String get effectiveTrustPreset =>
      activeAssistantTools.trustPreset ?? _prefs.settings.trustPreset;

  String get effectiveWebSearchEndpoint =>
      activeAssistantTools.webSearchEndpoint ?? _cat.webSearchEndpoint;

  void _setAssistantToolsEntry(String id, AssistantToolConfig? config) =>
      config == null || config.isEmpty
      ? _cat.assistantTools.remove(id)
      : _cat.assistantTools[id] = config;

  Future<void> loadAllAssistantTools() => runBoundedConcurrency<String>(
    <String>[for (final a in _cat.assistants) a.id],
    (assistantId) => _folio.nonFatalVoid('load_assistant_tools', () async {
      if (_ses.disposed) return;
      final raw = await _gw.getKvMeta(
        '${AssistantToolConfig.kvPrefix}$assistantId',
      );
      if (_ses.disposed) return;
      _setAssistantToolsEntry(assistantId, AssistantToolConfig.decodeWire(raw));
    }),
  );

  Future<void> saveAssistantTools(
    String assistantId,
    AssistantToolConfig config,
  ) async {
    final cleanId = assistantId.trim();
    if (cleanId.isEmpty) return;
    final prev = _cat.assistantTools[cleanId];
    _setAssistantToolsEntry(cleanId, config);
    _folio.notify(StoreMask.catalogComposer);
    final ok = await persistControllerKv(
      _folio,
      '${AssistantToolConfig.kvPrefix}$cleanId',
      config.isEmpty ? '' : config.encodeWire(),
      revert: () {
        if (config.isEmpty
            ? !_cat.assistantTools.containsKey(cleanId)
            : identical(_cat.assistantTools[cleanId], config)) {
          _setAssistantToolsEntry(cleanId, prev);
        }
      },
    );
    if (ok && !_ses.disposed) _folio.invalidateContextUsage();
  }

  Future<void> setEffectiveTrustPreset(String preset) {
    final asst = _folio.activeAssistant;
    return asst != null && activeAssistantHasToolOverrides
        ? saveAssistantTools(
            asst.id,
            activeAssistantTools.copyWith(trustPreset: preset),
          )
        : _folio.applySettingMutation(
            EngineSettingMutation.textValue('trust_preset', preset),
            quiet: true,
          );
  }

  Future<void> setEffectiveWebSearchEndpoint(String endpoint) async {
    final clean = endpoint.trim();
    final needTrust = clean.isNotEmpty && effectiveTrustPreset == 'off';
    final asst = _folio.activeAssistant;
    if (asst != null && activeAssistantHasToolOverrides) {
      return saveAssistantTools(
        asst.id,
        activeAssistantTools.copyWith(
          webSearchEndpoint: clean,
          trustPreset: needTrust
              ? 'guided_craft'
              : activeAssistantTools.trustPreset,
        ),
      );
    }
    if (needTrust) {
      await _folio.applySettingMutation(
        const EngineSettingMutation.textValue('trust_preset', 'guided_craft'),
        quiet: true,
      );
    }
    await setWebSearchEndpoint(clean);
  }

  Future<void> setWebSearchEndpoint(String url) =>
      persistWebSearchEndpoint(_folio, url);
}
