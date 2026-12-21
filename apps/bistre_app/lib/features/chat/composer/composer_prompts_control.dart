import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/file_transfer_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../shell/controller/folio_controller.dart';
import 'prompt_library_ops.dart';
import 'prompt_template_variables.dart';

const int _kMaxPromptImportBytes = 2 * 1024 * 1024;

/// Composer prompt library button opening an anchored quick-picker popover to browse,
/// filter by tag, search, create/edit/duplicate/hide/delete, save draft, and import/export.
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
  String? _selectedTag;
  bool _showHidden = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _togglePopover() {
    unawaited(widget.controller.ensurePromptsLoaded());
    _popover.toggle();
  }

  Future<void> _exportJson() async {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final outcome = await BistreFileTransferHost.saveFileWith(
      title: l10n.t(L10nKey.composerPromptsExport),
      defaultName: 'bistre-prompts.json',
      filterLabel: l10n.t(L10nKey.composerPromptsJsonFilter),
      filterSpec: '*.json',
      writeToPath: (path) async {
        final raw = await ctrl.exportPromptTemplatesJson();
        if (raw == null) return false;
        await File(path).writeAsString(raw);
        return true;
      },
    );
    if (outcome == SaveFileResult.saved) {
      ctrl.showToast(L10nKey.toastExported, tone: ToastTone.ok);
    }
  }

  Future<void> _importJson() async {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.composerPromptsImport),
      filterLabel: l10n.t(L10nKey.composerPromptsJsonFilter),
      filterSpec: '*.json',
    );
    if (chosen == null || chosen.isEmpty) return;
    try {
      final raw = await readFileStringCapped(
        File(chosen),
        _kMaxPromptImportBytes,
      );
      await ctrl.importPromptTemplatesJson(raw);
    } catch (e) {
      ctrl.noteNonFatal('prompt_import_file', e);
      ctrl.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      overlayBuilder: _buildPopover,
      builder: (_, isOpen) => BistreIconButton(
        key: const Key('composer_prompts_button'),
        icon: BistreUiIcon.bookOpen,
        size: 15,
        dimension: 30,
        active: isOpen,
        expanded: isOpen,
        semanticsLabel: l10n.t(L10nKey.composerPromptsButton),
        onPressed: _togglePopover,
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final ctrl = widget.controller;
    final maxH = (MediaQuery.sizeOf(context).height * 0.72).clamp(260.0, 560.0);
    return BistreAnchoredPopover(
      anchorContext: this.context,
      link: _link,
      onDismiss: _popover.hide,
      preferredWidth: 420,
      minWidth: 320,
      preferredMaxHeight: maxH,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: ListenableBuilder(
        listenable: ctrl.catalog,
        builder: (context, _) => _buildPopoverBody(context),
      ),
    );
  }

  Widget _buildPopoverBody(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final allUser = ctrl.allPromptTemplates
        .where((p) => p.isUserScope)
        .toList(growable: false);
    final hasHidden = allUser.any((p) => p.isHidden);
    final visible = allUser
        .where((p) => _showHidden || !p.isHidden)
        .toList(growable: false);
    final tags = <String>{
      for (final p in visible) ...p.tags,
    }.toList(growable: false)..sort();
    final activeTag = tags.contains(_selectedTag) ? _selectedTag : null;
    final query = _searchCtrl.text;
    final filtered = <EnginePromptTemplate>[
      for (final p in visible)
        if ((activeTag == null || p.tags.contains(activeTag)) &&
            promptMatchesQuery(p, query))
          p,
    ];
    final draft = widget.currentDraftText().trim();

    return Column(
      key: const Key('composer_prompts_popover'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: QuillInput(
                key: const Key('composer_prompts_search_input'),
                controller: _searchCtrl,
                focusNode: _searchFocus,
                maxLines: 1,
                semanticsLabel: l10n.t(L10nKey.composerPromptsSearch),
                placeholder: l10n.t(L10nKey.composerPromptsSearch),
                onChanged: (_) => setState(() {}),
                onSubmitted: () {},
              ),
            ),
            const SizedBox(width: BistreSpacing.s8),
            EngravedButton(
              key: const Key('composer_prompts_new_btn'),
              label: l10n.t(L10nKey.composerPromptsNew),
              compact: true,
              onPressed: () {
                _popover.hide();
                widget.onOpenEditor();
              },
            ),
          ],
        ),
        const SizedBox(height: BistreSpacing.s8),
        _buildTagChips(l10n, tags, activeTag, hasHidden),
        const SizedBox(height: BistreSpacing.s8),
        const FolioDivider(),
        Flexible(child: _buildPromptList(context, l10n, ctrl, filtered)),
        const FolioDivider(),
        const SizedBox(height: BistreSpacing.s8),
        _buildFooterActions(l10n, draft),
      ],
    );
  }

  Widget _buildTagChips(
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

  Widget _buildPromptList(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
    List<EnginePromptTemplate> filtered,
  ) {
    if (filtered.isEmpty) {
      return Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          vertical: BistreSpacing.s24,
        ),
        child: Center(
          child: InkText(
            l10n.t(L10nKey.composerPromptsEmpty),
            role: InkTextRole.captionMeta,
          ),
        ),
      );
    }
    return ScrollEdgeFade(
      fadeColor: BistreTheme.of(context).bgElevated,
      child: SingleChildScrollView(
        padding: const EdgeInsetsDirectional.symmetric(vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final prompt in filtered)
              _PromptPickerRow(
                prompt: prompt,
                onSelect: () {
                  _popover.hide();
                  widget.onSelectPrompt(prompt);
                },
                onDuplicate: () =>
                    unawaited(ctrl.duplicatePromptTemplate(prompt)),
                onEdit: prompt.isBuiltin
                    ? null
                    : () {
                        _popover.hide();
                        widget.onOpenEditor(editing: prompt);
                      },
                onToggleHidden: prompt.isBuiltin
                    ? () => unawaited(
                        ctrl.setPromptTemplateHidden(
                          prompt.id,
                          isHidden: !prompt.isHidden,
                        ),
                      )
                    : null,
                onDelete: prompt.isBuiltin
                    ? null
                    : () => unawaited(ctrl.deletePromptTemplate(prompt.id)),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildFooterActions(BistreLocalizationController l10n, String draft) =>
      Wrap(
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          EngravedButton(
            key: const Key('composer_prompts_save_draft_btn'),
            label: l10n.t(L10nKey.composerPromptsSaveDraft),
            compact: true,
            onPressed: draft.isEmpty
                ? null
                : () {
                    _popover.hide();
                    widget.onOpenEditor(initialBody: draft);
                  },
          ),
          Wrap(
            spacing: BistreSpacing.s4,
            runSpacing: BistreSpacing.s4,
            children: [
              EngravedButton(
                key: const Key('composer_prompts_import_btn'),
                label: l10n.t(L10nKey.composerPromptsImport),
                compact: true,
                onPressed: () => unawaited(_importJson()),
              ),
              EngravedButton(
                key: const Key('composer_prompts_export_btn'),
                label: l10n.t(L10nKey.composerPromptsExport),
                compact: true,
                onPressed: () => unawaited(_exportJson()),
              ),
            ],
          ),
        ],
      );
}

class _PromptPickerRow extends StatelessWidget {
  const _PromptPickerRow({
    required this.prompt,
    required this.onSelect,
    required this.onDuplicate,
    required this.onEdit,
    required this.onToggleHidden,
    required this.onDelete,
  });

  final EnginePromptTemplate prompt;
  final VoidCallback onSelect;
  final VoidCallback onDuplicate;
  final VoidCallback? onEdit;
  final VoidCallback? onToggleHidden;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final varCount = extractPromptVariables(prompt.body).length;
    final subtitle = prompt.body.replaceAll(RegExp(r'\s+'), ' ').trim();

    return Row(
      children: [
        Expanded(
          child: BistreInteractive(
            onTap: onSelect,
            semanticsLabel: prompt.title,
            builder: (_, hovered, _) => DecoratedBox(
              decoration: BoxDecoration(
                color: hovered ? theme.hoverTint : null,
                borderRadius: BistreRadius.control,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 8,
                  vertical: 6,
                ),
                child: _buildSummary(theme, l10n, varCount, subtitle),
              ),
            ),
          ),
        ),
        ..._buildRowActions(l10n),
      ],
    );
  }

  Widget _buildSummary(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int varCount,
    String subtitle,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Row(
        children: [
          Expanded(
            child: InkText(
              prompt.title,
              role: InkTextRole.labelStrong,
              color: prompt.isHidden ? theme.inkMuted : theme.inkPrimary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (varCount > 0) ...[
            const SizedBox(width: 6),
            InkText(
              l10n.t(L10nKey.composerPromptsVarsBadge, <String, Object?>{
                'count': varCount,
              }),
              role: InkTextRole.captionMeta,
              color: theme.accentBrass,
            ),
          ],
        ],
      ),
      if (subtitle.isNotEmpty)
        InkText(
          subtitle,
          role: InkTextRole.captionMeta,
          color: theme.inkMuted,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
    ],
  );

  List<Widget> _buildRowActions(BistreLocalizationController l10n) => <Widget>[
    BistreIconButton(
      icon: BistreUiIcon.copy,
      size: 12,
      dimension: 26,
      semanticsLabel: l10n.t(L10nKey.composerPromptsDuplicate),
      onPressed: onDuplicate,
    ),
    if (onEdit != null)
      BistreIconButton(
        icon: BistreUiIcon.edit,
        size: 12,
        dimension: 26,
        semanticsLabel: l10n.t(L10nKey.composerPromptsEdit),
        onPressed: onEdit,
      ),
    if (onToggleHidden != null)
      BistreIconButton(
        icon: prompt.isHidden ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
        size: 12,
        dimension: 26,
        semanticsLabel: l10n.t(
          prompt.isHidden
              ? L10nKey.composerPromptsUnhide
              : L10nKey.composerPromptsHide,
        ),
        onPressed: onToggleHidden,
      ),
    if (onDelete != null)
      BistreIconButton(
        icon: BistreUiIcon.trash,
        size: 12,
        dimension: 26,
        semanticsLabel: l10n.t(L10nKey.threadDelete),
        onPressed: onDelete,
      ),
  ];
}
