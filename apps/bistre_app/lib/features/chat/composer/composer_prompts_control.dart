import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/bistre_two_press_confirm.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../shell/controller/folio_controller.dart';
import 'composer_popover_anchor.dart';
import 'prompt_library_ops.dart';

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
  final Map<int, GlobalKey> _rowKeys = {};
  final Set<String> _busy = <String>{};
  String? _selectedTag;
  bool _showHidden = false;
  int _highlightedIndex = 0;

  void _selectPrompt(EnginePromptTemplate prompt) {
    _popover.hide();
    widget.onSelectPrompt(prompt);
  }

  void _openEditor({EnginePromptTemplate? editing, String initialBody = ''}) {
    _popover.hide();
    widget.onOpenEditor(editing: editing, initialBody: initialBody);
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
    setState(() => _highlightedIndex = next);
    BistreListboxScroll.revealKeyedItem(
      context,
      _rowKeys[next],
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    return KeyEventResult.handled;
  }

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
    await ctrl.threadTransferController.saveFileWithOutcome(
      title: l10n.t(L10nKey.composerPromptsExport),
      defaultName: 'bistre-prompts.json',
      filterLabel: l10n.t(L10nKey.composerPromptsJsonFilter),
      filterSpec: '*.json',
      op: 'prompt_export_file',
      write: (path) => File(path).writeAsString(raw),
      okKey: L10nKey.toastPromptsExported,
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
        await readFileStringCapped(File(chosen), 2 * 1024 * 1024),
      );
    } catch (e) {
      ctrl.noteNonFatal('prompt_import_file', e);
      ctrl.showToast(L10nKey.diagStorageIoError, tone: ToastTone.error);
    }
  });

  Widget _compactBtn(
    BistreLocalizationController l10n,
    String id,
    L10nKey labelKey,
    VoidCallback? onPressed,
  ) => EngravedButton(
    key: Key('composer_prompts_${id}_btn'),
    label: l10n.t(labelKey),
    compact: true,
    onPressed: onPressed,
  );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context), ctrl = widget.controller;
    return anchoredPopoverTrigger(
      controller: _popover,
      link: _link,
      overlayBuilder: (ctx) => BistreAnchoredPopover(
        anchorContext: context,
        verticalAnchorContext: ComposerPopoverAnchorScope.maybeOf(context),
        link: _link,
        onDismiss: _popover.hide,
        preferredWidth: 420,
        minWidth: 320,
        preferredMaxHeight: (MediaQuery.sizeOf(ctx).height * 0.72).clamp(
          260.0,
          560.0,
        ),
        reduceMotionOverride: ctrl.reduceMotionOverride,
        restoreFocusOnlyIfUnclaimed: true,
        child: ListenableBuilder(
          listenable: ctrl.catalog,
          builder: (c, _) => _buildPopoverBody(c),
        ),
      ),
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
          unawaited(ctrl.ensurePromptsLoaded());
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
    final tags = {for (final p in visible) ...p.tags}.toList()..sort();
    final activeTag = tags.contains(_selectedTag) ? _selectedTag : null;
    final query = _searchCtrl.text, draft = widget.currentDraftText().trim();
    final tagFiltered = [
      for (final p in visible)
        if (activeTag == null || p.tags.contains(activeTag)) p,
    ];
    final filtered = fuzzyFilter<EnginePromptTemplate>(
      tagFiltered,
      query,
      (p) => [p.title, ...p.tags, p.body],
    );
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final searchLabel = l10n.t(L10nKey.composerPromptsSearch),
        noUser = allUser.isEmpty;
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
          bistreRow(
            [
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
              _compactBtn(l10n, 'new', L10nKey.composerPromptsNew, _openEditor),
            ],
            spacing: BistreSpacing.s8,
            max: true,
          ),
          if (tags.isNotEmpty || hasHidden)
            _buildTagBar(l10n, tags, activeTag, hasHidden),
          const FolioDivider(),
          BistreListboxLiveAnnouncement(
            announcement: filtered.isEmpty ? '' : filtered[safeIdx].title,
          ),
          _buildPromptList(context, l10n, filtered, safeIdx, noUser).flexible,
          const FolioDivider(),
          _buildFooter(l10n, draft),
          Semantics(
            key: const Key('composer_prompts_nav_hint'),
            container: true,
            label: l10n.t(L10nKey.composerPromptsNavHint),
            excludeSemantics: true,
            child: bistreWrap(
              [
                bistreRow([
                  buildPaletteKeycaps(BistreTheme.of(context), '↑+↓'),
                  buildPaletteKeycaps(BistreTheme.of(context), 'Enter'),
                ], spacing: 10),
                buildPaletteKeycaps(BistreTheme.of(context), 'Esc'),
              ],
              spacing: 10,
              runSpacing: 4,
              alignment: WrapAlignment.spaceBetween,
              center: true,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTagBar(
    BistreLocalizationController l10n,
    List<String> tags,
    String? activeTag,
    bool hasHidden,
  ) => bistreWrap([
    if (tags.isNotEmpty)
      BistreDropdown<String?>(
        key: const Key('composer_prompts_tag_dropdown'),
        alignStart: true,
        pill: true,
        active: activeTag != null,
        searchable: true,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        semanticsLabel: l10n.t(L10nKey.composerPromptsAllTags),
        selected: activeTag,
        onSelected: (tag) => _setFilter(() => _selectedTag = tag),
        options: [
          BistreDropdownOption<String?>(
            value: null,
            label: l10n.t(L10nKey.composerPromptsAllTags),
          ),
          for (final tag in tags)
            BistreDropdownOption<String?>(value: tag, label: tag),
        ],
      ),
    if (hasHidden)
      InkChip(
        label: l10n.t(L10nKey.composerPromptsShowHidden),
        selected: _showHidden,
        onSelected: () => _setFilter(() => _showHidden = !_showHidden),
      ),
  ], spacing: BistreSpacing.s8);

  Widget _buildFooter(BistreLocalizationController l10n, String draft) {
    final busy = _busy.contains(_kTransferKey);
    Widget btn(String id, L10nKey k, VoidCallback? fn) =>
        _compactBtn(l10n, id, k, fn);
    final saveFn = draft.isEmpty ? null : () => _openEditor(initialBody: draft);
    final impFn = busy ? null : () => unawaited(_importJson());
    final expFn = busy ? null : () => unawaited(_exportJson());
    return bistreWrap(
      [
        btn('save_draft', L10nKey.composerPromptsSaveDraft, saveFn),
        bistreWrap(
          [
            btn('import', L10nKey.composerPromptsImport, impFn),
            btn('export', L10nKey.composerPromptsExport, expFn),
          ],
          spacing: BistreSpacing.s8,
          center: true,
        ),
      ],
      spacing: BistreSpacing.s8,
      alignment: WrapAlignment.spaceBetween,
      center: true,
    );
  }

  Widget _buildPromptList(
    BuildContext context,
    BistreLocalizationController l10n,
    List<EnginePromptTemplate> filtered,
    int safeIdx,
    bool libraryEmpty,
  ) {
    final ctrl = widget.controller;
    if (!ctrl.catalog.library.promptsLoaded) {
      return BistreSpacing.symV(BistreSpacing.s16).pad(
        FolioProgressBar(
          key: const Key('composer_prompts_loading'),
          progress: null,
          reduceMotionOverride: ctrl.reduceMotionOverride,
        ),
      );
    }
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
      child: bistreColumn([
        for (var i = 0; i < filtered.length; i++)
          _buildRow(context, l10n, filtered[i], i, i == safeIdx),
      ]),
    );
  }

  Widget _buildRow(
    BuildContext context,
    BistreLocalizationController l10n,
    EnginePromptTemplate p,
    int index,
    bool highlighted,
  ) => _PromptLibraryRow(
    key: _rowKeys.putIfAbsent(index, GlobalKey.new),
    prompt: p,
    highlighted: highlighted,
    onSelect: () => _selectPrompt(p),
    actions: _rowActions(l10n, p),
  );

  List<Widget> _rowActions(
    BistreLocalizationController l10n,
    EnginePromptTemplate p,
  ) {
    final ctrl = widget.controller,
        busy = _busy.contains(p.id),
        hid = p.isHidden;
    VoidCallback? guard(Future<void> Function() op) =>
        busy ? null : () => unawaited(_guardBusy(p.id, op));
    Widget act(BistreUiIcon i, L10nKey k, VoidCallback? fn) => BistreIconButton(
      icon: i,
      size: 12,
      dimension: 26,
      semanticsLabel: l10n.t(k),
      onPressed: fn,
    );
    final dupFn = guard(() => ctrl.duplicatePromptTemplate(p)),
        editFn = busy ? null : () => _openEditor(editing: p),
        hidFn = guard(() => ctrl.setPromptTemplateHidden(p.id, isHidden: !hid)),
        hidKey = hid
            ? L10nKey.composerPromptsUnhide
            : L10nKey.composerPromptsHide;
    return [
      act(BistreUiIcon.copy, L10nKey.composerPromptsDuplicate, dupFn),
      if (p.isBuiltin)
        act(hid ? BistreUiIcon.eye : BistreUiIcon.eyeOff, hidKey, hidFn)
      else ...[
        act(BistreUiIcon.edit, L10nKey.composerPromptsEdit, editFn),
        BistreTwoPressConfirmButton.icon(
          key: ValueKey('prompt_delete_${p.id}'),
          iconSize: 12,
          dimension: 26,
          enabled: !busy,
          semanticsLabel: l10n.t(L10nKey.composerPromptsDelete),
          confirmLabel: l10n.t(L10nKey.composerPromptsDeleteConfirm),
          onConfirmed: () =>
              guard(() => ctrl.deletePromptTemplate(p.id))?.call(),
        ),
      ],
    ];
  }
}

class _PromptLibraryRow extends StatefulWidget {
  const _PromptLibraryRow({
    super.key,
    required this.prompt,
    required this.highlighted,
    required this.onSelect,
    required this.actions,
  });

  final EnginePromptTemplate prompt;
  final bool highlighted;
  final VoidCallback onSelect;
  final List<Widget> actions;

  @override
  State<_PromptLibraryRow> createState() => _PromptLibraryRowState();
}

class _PromptLibraryRowState extends State<_PromptLibraryRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context), muted = theme.inkMuted;
    final p = widget.prompt;
    final sub = p.body.replaceAll(RegExp(r'\s+'), ' ').trim();
    final tc = p.isHidden ? muted : theme.inkPrimary;
    final bar = BorderSide(color: theme.accentBrass, width: 3);
    final active = widget.highlighted;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: ClipRRect(
        borderRadius: BistreRadius.control,
        child: DecoratedBox(
          key: active ? const Key('composer_prompt_active_row') : null,
          decoration: BoxDecoration(
            color: active
                ? theme.selectionFill
                : (_hovered ? theme.hoverTint : null),
            border: active ? BorderDirectional(start: bar) : null,
          ),
          child: BistreSpacing.steb(8, 6, 6, 6).pad(
            LabelControlLayout(
              gap: 6,
              stackGap: 4,
              minLabelWidth: 100,
              label: BistreInteractive(
                onTap: widget.onSelect,
                selected: active,
                semanticsLabel: joinSemanticsLabel(p.title, sub),
                builder: (_, _, _) => bistreColumn([
                  InkText.label(p.title, color: tc, singleLine: true),
                  if (sub.isNotEmpty)
                    InkText.caption(sub, color: muted, singleLine: true),
                ], start: true),
              ),
              control: bistreWrap(widget.actions, center: true),
            ),
          ),
        ),
      ),
    );
  }
}
