import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/mcp_permission_helpers.dart'
    show cachedMcpToolsFor, updateMcpServerConfig;
import '../model_picker/model_picker_metadata.dart' show activeRailDecoration;

/// Bounded, fuzzy-searchable MCP server toggle list rendered inside [ComposerToolsPanel].
class ComposerMcpServersSection extends StatefulWidget {
  const ComposerMcpServersSection({
    super.key,
    required this.controller,
    required this.toolsOff,
  });

  final FolioController controller;
  final bool toolsOff;

  @override
  State<ComposerMcpServersSection> createState() =>
      _ComposerMcpServersSectionState();
}

class _ComposerMcpServersSectionState extends State<ComposerMcpServersSection> {
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final _scrollCtrl = ScrollController();
  String _query = '', _cachedKey = '';
  int _highlightedIndex = 0;
  bool _keyboardHighlight = false;
  FuzzySearchIndex<EngineMcpServerConfig>? _index;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  FuzzySearchIndex<EngineMcpServerConfig> _ensureIndex(
    List<EngineMcpServerConfig> servers,
  ) {
    final ctrl = widget.controller;
    final key = [
      for (final s in servers)
        '${s.id}:${s.name}:${s.transport}:${cachedMcpToolsFor(ctrl, s.id).length}',
    ].join('|');
    if (_index != null && _cachedKey == key) return _index!;
    _cachedKey = key;
    return _index = FuzzySearchIndex<EngineMcpServerConfig>(
      servers,
      fieldsOf: (s) => [s.name, s.transport, ...cachedMcpToolsFor(ctrl, s.id)],
    );
  }

  void _toggle(EngineMcpServerConfig srv, [bool? enabled]) => unawaited(
    updateMcpServerConfig(
      widget.controller,
      srv.copyWith(enabled: enabled ?? !srv.enabled),
      quiet: true,
    ),
  );

  KeyEventResult _handleKey(
    KeyEvent event,
    List<EngineMcpServerConfig> filtered,
  ) {
    if ((event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        filtered.isEmpty) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.enter &&
        !isImeComposing(_searchCtrl.value)) {
      _toggle(filtered[_highlightedIndex.clamp(0, filtered.length - 1)]);
      return KeyEventResult.handled;
    }
    final next = BistreListboxStep.nextIndex(
      event,
      currentIndex: _highlightedIndex,
      itemCount: filtered.length,
      allowHomeEnd: _searchCtrl.text.isEmpty,
      allowRepeat: true,
      composingValue: _searchCtrl.value,
    );
    if (next == null) return KeyEventResult.ignored;
    setState(() {
      _highlightedIndex = next;
      _keyboardHighlight = true;
    });
    BistreListboxScroll.revealScrollIndex(
      context,
      _scrollCtrl,
      index: next,
      itemCount: filtered.length,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
    );
    return KeyEventResult.handled;
  }

  Widget _buildServerRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineMcpServerConfig srv,
    int index,
    bool highlighted,
  ) {
    final ctrl = widget.controller;
    final toolCount = cachedMcpToolsFor(ctrl, srv.id).length;
    final active = srv.enabled && !widget.toolsOff;
    return BistreInteractive(
      onTap: () => _toggle(srv),
      selected: highlighted,
      semanticsLabel: srv.name,
      onHoverChanged: (inside) {
        if (inside && (_highlightedIndex != index || _keyboardHighlight)) {
          setState(() {
            _highlightedIndex = index;
            _keyboardHighlight = false;
          });
        }
      },
      builder: (_, hovered, _) => DecoratedBox(
        decoration: activeRailDecoration(
          theme,
          selected: active,
          hovered: hovered,
          highlighted: highlighted,
        ),
        child: BistreSpacing.steb(8, 5, 4, 5).pad(
          LabelControlLayout(
            gap: 8,
            stackGap: 4,
            label: bistreRow(
              [
                bistreDot(active ? theme.statusOk : theme.inkMuted, 6),
                bistreColumn([
                  InkText.caption(
                    srv.name,
                    color: active ? theme.inkPrimary : theme.inkMuted,
                    fontWeight: active ? FontWeight.w500 : FontWeight.w400,
                    singleLine: true,
                  ),
                  if (toolCount > 0)
                    InkText.caption(
                      l10n.t(L10nKey.settingsAgentMcpToolsCount, {
                        'count': toolCount,
                      }),
                      color: theme.inkMuted,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                ], start: true).exp,
              ],
              spacing: 8,
              max: true,
            ),
            control: BistreSwitch(
              key: ValueKey('composer_mcp_toggle_${srv.id}'),
              value: srv.enabled,
              semanticsLabel: srv.name,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              onChanged: (on) => _toggle(srv, on),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSearchInput(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<EngineMcpServerConfig> filtered,
    int safeIdx,
  ) => QuillInput(
    key: const Key('composer_mcp_search'),
    controller: _searchCtrl,
    focusNode: _searchFocus,
    placeholder: l10n.t(L10nKey.settingsAgentMcpSearchServers),
    semanticsLabel: l10n.t(L10nKey.settingsAgentMcpSearchServers),
    maxLines: 1,
    compact: true,
    submitOnEnter: false,
    leading: BistreUiIcon.search.glyph(12, theme.inkSecondary),
    trailing: _query.isEmpty
        ? null
        : bistreCloseButton(
            l10n.t(L10nKey.settingsClearSearch),
            () {
              _searchCtrl.clear();
              setState(() {
                _query = '';
                _highlightedIndex = 0;
              });
            },
            size: 11,
            dimension: 20,
          ),
    onSubmitted: () {
      if (filtered.isNotEmpty) _toggle(filtered[safeIdx]);
    },
    onChanged: (v) => setState(() {
      _query = v;
      _highlightedIndex = 0;
      _keyboardHighlight = true;
    }),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final servers = widget.controller.mcpServers;
    final trimmed = _query.trim();
    final filtered = trimmed.isEmpty
        ? servers
        : _ensureIndex(servers).search(trimmed);
    final safeIdx = filtered.isEmpty
        ? 0
        : _highlightedIndex.clamp(0, filtered.length - 1);
    final countText = trimmed.isNotEmpty
        ? '${filtered.length} / ${servers.length}'
        : '${servers.where((s) => s.enabled).length} / ${servers.length}';

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleKey(event, filtered),
      child: bistreColumn([
        BistreListboxLiveAnnouncement(
          announcement: _keyboardHighlight && filtered.isNotEmpty
              ? filtered[safeIdx].name
              : '',
        ),
        bistreRow(
          [
            BistreUiIcon.mcpPlug.glyph(12, theme.inkSecondary),
            InkText.caption(
              l10n.t(L10nKey.settingsSubtabAgentMcp),
              color: theme.inkSecondary,
              isHeader: true,
            ).exp,
            Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                countText,
                key: const Key('composer_mcp_count'),
                color: theme.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
            ),
          ],
          spacing: 6,
          max: true,
        ),
        if (servers.length > 4)
          _buildSearchInput(theme, l10n, filtered, safeIdx),
        if (filtered.isEmpty)
          BistreLiveStatus.text(
            l10n.t(L10nKey.commonNoMatches),
            color: theme.inkMuted,
            padding: BistreSpacing.xy(2, 6),
            debounce: BistreLiveStatus.defaultDebounce,
          )
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 220),
            child: ScrollEdgeFade(
              fadeColor: theme.bgElevated,
              child: ListView.separated(
                key: const Key('composer_mcp_list'),
                controller: _scrollCtrl,
                shrinkWrap: filtered.length <= 5,
                padding: EdgeInsetsDirectional.zero,
                itemCount: filtered.length,
                separatorBuilder: (_, _) => const FolioDivider(),
                itemBuilder: (_, i) => _buildServerRow(
                  theme,
                  l10n,
                  filtered[i],
                  i,
                  _keyboardHighlight && i == safeIdx,
                ),
              ),
            ),
          ),
      ], spacing: 6),
    );
  }
}
