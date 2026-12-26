import '../../../app/shell_notifiers.dart';
import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_base.dart';
import 'composer_trigger_menu.dart';

/// Token prefix used by prompt templates in [ComposerTriggerMenu].
const String kPromptTriggerTokenPrefix = '/prompt:';
const int _kMaxPromptSlashResults = 20;

/// Whether [prompt] matches a case-insensitive keyword [query] across title, tags, or body.
bool promptMatchesQuery(EnginePromptTemplate prompt, String query) {
  final q = query.trim().toLowerCase();
  return q.isEmpty ||
      prompt.title.toLowerCase().contains(q) ||
      prompt.tags.any((t) => t.toLowerCase().contains(q)) ||
      prompt.body.toLowerCase().contains(q);
}

/// Converts visible user prompt templates into unified Rust [ActionItemInput] candidates.
List<ActionItemInput> buildPromptActionInputs({
  required BistreLocalizationController l10n,
  required List<EnginePromptTemplate> prompts,
}) {
  final defaultBadge = l10n.t(L10nKey.composerPromptsBadge);
  return <ActionItemInput>[
    for (final p in prompts)
      if (p.isUserScope && !p.isHidden)
        ActionItemInput(
          id: '$kPromptTriggerTokenPrefix${p.id}',
          trigger: 'slash',
          source: 'prompt_template',
          token: '$kPromptTriggerTokenPrefix${p.id}',
          label: p.title,
          description: _previewLine(p),
          badge: p.tags.isNotEmpty ? p.tags.first : defaultBadge,
          keywords: p.tags,
          usageCount: p.usageCount,
          recencyMs: p.updatedAtMs,
        ),
  ];
}

/// Builds ranked [ComposerTriggerItem] entries for visible user prompt templates via Rust.
List<ComposerTriggerItem> buildPromptTriggerItems({
  required String query,
  required BistreLocalizationController l10n,
  required List<EnginePromptTemplate> prompts,
}) {
  final proj = queryActionStream(
    trigger: 'slash',
    query: query,
    limit: _kMaxPromptSlashResults,
    items: buildPromptActionInputs(l10n: l10n, prompts: prompts),
  );
  return <ComposerTriggerItem>[
    for (final item in proj.items)
      ComposerTriggerItem(
        token: item.token,
        label: item.label,
        description: item.description,
        icon: BistreUiIcon.bookOpen,
        badge: item.badge.isEmpty ? null : item.badge,
      ),
  ];
}

String _previewLine(EnginePromptTemplate p) {
  final line = p.body.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (p.tags.isEmpty) return line;
  final tags = p.tags.map((t) => '#$t').join(' ');
  return line.isEmpty ? tags : '$tags · $line';
}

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

  Future<void> refreshPromptTemplates() =>
      nonFatalVoid('prompt_templates_load', () async {
        final items = await gateway.listPromptTemplates(includeHidden: true);
        if (session.disposed) return;
        catalog.library
          ..promptsLoaded = true
          ..promptTemplates = List<EnginePromptTemplate>.unmodifiable(items);
        notify(StoreMask.catalogComposer);
      });

  Future<T?> _runPromptOp<T>(
    Future<T> Function() op, {
    bool refresh = true,
    L10nKey? toast,
    ToastTone tone = ToastTone.info,
  }) => guardNullable(() async {
    final res = await op();
    if (refresh) await refreshPromptTemplates();
    if (toast != null) showToast(toast, tone: tone);
    return res;
  });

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
      (await _runPromptOp(() => op().then((_) => true), toast: toast)) ?? false;

  Future<bool> deletePromptTemplate(
    String id, {
    bool showDeletedToast = true,
  }) => _runPromptBool(
    () => gateway.deletePromptTemplate(id),
    toast: showDeletedToast ? L10nKey.toastPromptDeleted : null,
  );

  Future<bool> setPromptTemplateHidden(String id, {required bool isHidden}) =>
      _runPromptBool(
        () => gateway.setPromptTemplateHidden(id, isHidden: isHidden),
      );

  Future<EnginePromptTemplate?> duplicatePromptTemplate(
    EnginePromptTemplate s,
  ) => savePromptTemplate(
    EnginePromptTemplate(
      title: s.title,
      body: s.body,
      tags: s.tags,
      scope: s.scope,
    ),
  );

  Future<void> recordPromptTemplateUsage(String id) =>
      nonFatalVoid('prompt_usage_bump', () async {
        await gateway.incrementPromptTemplateUsage(id);
        if (session.disposed) return;
        catalog.library.promptTemplates =
            List<EnginePromptTemplate>.unmodifiable([
              for (final p in catalog.library.promptTemplates)
                p.id == id ? p.copyWith(usageCount: p.usageCount + 1) : p,
            ]);
        notify(StoreMask.catalogComposer);
      });

  Future<String?> exportPromptTemplatesJson() =>
      _runPromptOp(gateway.exportPromptTemplatesJson, refresh: false);

  Future<int?> importPromptTemplatesJson(String rawJson) => _runPromptOp(
    () => gateway.importPromptTemplatesJson(rawJson),
    toast: L10nKey.toastImported,
    tone: ToastTone.ok,
  );
}
