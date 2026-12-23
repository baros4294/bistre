import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/bistre_two_press_confirm.dart';
import '../../../design/layout/label_control_layout.dart';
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
  final Map<int, GlobalKey> _rowKeys = {};
  String? _selectedTag;
  bool _showHidden = false;
  int _highlightedIndex = 0;

  void _selectPrompt(EnginePromptTemplate prompt) {
    _popover.hide();
    widget.onSelectPrompt(prompt);
  }

  void _moveHighlight(int next) {
    setState(() => _highlightedIndex = next);
    BistreListboxScroll.revealKeyedItem(
      context,
      _rowKeys[next],
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
  }

  void _setFilter(VoidCallback fn) => setState(() {
    fn();
    _highlightedIndex = 0;
  });

  KeyEventResult _handlePopoverKey(KeyEvent event, int itemCount, int safeIdx) {
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: safeIdx,
      itemCount: itemCount,
      composingValue: _searchCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    _moveHighlight(next);
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _exportJson() async {
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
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
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.composerPromptsImport),
      filterLabel: l10n.t(L10nKey.composerPromptsJsonFilter),
      filterSpec: '*.json',
    );
    if (chosen == null || chosen.isEmpty) return;
    try {
      await ctrl.importPromptTemplatesJson(
        await readFileStringCapped(File(chosen), 2 * 1024 * 1024),
      );
    } catch (e) {
      ctrl.noteNonFatal('prompt_import_file', e);
      ctrl.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
    }
  }

  void _openEditor({EnginePromptTemplate? editing, String initialBody = ''}) {
    _popover.hide();
    widget.onOpenEditor(editing: editing, initialBody: initialBody);
  }

  Widget _compactBtn(String key, String label, VoidCallback? onPressed) =>
      EngravedButton(
        key: Key(key),
        label: label,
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
          final opening = !_popover.isShowing;
          unawaited(widget.controller.ensurePromptsLoaded());
          _popover.toggle();
          if (opening) {
            setState(() => _highlightedIndex = 0);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _popover.isShowing) _searchFocus.requestFocus();
            });
          }
        },
      ),
    );
  }

  Widget _buildPopoverBody(BuildContext context) {
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    final allUser = ctrl.allPromptTemplates.where((p) => p.isUserScope);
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
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, e) => _handlePopoverKey(e, filtered.length, safeIdx),
      child: Column(
        key: const Key('composer_prompts_popover'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: BistreSpacing.s8,
        children: [
          _buildSearchRow(l10n, filtered, safeIdx),
          if (tags.isNotEmpty || hasHidden)
            _buildTagBar(l10n, tags, activeTag, hasHidden),
          const FolioDivider(),
          BistreListboxLiveAnnouncement(
            announcement: filtered.isEmpty ? '' : filtered[safeIdx].title,
          ),
          _buildPromptList(
            context,
            l10n,
            filtered,
            safeIdx,
            allUser.isEmpty,
          ).flexible,
          const FolioDivider(),
          _buildFooter(l10n, draft),
          InkText.caption(
            l10n.t(L10nKey.composerPromptsNavHint),
            key: const Key('composer_prompts_nav_hint'),
            color: BistreTheme.of(context).inkMuted,
          ),
        ],
      ),
    );
  }

  Widget _buildSearchRow(
    BistreLocalizationController l10n,
    List<EnginePromptTemplate> filtered,
    int safeIdx,
  ) {
    final searchLabel = l10n.t(L10nKey.composerPromptsSearch);
    return Row(
      spacing: BistreSpacing.s8,
      children: [
        QuillInput(
          key: const Key('composer_prompts_search_input'),
          controller: _searchCtrl,
          focusNode: _searchFocus,
          maxLines: 1,
          semanticsLabel: searchLabel,
          placeholder: searchLabel,
          onChanged: (_) => _setFilter(() {}),
          onSubmitted: () {
            if (filtered.isNotEmpty) _selectPrompt(filtered[safeIdx]);
          },
        ).exp,
        _compactBtn(
          'composer_prompts_new_btn',
          l10n.t(L10nKey.composerPromptsNew),
          _openEditor,
        ),
      ],
    );
  }

  Widget _buildTagBar(
    BistreLocalizationController l10n,
    List<String> tags,
    String? activeTag,
    bool hasHidden,
  ) {
    Widget chip(String l, bool sel, VoidCallback onSel) =>
        InkChip(label: l, selected: sel, onSelected: onSel);
    return Wrap(
      spacing: BistreSpacing.s4,
      runSpacing: BistreSpacing.s4,
      children: [
        chip(
          l10n.t(L10nKey.composerPromptsAllTags),
          activeTag == null,
          () => _setFilter(() => _selectedTag = null),
        ),
        for (final tag in tags)
          chip(
            tag,
            activeTag == tag,
            () =>
                _setFilter(() => _selectedTag = activeTag == tag ? null : tag),
          ),
        if (hasHidden)
          chip(
            l10n.t(L10nKey.composerPromptsShowHidden),
            _showHidden,
            () => _setFilter(() => _showHidden = !_showHidden),
          ),
      ],
    );
  }

  Widget _buildFooter(BistreLocalizationController l10n, String draft) => Wrap(
    spacing: BistreSpacing.s8,
    runSpacing: BistreSpacing.s8,
    alignment: WrapAlignment.spaceBetween,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      _compactBtn(
        'composer_prompts_save_draft_btn',
        l10n.t(L10nKey.composerPromptsSaveDraft),
        draft.isEmpty ? null : () => _openEditor(initialBody: draft),
      ),
      _compactBtn(
        'composer_prompts_import_btn',
        l10n.t(L10nKey.composerPromptsImport),
        () => unawaited(_importJson()),
      ),
      _compactBtn(
        'composer_prompts_export_btn',
        l10n.t(L10nKey.composerPromptsExport),
        () => unawaited(_exportJson()),
      ),
    ],
  );

  Widget _buildPromptList(
    BuildContext context,
    BistreLocalizationController l10n,
    List<EnginePromptTemplate> filtered,
    int safeIdx,
    bool libraryEmpty,
  ) {
    if (filtered.isEmpty) {
      final emptyKey = libraryEmpty
          ? L10nKey.composerPromptsEmptyLibrary
          : L10nKey.composerPromptsEmpty;
      return BistreSpacing.symV(BistreSpacing.s24)
          .pad(InkText.caption(l10n.t(emptyKey)).centered);
    }
    return ScrollEdgeFade.singleChild(
      fadeColor: BistreTheme.of(context).bgElevated,
      padding: BistreSpacing.symV(4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < filtered.length; i++)
            _buildRow(context, l10n, filtered[i], i, i == safeIdx),
        ],
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    BistreLocalizationController l10n,
    EnginePromptTemplate prompt,
    int index,
    bool highlighted,
  ) {
    final theme = BistreTheme.of(context);
    final varCount = extractPromptVariables(prompt.body).length;
    final subtitle = prompt.body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return LabelControlLayout(
      key: _rowKeys.putIfAbsent(index, GlobalKey.new),
      gap: 4,
      stackGap: 4,
      minLabelWidth: 100,
      label: BistreInteractive(
        onTap: () => _selectPrompt(prompt),
        selected: highlighted,
        semanticsLabel: prompt.title,
        builder: (_, hovered, _) => ClipRRect(
          borderRadius: BistreRadius.control,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: highlighted
                  ? theme.selectionFill
                  : (hovered ? theme.hoverTint : null),
              border: highlighted
                  ? BorderDirectional(
                      start: BorderSide(color: theme.accentBrass, width: 3),
                    )
                  : null,
            ),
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
        ),
      ),
      control: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: _rowActions(l10n, prompt),
      ),
    );
  }

  List<Widget> _rowActions(
    BistreLocalizationController l10n,
    EnginePromptTemplate p,
  ) {
    final c = widget.controller;
    Widget act(BistreUiIcon icon, L10nKey k, VoidCallback onTap) =>
        BistreIconButton(
          icon: icon,
          size: 12,
          dimension: 26,
          semanticsLabel: l10n.t(k),
          onPressed: onTap,
        );
    return [
      act(
        BistreUiIcon.copy,
        L10nKey.composerPromptsDuplicate,
        () => unawaited(c.duplicatePromptTemplate(p)),
      ),
      if (p.isBuiltin)
        act(
          p.isHidden ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
          p.isHidden
              ? L10nKey.composerPromptsUnhide
              : L10nKey.composerPromptsHide,
          () =>
              unawaited(c.setPromptTemplateHidden(p.id, isHidden: !p.isHidden)),
        )
      else ...[
        act(
          BistreUiIcon.edit,
          L10nKey.composerPromptsEdit,
          () => _openEditor(editing: p),
        ),
        BistreTwoPressConfirmButton.icon(
          key: ValueKey('prompt_delete_${p.id}'),
          iconSize: 12,
          dimension: 26,
          semanticsLabel: l10n.t(L10nKey.threadDelete),
          confirmLabel: l10n.t(L10nKey.composerPromptsDeleteConfirm),
          onConfirmed: () => unawaited(c.deletePromptTemplate(p.id)),
        ),
      ],
    ];
  }
}
