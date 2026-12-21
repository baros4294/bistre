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
    if (!catalog.library.promptsLoaded) await refreshPromptTemplates();
  }

  Future<void> refreshPromptTemplates() async {
    try {
      final items = await gateway.listPromptTemplates(includeHidden: true);
      if (session.disposed) return;
      catalog.library
        ..promptsLoaded = true
        ..promptTemplates = List<EnginePromptTemplate>.unmodifiable(items);
      notify(StoreMask.catalog);
    } catch (e) {
      noteNonFatal('prompt_templates_load', e);
    }
  }

  Future<T?> _runPromptOp<T>(
    Future<T> Function() op, {
    bool refresh = true,
    L10nKey? toast,
    ToastTone tone = ToastTone.info,
  }) async {
    try {
      final res = await op();
      if (refresh) await refreshPromptTemplates();
      if (toast != null) showToast(toast, tone: tone);
      return res;
    } catch (e) {
      fail(e);
      return null;
    }
  }

  Future<EnginePromptTemplate?> savePromptTemplate(
    EnginePromptTemplate prompt, {
    bool showSavedToast = true,
  }) => _runPromptOp(
    () => gateway.savePromptTemplate(prompt),
    toast: showSavedToast ? L10nKey.toastPresetSaved : null,
    tone: ToastTone.ok,
  );

  Future<bool> _runPromptBool(
    Future<void> Function() op, {
    L10nKey? toast,
  }) async =>
      (await _runPromptOp(() async {
        await op();
        return true;
      }, toast: toast)) ??
      false;

  Future<bool> deletePromptTemplate(
    String id, {
    bool showDeletedToast = true,
  }) => _runPromptBool(
    () => gateway.deletePromptTemplate(id),
    toast: showDeletedToast ? L10nKey.toastDeleted : null,
  );

  Future<bool> setPromptTemplateHidden(String id, {required bool isHidden}) =>
      _runPromptBool(
        () => gateway.setPromptTemplateHidden(id, isHidden: isHidden),
      );

  Future<EnginePromptTemplate?> duplicatePromptTemplate(
    EnginePromptTemplate src,
  ) => savePromptTemplate(
    EnginePromptTemplate(
      title: src.title,
      body: src.body,
      tags: src.tags,
      scope: src.scope,
    ),
  );

  Future<void> recordPromptTemplateUsage(String id) async {
    try {
      await gateway.incrementPromptTemplateUsage(id);
      if (session.disposed) return;
      catalog.library.promptTemplates = List<EnginePromptTemplate>.unmodifiable(
        <EnginePromptTemplate>[
          for (final p in catalog.library.promptTemplates)
            if (p.id == id) p.copyWith(usageCount: p.usageCount + 1) else p,
        ],
      );
      notify(StoreMask.catalog);
    } catch (e) {
      noteNonFatal('prompt_usage_bump', e);
    }
  }

  Future<String?> exportPromptTemplatesJson() =>
      _runPromptOp(gateway.exportPromptTemplatesJson, refresh: false);

  Future<int?> importPromptTemplatesJson(String rawJson) => _runPromptOp(
    () => gateway.importPromptTemplatesJson(rawJson),
    toast: L10nKey.toastImported,
    tone: ToastTone.ok,
  );
}
