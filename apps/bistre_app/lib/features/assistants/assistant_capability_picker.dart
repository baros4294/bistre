import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_dropdown.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/bistre_keyboard_listbox.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/formatters.dart';
import '../../design/layout/fuzzy_search.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/bistre_live_status.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'assistant_editor_helpers.dart';

const List<String?> _kPermissionCycle = <String?>[null, 'allow', 'ask', 'off'];

/// Unlimited-item vertical Capability, Built-In Tool, and MCP Assignment picker
/// backed by [FuzzySearchIndex] with instant tabular match counts, directional
/// active rubric rails, and full Up/Down/Enter/Escape keyboard navigation.
class AssistantCapabilityPicker extends StatefulWidget {
  const AssistantCapabilityPicker({
    super.key,
    required this.controller,
    required this.config,
    required this.onChanged,
  });

  final FolioController controller;
  final AssistantToolConfig config;
  final ValueChanged<AssistantToolConfig> onChanged;

  @override
  State<AssistantCapabilityPicker> createState() =>
      _AssistantCapabilityPickerState();
}

class _AssistantCapabilityPickerState extends State<AssistantCapabilityPicker> {
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final _scrollCtrl = ScrollController();
  bool _searchFocused = false, _keyboardNavigated = false;
  int _highlightedIndex = 0;
  String _query = '';
  List<AssistantCapabilityItem> _items = const <AssistantCapabilityItem>[];
  FuzzySearchIndex<AssistantCapabilityItem> _index =
      FuzzySearchIndex<AssistantCapabilityItem>(
        const <AssistantCapabilityItem>[],
        fieldsOf: _fieldsOf,
      );
  Object? _indexSignature;

  static List<String> _fieldsOf(AssistantCapabilityItem item) =>
      item.searchFields;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onSearchFocus);
  }

  @override
  void dispose() {
    _searchFocus.removeListener(_onSearchFocus);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onSearchFocus() {
    final next = _searchFocus.hasFocus;
    if (_searchFocused != next || (!next && _keyboardNavigated)) {
      setState(() {
        _searchFocused = next;
        if (!next) _keyboardNavigated = false;
      });
    }
  }

  void _syncItems(BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    final sig = Object.hash(
      l10n.t(L10nKey.settingsAssistantsKindBuiltin),
      ctrl.mcpServers.length,
      ctrl.catalog.mcpCachedTools.length,
      Object.hashAll(ctrl.mcpServers.map((s) => s.id)),
    );
    if (_indexSignature == sig) return;
    _indexSignature = sig;
    _items = buildAssistantCapabilityItems(ctrl, l10n);
    _index = FuzzySearchIndex<AssistantCapabilityItem>(
      _items,
      fieldsOf: _fieldsOf,
    );
  }

  void _cyclePermission(String toolKey) {
    final current = widget.config.toolPermissions[toolKey];
    final idx = _kPermissionCycle.indexOf(current);
    final nextVal = _kPermissionCycle[(idx + 1) % _kPermissionCycle.length];
    final nextPerms = Map<String, String>.from(widget.config.toolPermissions);
    if (nextVal == null) {
      nextPerms.remove(toolKey);
    } else {
      nextPerms[toolKey] = nextVal;
    }
    widget.onChanged(widget.config.copyWith(toolPermissions: nextPerms));
  }

  void _clearSearch() {
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _highlightedIndex = 0;
    });
  }

  void _moveHighlight(int next, int count) {
    setState(() {
      _highlightedIndex = next;
      _keyboardNavigated = true;
    });
    BistreListboxScroll.revealScrollIndex(
      context,
      _scrollCtrl,
      index: next,
      itemCount: count,
    );
  }

  KeyEventResult _handleSearchKey(
    List<AssistantCapabilityItem> filtered,
    int safeIdx,
    KeyEvent event,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey, len = filtered.length;
    if (len > 0 && key == LogicalKeyboardKey.arrowDown) {
      _moveHighlight((safeIdx + 1) % len, len);
      return KeyEventResult.handled;
    }
    if (len > 0 && key == LogicalKeyboardKey.arrowUp) {
      _moveHighlight((safeIdx - 1 + len) % len, len);
      return KeyEventResult.handled;
    }
    if (len > 0 &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter)) {
      _cyclePermission(filtered[safeIdx].key);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && _query.isNotEmpty) {
      _clearSearch();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  int get _overrideCount =>
      widget.config.toolPermissions.length +
      (widget.config.trustPreset != null ? 1 : 0);

  Widget _buildSearchRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<AssistantCapabilityItem> filtered,
    int safeIdx,
  ) {
    final fill = _searchFocused || theme.reducedEffects
        ? theme.bgElevated
        : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.045);
    final border = _searchFocused
        ? theme.accentBrass
        : (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
    final countText = _query.trim().isEmpty
        ? '${_items.length}'
        : '${filtered.length} / ${_items.length}';
    final placeholder = l10n.t(L10nKey.settingsAssistantsCapabilitiesSearch);

    return Focus(
      onKeyEvent: (_, event) => _handleSearchKey(filtered, safeIdx, event),
      child: EaseDecoration(
        decoration: bistreBox(
          color: fill,
          radius: BistreRadius.control,
          borderColor: border,
          borderWidth: 1,
        ),
        child: BistreSpacing.xy(10, 6).pad(
          bistreRow(
            [
              BistreUiIcon.search.glyph(
                13,
                _searchFocused ? theme.accentBrass : theme.inkSecondary,
              ),
              QuillInput(
                key: const Key('assistant_capabilities_search_input'),
                controller: _searchCtrl,
                focusNode: _searchFocus,
                placeholder: placeholder,
                semanticsLabel: placeholder,
                maxLines: 1,
                submitOnEnter: false,
                frameless: true,
                showFocusBorder: false,
                onSubmitted: () {},
                onChanged: (v) => setState(() {
                  _query = v;
                  _highlightedIndex = 0;
                }),
              ).exp,
              Directionality(
                textDirection: TextDirection.ltr,
                child: InkText.caption(
                  countText,
                  key: const Key('assistant_capabilities_match_count'),
                  color: theme.inkMuted,
                  tabularFigures: true,
                  singleLine: true,
                ),
              ),
              if (_query.isNotEmpty)
                bistreCloseButton(
                  l10n.t(L10nKey.settingsClearSearch),
                  _clearSearch,
                  size: 12,
                  dimension: 24,
                ),
            ],
            spacing: 6,
            max: true,
          ),
        ),
      ),
    );
  }

  Widget _buildCapabilityRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    AssistantCapabilityItem item,
    bool highlighted,
  ) {
    final perm = widget.config.toolPermissions[item.key];
    final (permLabel, permInk, railColor) = resolveAssistantPermPresentation(
      theme,
      l10n,
      perm,
    );
    final isCustom = perm != null;

    return AdaptiveTapTarget(
      compact: true,
      child: BistreInteractive(
        key: ValueKey<String>('assistant_cap_row_${item.key}'),
        onTap: () => _cyclePermission(item.key),
        semanticsLabel: '${item.label}, $permLabel',
        builder: (_, hovered, focused) {
          final showWash = hovered || focused || highlighted;
          final Color? activeRail = (railColor != null || showWash)
              ? (theme.reducedEffects
                    ? theme.borderControl
                    : (railColor ?? theme.accentBrass))
              : null;
          return Stack(
            children: [
              EaseDecoration(
                decoration: BoxDecoration(
                  color: showWash ? theme.hoverTint : null,
                  borderRadius: BistreRadius.chip,
                ),
                child: BistreSpacing.steb(10, 7, 8, 7).pad(
                  bistreRow(
                    [
                      item.icon.glyph(
                        13,
                        isCustom ? permInk : theme.inkSecondary,
                      ),
                      bistreColumn([
                        InkText.compact(
                          item.label,
                          color: theme.inkPrimary,
                          fontWeight: isCustom
                              ? FontWeight.w600
                              : FontWeight.w500,
                          singleLine: true,
                        ),
                        InkText.caption(
                          item.kindLabel,
                          color: theme.inkMuted,
                          singleLine: true,
                        ),
                      ], spacing: 1).exp,
                      InkText.caption(
                        permLabel,
                        key: ValueKey<String>('assistant_cap_perm_${item.key}'),
                        color: permInk,
                        fontWeight: isCustom
                            ? FontWeight.w600
                            : FontWeight.w500,
                        singleLine: true,
                      ),
                    ],
                    spacing: BistreSpacing.s8,
                    max: true,
                  ),
                ),
              ),
              if (activeRail != null)
                PositionedDirectional(
                  start: 0,
                  top: 4,
                  bottom: 4,
                  width: 2.5,
                  child: ColoredBox(color: activeRail),
                ),
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    _syncItems(l10n);
    final filtered = _query.trim().isEmpty ? _items : _index.search(_query);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final overrides = _overrideCount;
    final trustOptions = <BistreDropdownOption<String>>[
      BistreDropdownOption<String>(
        value: '',
        label: l10n.t(L10nKey.settingsAssistantsUseGlobalDefault),
      ),
      ...trustPresetOptions(l10n),
    ];
    final header = bistreWrap(
      [
        bistreRow([
          BistreUiIcon.mcpPlug.glyph(13, theme.accentBrass),
          InkText.label(
            l10n.t(L10nKey.settingsAssistantsCapabilitiesSection),
            color: theme.inkSecondary,
            singleLine: true,
          ),
        ], spacing: 6),
        if (overrides > 0)
          bistreRow([
            Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                l10n.t(L10nKey.settingsAssistantsCapabilitiesOverridesCount, {
                  'count': overrides,
                }),
                key: const Key('assistant_capabilities_override_count'),
                color: theme.accentBrass,
                fontWeight: FontWeight.w600,
                tabularFigures: true,
                singleLine: true,
              ),
            ),
            buildAssistantQuietAction(
              theme,
              key: const Key('assistant_capabilities_reset_btn'),
              label: l10n.t(L10nKey.settingsAssistantsCapabilitiesReset),
              onTap: () => widget.onChanged(AssistantToolConfig.empty),
              reduceMotionOverride: widget.controller.reduceMotionOverride,
            ),
          ], spacing: 6),
      ],
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s4,
      alignment: WrapAlignment.spaceBetween,
      center: true,
    );

    return RepaintBoundary(
      key: const Key('assistant_capabilities_section'),
      child: bistreColumn([
        SizedBox(width: double.infinity, child: header),
        buildAssistantLabeledField(
          theme,
          l10n.t(L10nKey.settingsAssistantsTrustPresetLabel),
          BistreDropdown<String>(
            key: const Key('assistant_editor_trust_dropdown'),
            expand: true,
            alignStart: true,
            formField: true,
            searchable: true,
            semanticsLabel: l10n.t(L10nKey.settingsAssistantsTrustPresetLabel),
            options: trustOptions,
            selected: widget.config.trustPreset ?? '',
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onSelected: (v) => widget.onChanged(
              widget.config.copyWith(trustPreset: v.isEmpty ? null : v),
            ),
          ),
        ),
        _buildSearchRow(theme, l10n, filtered, safeIdx),
        if (filtered.isEmpty)
          BistreLiveStatus.text(
            l10n.t(L10nKey.commonNoMatches),
            color: theme.inkMuted,
            padding: BistreSpacing.xy(8, 14),
            textAlign: TextAlign.center,
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          SizedBox(
            height: math.min(filtered.length * 46.0, 204.0),
            child: ScrollEdgeFade(
              fadeColor: theme.bgElevated,
              child: ListView.separated(
                key: const Key('assistant_capabilities_list'),
                controller: _scrollCtrl,
                padding: EdgeInsetsDirectional.zero,
                itemCount: filtered.length,
                separatorBuilder: (_, _) => const FolioDivider(),
                itemBuilder: (_, index) => _buildCapabilityRow(
                  theme,
                  l10n,
                  filtered[index],
                  _keyboardNavigated && index == safeIdx,
                ),
              ),
            ),
          ),
      ], spacing: BistreSpacing.s8),
    );
  }
}
