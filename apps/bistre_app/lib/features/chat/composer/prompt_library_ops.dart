import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_base.dart';

/// Prompt library read/write operations on [FolioControllerBase].
extension FolioPromptLibraryOps on FolioControllerBase {
  List<EnginePromptTemplate> get allPromptTemplates =>
      catalog.library.promptTemplates;

  List<EnginePromptTemplate> get userPromptTemplates => catalog
      .library
      .promptTemplates
      .where((p) => p.isUserScope && !p.isHidden)
      .toList(growable: false);

  Future<void> ensurePromptsLoaded() async {
    if (catalog.library.promptsLoaded) return;
    await refreshPromptTemplatesOp(this);
  }

  Future<EnginePromptTemplate?> savePromptTemplate(
    EnginePromptTemplate prompt, {
    bool showSavedToast = true,
  }) => savePromptTemplateOp(this, prompt, showSavedToast: showSavedToast);

  Future<bool> deletePromptTemplate(
    String id, {
    bool showDeletedToast = true,
  }) => deletePromptTemplateOp(this, id, showDeletedToast: showDeletedToast);

  Future<bool> setPromptTemplateHidden(String id, {required bool isHidden}) =>
      setPromptTemplateHiddenOp(this, id, isHidden: isHidden);

  Future<EnginePromptTemplate?> duplicatePromptTemplate(
    EnginePromptTemplate source,
  ) => duplicatePromptTemplateOp(this, source);

  Future<void> recordPromptTemplateUsage(String id) =>
      recordPromptTemplateUsageOp(this, id);

  Future<String?> exportPromptTemplatesJson() =>
      exportPromptTemplatesJsonOp(this);

  Future<int?> importPromptTemplatesJson(String rawJson) =>
      importPromptTemplatesJsonOp(this, rawJson);
}

/// Loads all prompt templates (user + system, including hidden built-ins) into catalog state.
Future<void> refreshPromptTemplatesOp(FolioControllerBase ctrl) async {
  try {
    final items = await ctrl.gateway.listPromptTemplates(includeHidden: true);
    if (ctrl.session.disposed) return;
    ctrl.catalog.library
      ..promptsLoaded = true
      ..promptTemplates = List<EnginePromptTemplate>.unmodifiable(items);
    ctrl.notify(StoreMask.catalog);
  } catch (e) {
    ctrl.noteNonFatal('prompt_templates_load', e);
  }
}

/// Saves (creates or updates) a prompt template and refreshes the cached library list.
Future<EnginePromptTemplate?> savePromptTemplateOp(
  FolioControllerBase ctrl,
  EnginePromptTemplate prompt, {
  bool showSavedToast = true,
}) async {
  try {
    final saved = await ctrl.gateway.savePromptTemplate(prompt);
    await refreshPromptTemplatesOp(ctrl);
    if (showSavedToast) {
      ctrl.showToast(L10nKey.toastPresetSaved, tone: ToastTone.ok);
    }
    return saved;
  } catch (e) {
    ctrl.fail(e);
    return null;
  }
}

/// Deletes a custom prompt template by [id] and refreshes the cached library list.
Future<bool> deletePromptTemplateOp(
  FolioControllerBase ctrl,
  String id, {
  bool showDeletedToast = true,
}) async {
  try {
    await ctrl.gateway.deletePromptTemplate(id);
    await refreshPromptTemplatesOp(ctrl);
    if (showDeletedToast) ctrl.showToast(L10nKey.toastDeleted);
    return true;
  } catch (e) {
    ctrl.fail(e);
    return false;
  }
}

/// Hides or unhides a prompt template (used for hiding/restoring built-in starters).
Future<bool> setPromptTemplateHiddenOp(
  FolioControllerBase ctrl,
  String id, {
  required bool isHidden,
}) async {
  try {
    await ctrl.gateway.setPromptTemplateHidden(id, isHidden: isHidden);
    await refreshPromptTemplatesOp(ctrl);
    return true;
  } catch (e) {
    ctrl.fail(e);
    return false;
  }
}

/// Duplicates any prompt template (including built-ins) into a new editable custom copy.
Future<EnginePromptTemplate?> duplicatePromptTemplateOp(
  FolioControllerBase ctrl,
  EnginePromptTemplate source,
) => savePromptTemplateOp(
  ctrl,
  EnginePromptTemplate(
    title: source.title,
    body: source.body,
    tags: source.tags,
    scope: source.scope,
  ),
);

/// Increments the usage counter for [id] without blocking composer insertion.
Future<void> recordPromptTemplateUsageOp(
  FolioControllerBase ctrl,
  String id,
) async {
  try {
    await ctrl.gateway.incrementPromptTemplateUsage(id);
    if (ctrl.session.disposed) return;
    ctrl.catalog.library.promptTemplates =
        List<EnginePromptTemplate>.unmodifiable(<EnginePromptTemplate>[
          for (final p in ctrl.catalog.library.promptTemplates)
            if (p.id == id) p.copyWith(usageCount: p.usageCount + 1) else p,
        ]);
    ctrl.notify(StoreMask.catalog);
  } catch (e) {
    ctrl.noteNonFatal('prompt_usage_bump', e);
  }
}

/// Exports custom prompt templates as a portable JSON bundle string.
Future<String?> exportPromptTemplatesJsonOp(FolioControllerBase ctrl) async {
  try {
    return await ctrl.gateway.exportPromptTemplatesJson();
  } catch (e) {
    ctrl.fail(e);
    return null;
  }
}

/// Imports custom prompt templates from [rawJson] and refreshes the library cache.
Future<int?> importPromptTemplatesJsonOp(
  FolioControllerBase ctrl,
  String rawJson,
) async {
  try {
    final count = await ctrl.gateway.importPromptTemplatesJson(rawJson);
    await refreshPromptTemplatesOp(ctrl);
    ctrl.showToast(L10nKey.toastImported, tone: ToastTone.ok);
    return count;
  } catch (e) {
    ctrl.fail(e);
    return null;
  }
}
