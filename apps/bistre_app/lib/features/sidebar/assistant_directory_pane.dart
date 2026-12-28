import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_controls.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/fuzzy_search.dart';
import '../../design/motion/bistre_motion_widgets.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';
import 'assistant_detail_pane.dart';
import 'folio_sidebar_rows.dart';
import 'folio_sidebar_sections.dart';

/// Unlimited-item vertical Assistant directory for the sidebar Assistant tab.
///
/// Features built-in diacritic-tolerant fuzzy search, tabular item counts,
/// `1 px` hairline row rules, `2.5 px` start-edge `accentBrass` active rail,
/// quiet borderless actions at rest, virtualized `ListView.separated`, and a
/// responsive wide-desktop master-detail pane (`>= 820 dp`).
class AssistantDirectoryPane extends StatefulWidget {
  const AssistantDirectoryPane({
    super.key,
    required this.controller,
    required this.onSelectAssistant,
    required this.onCreateAssistant,
    required this.onEditAssistant,
    required this.onDeleteAssistant,
  });

  final FolioController controller;
  final ValueChanged<EngineAssistant> onSelectAssistant;
  final VoidCallback onCreateAssistant;
  final ValueChanged<EngineAssistant> onEditAssistant;
  final ValueChanged<EngineAssistant> onDeleteAssistant;

  @override
  State<AssistantDirectoryPane> createState() => _AssistantDirectoryPaneState();
}

class _AssistantDirectoryPaneState extends State<AssistantDirectoryPane> {
  static const double _kMasterDetailBreakpoint = 820.0;

  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  bool _searchFocused = false;
  String _query = '';
  String? _inspectedId;
  List<EngineAssistant> _indexedSource = const <EngineAssistant>[];
  FuzzySearchIndex<EngineAssistant> _index = FuzzySearchIndex<EngineAssistant>(
    const <EngineAssistant>[],
    fieldsOf: _searchFields,
  );

  static List<String> _searchFields(EngineAssistant a) => <String>[
    a.name,
    a.roleSubtitle,
    a.defaultModelId,
    a.systemPrompt,
  ];

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onSearchFocus);
    _syncIndex(widget.controller.assistants);
  }

  @override
  void dispose() {
    _searchFocus.removeListener(_onSearchFocus);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onSearchFocus() {
    if (_searchFocused != _searchFocus.hasFocus) {
      setState(() => _searchFocused = _searchFocus.hasFocus);
    }
  }

  void _syncIndex(List<EngineAssistant> assistants) {
    if (identical(_indexedSource, assistants)) return;
    _indexedSource = assistants;
    _index = FuzzySearchIndex<EngineAssistant>(
      assistants,
      fieldsOf: _searchFields,
    );
  }

  void _clearSearch() {
    _searchCtrl.clear();
    setState(() => _query = '');
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int visibleCount,
    int totalCount,
  ) {
    final countText = _query.trim().isEmpty
        ? '$totalCount'
        : '$visibleCount / $totalCount';
    return BistreSpacing.steb(12, 2, 12, 8).pad(
      SizedBox(
        width: double.infinity,
        child: bistreWrap(
          [
            Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                countText,
                key: const Key('sidebar_assistant_count'),
                color: theme.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
            ),
            _QuietAddAssistantAction(
              label: l10n.t(L10nKey.settingsAssistantsCreateAction),
              onPressed: widget.onCreateAssistant,
            ),
          ],
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          center: true,
        ),
      ),
    );
  }

  Widget _buildSearchBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final fill = _searchFocused || theme.reducedEffects
        ? theme.bgElevated
        : theme.recessedSurfaceOn(theme.bgSurface, lightDepth: 0.05);
    final border = _searchFocused
        ? theme.accentBrass
        : (theme.reducedEffects ? theme.borderControl : theme.borderHairline);
    return BistreSpacing.steb(12, 0, 12, 8).pad(
      EaseDecoration(
        decoration: bistreBox(
          color: fill,
          radius: BistreRadius.control,
          borderColor: border,
          borderWidth: 1,
        ),
        child: BistreSpacing.xy(10, 5).pad(
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 24),
            child: bistreRow([
              BistreUiIcon.search.glyph(
                14,
                _searchFocused ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 8),
              QuillInput(
                key: const Key('sidebar_assistant_search'),
                controller: _searchCtrl,
                focusNode: _searchFocus,
                placeholder: l10n.t(L10nKey.sidebarAssistantsSearchPlaceholder),
                semanticsLabel: l10n.t(
                  L10nKey.sidebarAssistantsSearchPlaceholder,
                ),
                maxLines: 1,
                submitOnEnter: false,
                frameless: true,
                showFocusBorder: false,
                onSubmitted: () {},
                onChanged: (v) => setState(() => _query = v),
              ).exp,
              if (_query.isNotEmpty)
                bistreCloseButton(
                  l10n.t(L10nKey.settingsClearSearch),
                  _clearSearch,
                  size: 12,
                  dimension: 24,
                ),
            ], max: true),
          ),
        ),
      ),
    );
  }

  EngineAssistant? _resolveInspected(
    List<EngineAssistant> filtered,
    String activeId,
  ) {
    if (filtered.isEmpty) return null;
    if (_inspectedId != null) {
      for (final a in filtered) {
        if (a.id == _inspectedId) return a;
      }
    }
    for (final a in filtered) {
      if (a.id == activeId) return a;
    }
    return filtered.first;
  }

  Widget _buildRosterPane(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    List<EngineAssistant> all,
    List<EngineAssistant> filtered, {
    required bool canDelete,
    required bool wideSplit,
    required String? inspectedId,
  }) => bistreColumn([
    _buildHeader(theme, l10n, filtered.length, all.length),
    _buildSearchBar(theme, l10n),
    BistreSpacing.xy(12, 0).pad(const FolioDivider()),
    if (filtered.isEmpty)
      FolioEmptyState(
        key: const Key('sidebar_assistant_empty_state'),
        icon: _query.trim().isNotEmpty
            ? BistreUiIcon.search
            : BistreUiIcon.assistant,
        title: _query.trim().isNotEmpty
            ? l10n.t(L10nKey.commonNoMatches)
            : l10n.t(L10nKey.settingsAssistantsCreateAction),
        actionLabel: _query.trim().isNotEmpty
            ? l10n.t(L10nKey.settingsClearSearch)
            : l10n.t(L10nKey.settingsAssistantsCreateAction),
        actionKey: ValueKey<String>(
          _query.trim().isNotEmpty
              ? 'sidebar_assistant_clear_search'
              : 'sidebar_assistant_empty_create',
        ),
        onAction: _query.trim().isNotEmpty
            ? _clearSearch
            : widget.onCreateAssistant,
        announce: true,
        padding: BistreSpacing.sym(12, 20),
      )
    else
      RepaintBoundary(
        child: FolioSwitchTransition(
          transitionKey: _query.trim().isEmpty ? 'all' : 'filtered',
          beginOffset: const Offset(0, 0.015),
          beginOpacity: 0.35,
          duration: BistreMotion.micro,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          child: ListView.separated(
            key: const Key('sidebar_assistant_list'),
            padding: kSidebarListPadding,
            scrollCacheExtent: const ScrollCacheExtent.pixels(160),
            addAutomaticKeepAlives: false,
            itemCount: filtered.length,
            separatorBuilder: (_, _) =>
                BistreSpacing.xy(10, 0).pad(const FolioDivider()),
            itemBuilder: (_, index) {
              final assistant = filtered[index];
              final hasOverrides = ctrl.assistantCatalogController
                  .assistantToolsFor(assistant.id)
                  .hasCustomOverrides;
              final isSelected = wideSplit
                  ? inspectedId == assistant.id
                  : ctrl.activeAssistantId == assistant.id;
              return AssistantListTile(
                key: ValueKey<String>('assistant_tile_${assistant.id}'),
                assistant: assistant,
                isSelected: isSelected,
                hasToolOverrides: hasOverrides,
                canDelete: canDelete,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                onTap: () {
                  if (wideSplit) setState(() => _inspectedId = assistant.id);
                  widget.onSelectAssistant(assistant);
                },
                onEdit: () => widget.onEditAssistant(assistant),
                onDelete: canDelete
                    ? () => widget.onDeleteAssistant(assistant)
                    : null,
              );
            },
          ),
        ),
      ).exp,
  ], max: true);

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final all = ctrl.assistants;
    _syncIndex(all);
    final filtered = _query.trim().isEmpty ? all : _index.search(_query);
    final canDelete = all.length > 1;

    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveW = constraints.maxWidth / textScaleOf(context);
        final wideSplit =
            effectiveW >= _kMasterDetailBreakpoint &&
            !isPhoneWidth(context) &&
            filtered.isNotEmpty;
        final inspected = wideSplit
            ? _resolveInspected(filtered, ctrl.activeAssistantId)
            : null;
        final roster = _buildRosterPane(
          theme,
          l10n,
          ctrl,
          all,
          filtered,
          canDelete: canDelete,
          wideSplit: wideSplit,
          inspectedId: inspected?.id,
        );
        if (!wideSplit || inspected == null) return roster;
        final dividerColor = theme.reducedEffects
            ? theme.borderControl
            : theme.borderHairline;
        return Row(
          key: const Key('assistant_studio_master_detail'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(flex: 5, child: roster),
            Expanded(
              flex: 7,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: BorderDirectional(
                    start: BorderSide(color: dividerColor),
                  ),
                ),
                child: FolioSwitchTransition(
                  transitionKey: inspected.id,
                  beginOffset: const Offset(0, 0.015),
                  beginOpacity: 0.25,
                  duration: BistreMotion.micro,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  child: AssistantDetailPane(
                    controller: ctrl,
                    assistant: inspected,
                    canDelete: canDelete,
                    onEdit: () => widget.onEditAssistant(inspected),
                    onDelete: canDelete
                        ? () => widget.onDeleteAssistant(inspected)
                        : null,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _QuietAddAssistantAction extends StatelessWidget {
  const _QuietAddAssistantAction({
    required this.label,
    required this.onPressed,
  });

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return AdaptiveTapTarget(
      child: BistreInteractive(
        key: const Key('sidebar_add_assistant_btn'),
        semanticsLabel: label,
        onTap: onPressed,
        builder: (_, hovered, focused) => EaseDecoration(
          decoration: bistreBox(
            color: hovered ? theme.hoverTint : null,
            radius: BistreRadius.chip,
            borderColor: focused
                ? theme.accentBrass
                : (theme.reducedEffects ? theme.borderControl : null),
            borderWidth: 1,
          ),
          child: BistreSpacing.xy(8, 5).pad(
            bistreRow([
              BistreUiIcon.plus.glyph(12, theme.accentBrass),
              Flexible(
                child: InkText.caption(
                  label,
                  color: theme.inkPrimary,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ),
              ),
            ], spacing: 5),
          ),
        ),
      ),
    );
  }
}
