import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Searchable vertical multi-select tag picker built on [FolioOverlay] and [FuzzySearchIndex].
/// Scales cleanly to unlimited tags without horizontal chip wrapping or comma parsing.
class PromptTagPicker extends StatefulWidget {
  const PromptTagPicker({
    super.key,
    required this.selectedTags,
    required this.availableTags,
    required this.onChanged,
    required this.semanticsLabel,
    required this.placeholder,
    this.focusNode,
    this.reduceMotionOverride = false,
  });

  final List<String> selectedTags;
  final List<String> availableTags;
  final ValueChanged<List<String>> onChanged;
  final String semanticsLabel, placeholder;
  final FocusNode? focusNode;
  final bool reduceMotionOverride;

  @override
  State<PromptTagPicker> createState() => _PromptTagPickerState();
}

class _PromptTagPickerState extends State<PromptTagPicker> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'prompt_tag_search');
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _itemKeys = <int, GlobalKey>{};
  FocusNode? _ownedFocus;

  bool _open = false;
  int _highlightedIndex = 0;

  FocusNode get _triggerFocus =>
      widget.focusNode ??
      (_ownedFocus ??= FocusNode(debugLabel: 'prompt_tags'));

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _scrollCtrl.dispose();
    _ownedFocus?.dispose();
    super.dispose();
  }

  List<String> _allKnownTags() {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in [...widget.selectedTags, ...widget.availableTags]) {
      final norm = raw.trim().toLowerCase();
      if (norm.isNotEmpty && seen.add(norm)) out.add(norm);
    }
    return out;
  }

  List<String> _filteredTags(List<String> all) {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty) return all;
    return FuzzySearchIndex<String>(
      all,
      fieldsOf: (t) => <String>[t],
    ).search(q);
  }

  String? _creatableTag(List<String> all) {
    final norm = _searchCtrl.text.trim().toLowerCase().replaceAll(',', '');
    if (norm.isEmpty || all.contains(norm)) return null;
    return norm;
  }

  void _openMenu() {
    setState(() {
      _open = true;
      _highlightedIndex = 0;
    });
    _popover.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _open) _searchFocus.requestFocus();
    });
  }

  void _closeMenu({bool restoreFocus = false}) {
    if (_open) setState(() => _open = false);
    _popover.hide();
    _searchCtrl.clear();
    if (restoreFocus && mounted) _triggerFocus.requestFocus();
  }

  void _toggleTag(String tag) {
    final norm = tag.trim().toLowerCase();
    if (norm.isEmpty) return;
    final next = List<String>.of(widget.selectedTags);
    if (next.contains(norm)) {
      next.remove(norm);
    } else {
      next.add(norm);
    }
    widget.onChanged(next);
  }

  void _createAndSelect(String tag) {
    if (!widget.selectedTags.contains(tag)) {
      widget.onChanged(<String>[...widget.selectedTags, tag]);
    }
    setState(() {
      _searchCtrl.clear();
      _highlightedIndex = 0;
    });
    _searchFocus.requestFocus();
  }

  KeyEventResult _handleMenuKey(
    KeyEvent event,
    List<String> filtered,
    String? creatable,
  ) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _closeMenu(restoreFocus: true);
      return KeyEventResult.handled;
    }
    final count = filtered.length + (creatable != null ? 1 : 0);
    if (count == 0) return KeyEventResult.ignored;
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex,
      itemCount: count,
      allowHomeEnd: _searchCtrl.text.isEmpty,
      composingValue: _searchCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    setState(() => _highlightedIndex = next);
    BistreListboxScroll.revealKeyedItem(context, _itemKeys[next]);
    return KeyEventResult.handled;
  }

  void _activateHighlighted(List<String> filtered, String? creatable) {
    final count = filtered.length + (creatable != null ? 1 : 0);
    if (count == 0) return;
    final idx = _highlightedIndex.clamp(0, count - 1);
    if (idx < filtered.length) {
      _toggleTag(filtered[idx]);
    } else if (creatable != null) {
      _createAndSelect(creatable);
    }
  }

  String _summaryText() {
    final tags = widget.selectedTags;
    if (tags.isEmpty) return widget.placeholder;
    if (tags.length <= 3) return tags.join(' \u00B7 ');
    return '${tags.take(2).join(' \u00B7 ')} +${tags.length - 2}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasSelection = widget.selectedTags.isNotEmpty;
    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildPopover,
      child: CompositedTransformTarget(
        link: _link,
        child: BistreInteractive(
          key: const Key('prompt_editor_tags_trigger'),
          focusNode: _triggerFocus,
          semanticsLabel: widget.semanticsLabel,
          semanticsValue: _summaryText(),
          expanded: _open,
          showDefaultFocusRing: false,
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.arrowDown): ActivateIntent(),
          },
          onTap: () => _open ? _closeMenu(restoreFocus: true) : _openMenu(),
          builder: (_, hovered, focused) => DecoratedBox(
            decoration: BoxDecoration(
              color: _open || hovered ? theme.bgElevated : theme.bgCanvas,
              borderRadius: BistreRadius.card,
              border: Border.all(
                color: focused || _open
                    ? theme.accentBrass
                    : theme.borderControl,
                width: focused || _open ? 1.5 : 1.0,
              ),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 38),
              child: BistreSpacing.xy(12, 8).pad(
                bistreRow(
                  [
                    InkText.compact(
                      _summaryText(),
                      color: hasSelection ? theme.inkPrimary : theme.inkMuted,
                      singleLine: true,
                    ).exp,
                    if (hasSelection)
                      bistrePanel(
                        BistreHsv.blendOver(
                          theme.accentBrass.withValues(
                            alpha: theme.isDark ? 0.18 : 0.11,
                          ),
                          theme.bgElevated,
                        ),
                        radius: BistreRadius.full,
                        padding: BistreSpacing.xy(7, 1),
                        child: InkText.caption(
                          '${widget.selectedTags.length}',
                          color: theme.accentBrass,
                          fontWeight: FontWeight.w600,
                          tabularFigures: true,
                        ),
                      ),
                    BistreIcon(
                      _open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
                      size: 13,
                      color: theme.inkSecondary,
                    ),
                  ],
                  spacing: BistreSpacing.s8,
                  max: true,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final all = _allKnownTags();
    final filtered = _filteredTags(all);
    final creatable = _creatableTag(all);
    final total = filtered.length + (creatable != null ? 1 : 0);
    final safeIdx = total == 0 ? 0 : _highlightedIndex.clamp(0, total - 1);
    final triggerBox = this.context.findRenderObject();
    final triggerW = triggerBox is RenderBox && triggerBox.hasSize
        ? triggerBox.size.width
        : 260.0;
    final menuW = PopoverPlacement.popoverWidthFor(
      context,
      math.max(triggerW, 240.0),
    );

    return BistreAnchoredPopover(
      anchorContext: this.context,
      link: _link,
      onDismiss: () => _closeMenu(restoreFocus: true),
      preferredWidth: menuW,
      minWidth: menuW,
      preferredMaxHeight: 248,
      reduceMotionOverride: widget.reduceMotionOverride,
      surfaceKey: const Key('prompt_editor_tags_menu'),
      padding: const EdgeInsetsDirectional.all(6),
      borderRadius: BistreRadius.r10,
      verticalGap: 4,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, ev) => _handleMenuKey(ev, filtered, creatable),
        child: bistreColumn([
          QuillInput(
            key: const Key('prompt_editor_tags_search'),
            controller: _searchCtrl,
            focusNode: _searchFocus,
            placeholder: widget.placeholder,
            semanticsLabel: widget.semanticsLabel,
            maxLines: 1,
            compact: true,
            leading: BistreUiIcon.search.glyph(13, theme.inkSecondary),
            trailing: _searchCtrl.text.isEmpty
                ? null
                : bistreCloseButton(l10n.t(L10nKey.settingsClearSearch), () {
                    setState(() {
                      _searchCtrl.clear();
                      _highlightedIndex = 0;
                    });
                    _searchFocus.requestFocus();
                  }, size: 12),
            onChanged: (_) => setState(() => _highlightedIndex = 0),
            onSubmitted: () => _activateHighlighted(filtered, creatable),
          ),
          const SizedBox(height: 6),
          const FolioDivider(),
          const SizedBox(height: 4),
          if (total == 0)
            BistreLiveStatus.text(
              l10n.t(L10nKey.commonNoMatches),
              padding: BistreSpacing.xy(10, 10),
              debounce: BistreLiveStatus.defaultDebounce,
            )
          else
            Flexible(
              child: ScrollEdgeFade.singleChild(
                controller: _scrollCtrl,
                child: bistreColumn([
                  for (var i = 0; i < filtered.length; i++)
                    _buildTagRow(theme, filtered[i], i, safeIdx),
                  if (creatable != null)
                    _buildCreateRow(
                      theme,
                      l10n,
                      creatable,
                      filtered.length,
                      safeIdx,
                    ),
                ]),
              ),
            ),
        ]),
      ),
    );
  }

  Widget _buildTagRow(
    BistreThemeData theme,
    String tag,
    int index,
    int safeIdx,
  ) {
    final selected = widget.selectedTags.contains(tag);
    final highlighted = index == safeIdx;
    return KeyedSubtree(
      key: _itemKeys.putIfAbsent(index, GlobalKey.new),
      child: BistreInteractive(
        key: ValueKey<String>('prompt_tag_option_$tag'),
        onTap: () => _toggleTag(tag),
        selected: selected,
        semanticsLabel: tag,
        showDefaultFocusRing: false,
        onHoverChanged: (inside) {
          if (inside && _highlightedIndex != index) {
            setState(() => _highlightedIndex = index);
          }
        },
        builder: (_, _, focused) => DecoratedBox(
          decoration: BoxDecoration(
            color: highlighted || selected ? theme.hoverTint : null,
            borderRadius: BistreRadius.chip,
            border: menuFocusBorder(theme, focused: highlighted || focused),
          ),
          child: BistreSpacing.xy(10, 7).pad(
            bistreRow(
              [
                InkText.compact(
                  tag,
                  color: selected ? theme.inkPrimary : theme.inkSecondary,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  singleLine: true,
                ).exp,
                if (selected) BistreUiIcon.check.glyph(13, theme.accentBrass),
              ],
              spacing: BistreSpacing.s8,
              max: true,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCreateRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String tag,
    int index,
    int safeIdx,
  ) {
    final highlighted = index == safeIdx;
    final label = l10n.t(L10nKey.composerPromptsTagsAdd, {'tag': tag});
    return KeyedSubtree(
      key: _itemKeys.putIfAbsent(index, GlobalKey.new),
      child: BistreInteractive(
        key: const Key('prompt_tag_create_option'),
        onTap: () => _createAndSelect(tag),
        semanticsLabel: label,
        showDefaultFocusRing: false,
        onHoverChanged: (inside) {
          if (inside && _highlightedIndex != index) {
            setState(() => _highlightedIndex = index);
          }
        },
        builder: (_, _, focused) => DecoratedBox(
          decoration: BoxDecoration(
            color: highlighted ? theme.hoverTint : null,
            borderRadius: BistreRadius.chip,
            border: menuFocusBorder(theme, focused: highlighted || focused),
          ),
          child: BistreSpacing.xy(10, 7).pad(
            bistreRow(
              [
                BistreUiIcon.plus.glyph(13, theme.accentBrass),
                InkText.compact(
                  label,
                  color: theme.accentBrass,
                  fontWeight: FontWeight.w600,
                  singleLine: true,
                ).exp,
              ],
              spacing: BistreSpacing.s8,
              max: true,
            ),
          ),
        ),
      ),
    );
  }
}
