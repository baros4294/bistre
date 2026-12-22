import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/folio_skeleton_rows.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../shell/controller/folio_controller.dart';
import 'prompt_library_ops.dart';
import 'prompt_template_variables.dart';

const int _kMaxPromptImportBytes = 2 * 1024 * 1024;

/// Composer prompt library button opening an anchored quick-picker popover.
class ComposerPromptsControl extends StatefulWidget {
  const ComposerPromptsControl({
    super.key,
    required this.controller,
    required this.currentDraftText,
    required this.onSelectPrompt,
    required this.onOpenEditor,
  });

  final FolioController controller;
  final String Function() currentDraftText;
  final ValueChanged<EnginePromptTemplate> onSelectPrompt;
  final void Function({EnginePromptTemplate? editing, String initialBody})
  onOpenEditor;

  @override
  State<ComposerPromptsControl> createState() => _ComposerPromptsControlState();
}

class _ComposerPromptsControlState extends State<ComposerPromptsControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  static const String _kTransferKey = '\x00transfer';
  String? _selectedTag;
  bool _showHidden = false;
  final Set<String> _busy = <String>{};

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _guardBusy(String key, Future<void> Function() action) async {
    if (!_busy.add(key)) return;
    setState(() {});
    try {
      await action();
    } finally {
      if (mounted && _busy.remove(key)) setState(() {});
    }
  }

  Future<void> _exportJson() => _guardBusy(_kTransferKey, () async {
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    final raw = await ctrl.exportPromptTemplatesJson();
    if (raw == null) return;
    await ctrl.saveFileWithOutcome(
      title: l10n.t(L10nKey.composerPromptsExport),
      defaultName: 'bistre-prompts.json',
      filterLabel: l10n.t(L10nKey.composerPromptsJsonFilter),
      filterSpec: '*.json',
      op: 'prompt_export_file',
      write: (path) => File(path).writeAsString(raw),
      okKey: L10nKey.toastExported,
      okTone: ToastTone.ok,
    );
  });

  Future<void> _importJson() => _guardBusy(_kTransferKey, () async {
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.composerPromptsImport),
      filterLabel: l10n.t(L10nKey.composerPromptsJsonFilter),
      filterSpec: '*.json',
    );
    if (chosen == null || chosen.isEmpty) return;
    try {
      await ctrl.importPromptTemplatesJson(
        await readFileStringCapped(File(chosen), _kMaxPromptImportBytes),
      );
    } catch (e) {
      ctrl.noteNonFatal('prompt_import_file', e);
      ctrl.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
    }
  });

  void _openEditor({EnginePromptTemplate? editing, String initialBody = ''}) {
    _popover.hide();
    widget.onOpenEditor(editing: editing, initialBody: initialBody);
  }

  Widget _compactBtn(
    BistreLocalizationController l10n,
    String key,
    L10nKey labelKey,
    VoidCallback? onPressed,
  ) => EngravedButton(
    key: Key(key),
    label: l10n.t(labelKey),
    compact: true,
    onPressed: onPressed,
  );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      overlayBuilder: (ctx) {
        final ctrl = widget.controller;
        final maxH = (MediaQuery.sizeOf(ctx).height * 0.72).clamp(260.0, 560.0);
        return BistreAnchoredPopover(
          anchorContext: context,
          link: _link,
          onDismiss: _popover.hide,
          preferredWidth: 420,
          minWidth: 320,
          preferredMaxHeight: maxH,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          child: ListenableBuilder(
            listenable: ctrl.catalog,
            builder: (c, _) => _buildPopoverBody(c),
          ),
        );
      },
      builder: (_, isOpen) => BistreIconButton(
        key: const Key('composer_prompts_button'),
        icon: BistreUiIcon.bookOpen,
        size: 15,
        dimension: 30,
        active: isOpen,
        expanded: isOpen,
        semanticsLabel: l10n.t(L10nKey.composerPromptsButton),
        onPressed: () {
          unawaited(widget.controller.ensurePromptsLoaded());
          _popover.toggle();
        },
      ),
    );
  }

  Widget _buildPopoverBody(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final allUser = widget.controller.allPromptTemplates.where(
      (p) => p.isUserScope,
    );
    final hasHidden = allUser.any((p) => p.isHidden);
    final visible = _showHidden ? allUser : allUser.where((p) => !p.isHidden);
    final tags = {for (final p in visible) ...p.tags}.toList(growable: false)
      ..sort();
    final activeTag = tags.contains(_selectedTag) ? _selectedTag : null;
    final query = _searchCtrl.text, draft = widget.currentDraftText().trim();
    final filtered = [
      for (final p in visible)
        if ((activeTag == null || p.tags.contains(activeTag)) &&
            promptMatchesQuery(p, query))
          p,
    ];
    final searchLabel = l10n.t(L10nKey.composerPromptsSearch);

    return Column(
      key: const Key('composer_prompts_popover'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          spacing: BistreSpacing.s8,
          children: [
            QuillInput(
              key: const Key('composer_prompts_search_input'),
              controller: _searchCtrl,
              focusNode: _searchFocus,
              maxLines: 1,
              semanticsLabel: searchLabel,
              placeholder: searchLabel,
              onChanged: (_) => setState(() {}),
              onSubmitted: () {},
            ).exp,
            _compactBtn(
              l10n,
              'composer_prompts_new_btn',
              L10nKey.composerPromptsNew,
              _openEditor,
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s8),
        if (tags.isNotEmpty || hasHidden) ...[
          _buildTagBar(l10n, tags, activeTag, hasHidden),
          const SizedBox(height: BistreSpacing.s8),
        ],
        const FolioDivider(),
        _buildPromptList(context, l10n, filtered, allUser.isEmpty).flexible,
        const FolioDivider(),
        const SizedBox(height: BistreSpacing.s8),
        _buildFooter(l10n, draft),
      ],
    );
  }

  Widget _buildTagBar(
    BistreLocalizationController l10n,
    List<String> tags,
    String? activeTag,
    bool hasHidden,
  ) => Wrap(
    spacing: BistreSpacing.s4,
    runSpacing: BistreSpacing.s4,
    children: [
      InkChip(
        label: l10n.t(L10nKey.composerPromptsAllTags),
        selected: activeTag == null,
        onSelected: () => setState(() => _selectedTag = null),
      ),
      for (final tag in tags)
        InkChip(
          label: tag,
          selected: activeTag == tag,
          onSelected: () =>
              setState(() => _selectedTag = activeTag == tag ? null : tag),
        ),
      if (hasHidden)
        InkChip(
          label: l10n.t(L10nKey.composerPromptsShowHidden),
          selected: _showHidden,
          onSelected: () => setState(() => _showHidden = !_showHidden),
        ),
    ],
  );

  Widget _buildFooter(BistreLocalizationController l10n, String draft) {
    final busy = _busy.contains(_kTransferKey);
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _compactBtn(
          l10n,
          'composer_prompts_save_draft_btn',
          L10nKey.composerPromptsSaveDraft,
          draft.isEmpty ? null : () => _openEditor(initialBody: draft),
        ),
        _compactBtn(
          l10n,
          'composer_prompts_import_btn',
          L10nKey.composerPromptsImport,
          busy ? null : () => unawaited(_importJson()),
        ),
        _compactBtn(
          l10n,
          'composer_prompts_export_btn',
          L10nKey.composerPromptsExport,
          busy ? null : () => unawaited(_exportJson()),
        ),
      ],
    );
  }

  Widget _buildPromptList(
    BuildContext context,
    BistreLocalizationController l10n,
    List<EnginePromptTemplate> filtered,
    bool libraryEmpty,
  ) {
    final ctrl = widget.controller;
    if (!ctrl.catalog.library.promptsLoaded) {
      return FolioSkeletonRows(
        key: const Key('composer_prompts_skeleton'),
        reduceMotionOverride: ctrl.reduceMotionOverride,
      );
    }
    if (filtered.isEmpty) {
      final emptyKey = libraryEmpty
          ? L10nKey.composerPromptsEmptyLibrary
          : L10nKey.composerPromptsEmpty;
      return BistreSpacing.symV(BistreSpacing.s24)
          .pad(InkText.caption(l10n.t(emptyKey)).centered);
    }
    return ScrollEdgeFade(
      fadeColor: BistreTheme.of(context).bgElevated,
      child: SingleChildScrollView(
        padding: BistreSpacing.symV(4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [for (final p in filtered) _buildRow(context, l10n, p)],
        ),
      ),
    );
  }

  Widget _rowAction(
    BistreLocalizationController l10n,
    BistreUiIcon icon,
    L10nKey labelKey,
    VoidCallback? onTap,
  ) => BistreIconButton(
    icon: icon,
    size: 12,
    dimension: 26,
    semanticsLabel: l10n.t(labelKey),
    onPressed: onTap,
  );

  Widget _buildRow(
    BuildContext context,
    BistreLocalizationController l10n,
    EnginePromptTemplate prompt,
  ) {
    final theme = BistreTheme.of(context);
    final varCount = extractPromptVariables(prompt.body).length;
    final subtitle = prompt.body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return Row(
      children: [
        BistreInteractive(
          onTap: () {
            _popover.hide();
            widget.onSelectPrompt(prompt);
          },
          semanticsLabel: prompt.title,
          builder: (_, hovered, _) => bistrePanel(
            hovered ? theme.hoverTint : null,
            radius: BistreRadius.control,
            child: BistreSpacing.sym(8, 6).pad(
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    spacing: 6,
                    children: [
                      InkText.label(
                        prompt.title,
                        color: prompt.isHidden
                            ? theme.inkMuted
                            : theme.inkPrimary,
                        singleLine: true,
                      ).exp,
                      if (varCount > 0)
                        InkText.caption(
                          l10n.t(L10nKey.composerPromptsVarsBadge, {
                            'count': varCount,
                          }),
                          color: theme.accentBrass,
                        ),
                    ],
                  ),
                  if (subtitle.isNotEmpty)
                    InkText.caption(
                      subtitle,
                      color: theme.inkMuted,
                      singleLine: true,
                    ),
                ],
              ),
            ),
          ),
        ).exp,
        ..._rowActions(l10n, prompt),
      ],
    );
  }

  List<Widget> _rowActions(
    BistreLocalizationController l10n,
    EnginePromptTemplate prompt,
  ) {
    final ctrl = widget.controller, busy = _busy.contains(prompt.id);
    VoidCallback? guard(Future<void> Function() op) =>
        busy ? null : () => unawaited(_guardBusy(prompt.id, op));
    return [
      _rowAction(
        l10n,
        BistreUiIcon.copy,
        L10nKey.composerPromptsDuplicate,
        guard(() => ctrl.duplicatePromptTemplate(prompt)),
      ),
      if (prompt.isBuiltin)
        _rowAction(
          l10n,
          prompt.isHidden ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
          prompt.isHidden
              ? L10nKey.composerPromptsUnhide
              : L10nKey.composerPromptsHide,
          guard(
            () => ctrl.setPromptTemplateHidden(
              prompt.id,
              isHidden: !prompt.isHidden,
            ),
          ),
        )
      else ...[
        _rowAction(
          l10n,
          BistreUiIcon.edit,
          L10nKey.composerPromptsEdit,
          busy ? null : () => _openEditor(editing: prompt),
        ),
        _rowAction(
          l10n,
          BistreUiIcon.trash,
          L10nKey.threadDelete,
          guard(() => ctrl.deletePromptTemplate(prompt.id)),
        ),
      ],
    ];
  }
}
