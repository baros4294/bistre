import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../settings/shared/settings_helpers.dart' show providerLabIcon;
import 'model_picker_metadata.dart';

/// Footer action row in [ModelPickerPopover] to open Provider Settings.
Widget buildManageProvidersRow(
  BistreThemeData theme, {
  required String label,
  required VoidCallback onTap,
}) => BistreInteractive(
  semanticsLabel: label,
  onTap: onTap,
  builder: (_, hovered, _) => bistrePanel(
    hovered ? theme.hoverTint : null,
    radius: BistreRadius.control,
    padding: BistreSpacing.xy(10, 8),
    child: bistreRow(
      [
        const BistreIcon.accent(BistreUiIcon.settings, size: 14),
        InkText.label(label, color: theme.accentBrass, singleLine: true).exp,
      ],
      spacing: 8,
      max: true,
    ),
  ),
);

Widget _railTile(
  BistreThemeData theme,
  String label,
  VoidCallback onTap,
  Widget child, {
  Key? key,
  bool selected = false,
  bool highlighted = false,
  bool? expanded,
  double vPad = 7,
  double minHeight = 0,
  ValueChanged<bool>? onHoverChanged,
}) => BistreInteractive(
  key: key,
  selected: selected,
  semanticsLabel: label,
  expanded: expanded,
  onHoverChanged: onHoverChanged,
  onTap: onTap,
  builder: (_, hovered, focused) => EaseDecoration(
    decoration: activeRailDecoration(
      theme,
      selected: selected,
      hovered: hovered,
      highlighted: highlighted || focused,
    ),
    child: ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        heightFactor: 1,
        child: BistreSpacing.only(s: 10, e: 8, t: vPad, b: vPad).pad(child),
      ),
    ),
  ),
);

/// Collapsed footer disclosure in [ModelPickerPopover] listing unconfigured (`!p.isReady`) providers.
Widget buildModelPickerUnconfiguredFooter(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<EngineProvider> providers,
  required bool open,
  required VoidCallback onToggle,
  required ValueChanged<EngineProvider> onSelectProvider,
  bool reduceMotionOverride = false,
}) {
  final label = l10n.t(L10nKey.chatModelUnconfiguredDisclosure, {
    'count': providers.length,
  });
  return bistreColumn([
    _railTile(
      theme,
      label,
      onToggle,
      bistreRow([
        InkText.caption(label, color: theme.inkMuted, singleLine: true).exp,
        VSyncDisclosureChevron(
          open: open,
          vertical: true,
          color: theme.inkMuted,
          reduceMotionOverride: reduceMotionOverride,
        ),
      ], max: true),
      key: const Key('model_picker_unconfigured_toggle'),
      expanded: open,
      vPad: 7,
    ),
    DisclosureReveal(
      open: open,
      reduceMotionOverride: reduceMotionOverride,
      child: Padding(
        padding: BistreSpacing.only(t: 4),
        child: ScrollEdgeFade(
          fadeColor: theme.bgElevated,
          child: ListView.separated(
            shrinkWrap: providers.length <= 4,
            padding: EdgeInsetsDirectional.zero,
            itemCount: providers.length,
            separatorBuilder: (_, _) => const FolioDivider(),
            itemBuilder: (_, i) {
              final p = providers[i];
              return _railTile(
                theme,
                p.name,
                () => onSelectProvider(p),
                bistreRow(
                  [
                    providerLabIcon(p, size: 14),
                    InkText.compact(
                      p.name,
                      color: theme.inkSecondary,
                      singleLine: true,
                    ).exp,
                    BistreUiIcon.chevronEnd.glyph(12, theme.inkMuted),
                  ],
                  spacing: 8,
                  max: true,
                ),
                key: ValueKey('model_picker_unconfigured_${p.id}'),
                vPad: 6,
              );
            },
          ),
        ).constrain(maxHeight: 140),
      ),
    ),
  ]);
}

/// Section header (`Favorites`, `Recent`, provider groups, `All models`) inside [ModelPickerPopover].
Widget buildModelPickerSectionHeader(
  BistreThemeData theme,
  String title, {
  Key? key,
  EngineProvider? provider,
  int? count,
}) => ColoredBox(
  key: key,
  color: theme.recessedSurfaceOn(
    theme.bgElevated,
    lightDepth: 0.03,
    darkDepth: 0.14,
  ),
  child: Padding(
    padding: BistreSpacing.only(s: 10, e: 10, t: 6, b: 6),
    child: bistreRow(
      [
        if (provider != null) providerLabIcon(provider, size: 12),
        InkText(
          title,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkSecondary,
          singleLine: true,
        ).exp,
        if (count != null)
          Directionality(
            textDirection: TextDirection.ltr,
            child: InkText.caption(
              '$count',
              color: theme.inkMuted,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
      ],
      spacing: 6,
      max: true,
    ),
  ),
);

List<Widget> _optionIndicators(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineProvider provider,
  required bool showProviderBadge,
  required bool storesReplies,
  required EngineModelCatalogInfo? catalog,
}) {
  final showName =
      showProviderBadge &&
      provider.customIconPath.trim().isEmpty &&
      LabIconCatalog.resolve(
            iconSlug: provider.iconSlug,
            dialect: provider.dialect,
            providerName: provider.name,
          ) ==
          null;
  return <Widget>[
    if (showName)
      InkText.caption(provider.name, color: theme.inkMuted, singleLine: true),
    if (provider.isLocal)
      buildModelMicroIndicator(
        BistreUiIcon.server,
        l10n.t(L10nKey.chatModelLocal),
        theme.statusOk,
      ),
    if (storesReplies)
      buildModelMicroIndicator(
        BistreUiIcon.shield,
        l10n.t(L10nKey.chatModelStored),
        theme.statusWarn,
      ),
    ...buildModelCapabilityIndicators(theme, l10n, catalog),
  ];
}

/// Selectable ready-model row inside [ModelPickerPopover] with 2.5 px start-edge
/// active rail, unboxed optical capability indicators, and aligned tabular ledger columns.
Widget buildModelPickerOptionRow(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required EngineProvider provider,
  required String modelId,
  required bool selected,
  required bool showProviderBadge,
  required bool storesReplies,
  required VoidCallback onSelect,
  EngineModelCatalogInfo? catalog,
  bool highlighted = false,
  bool isFavorite = false,
  double minHeight = 36,
  VoidCallback? onToggleFavorite,
  ValueChanged<bool>? onHoverChanged,
}) {
  final indicators = _optionIndicators(
    theme,
    l10n,
    provider: provider,
    showProviderBadge: showProviderBadge,
    storesReplies: storesReplies,
    catalog: catalog,
  );
  final ledger = buildModelLedgerColumns(
    theme,
    catalog: catalog,
    isLocal: provider.isLocal,
    compact: true,
  );
  final label = showProviderBadge
      ? l10n.t(L10nKey.shellModelOnProvider, {
          'model': l10n.isolate(modelId),
          'provider': l10n.isolate(provider.name),
        })
      : modelId;
  return _railTile(
    theme,
    label,
    onSelect,
    LayoutBuilder(
      builder: (context, constraints) {
        final wideLedger =
            ledger != null &&
            constraints.maxWidth >= 320 &&
            textScaleOf(context) < 1.5;
        final secondLineWidgets = <Widget>[
          ...indicators,
          if (!wideLedger && ledger != null) ledger,
        ];
        final hasSecondLine = secondLineWidgets.isNotEmpty;
        return bistreRow(
          [
            Padding(
              padding: BistreSpacing.only(t: hasSecondLine ? 2 : 0),
              child: providerLabIcon(provider, modelId: modelId, size: 15),
            ),
            bistreColumn([
              InkText.compact(
                modelId,
                color: selected ? theme.accentBrass : theme.inkPrimary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if (hasSecondLine)
                Padding(
                  padding: BistreSpacing.only(t: 3),
                  child: bistreWrap(
                    secondLineWidgets,
                    spacing: 8,
                    runSpacing: 2,
                  ),
                ),
            ]).exp,
            if (wideLedger) ledger,
            if (selected) const BistreIcon.accent(BistreUiIcon.check, size: 13),
            if (onToggleFavorite != null)
              AdaptiveTapTarget(
                child: BistreIconButton(
                  key: ValueKey('model_picker_pin_${provider.id}_$modelId'),
                  icon: isFavorite ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
                  size: 13,
                  dimension: 26,
                  color: isFavorite ? theme.accentBrass : theme.inkMuted,
                  semanticsLabel: l10n.t(
                    isFavorite ? L10nKey.chatModelUnpin : L10nKey.chatModelPin,
                    {'model': l10n.isolate(modelId)},
                  ),
                  onPressed: onToggleFavorite,
                ),
              ),
          ],
          spacing: 8,
          max: true,
          crossAxisAlignment: hasSecondLine
              ? CrossAxisAlignment.start
              : CrossAxisAlignment.center,
        );
      },
    ),
    selected: selected,
    highlighted: highlighted,
    onHoverChanged: onHoverChanged,
    vPad: 6,
    minHeight: minHeight,
  );
}

/// Compact empty/no-matches state inside [ModelPickerPopover].
Widget buildModelPickerEmptyState(
  BistreLocalizationController l10n, {
  required String query,
  required bool hasFilter,
  required VoidCallback onClearFilters,
}) => BistreSpacing.xy(12, 4).pad(
  FolioEmptyState.compact(
    icon: query.isEmpty ? BistreUiIcon.server : BistreUiIcon.search,
    title: query.isEmpty
        ? l10n.t(L10nKey.providerStatusNotConnected)
        : l10n.t(L10nKey.chatModelNoMatches, {'query': query}),
    actionLabel: hasFilter ? l10n.t(L10nKey.settingsClearSearch) : null,
    actionKey: hasFilter
        ? const ValueKey<String>('model_picker_empty_clear')
        : null,
    onAction: hasFilter ? onClearFilters : null,
    announce: true,
    padding: BistreSpacing.xy(2, 10),
  ),
);

/// Virtualized grouped model list inside [ModelPickerPopover].
Widget buildModelPickerList(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required List<ModelPickerListItem> items,
  required ScrollController? controller,
  required bool unified,
  required int highlightedListIdx,
  required bool keyboardHighlight,
  required bool showProviderBadge,
  required double rowMinHeight,
  required bool Function(ModelPickerOption) isActive,
  required bool Function(ModelPickerOption) isFavorite,
  required ValueChanged<int> onHoverItemIndex,
  required ValueChanged<ModelPickerOption> onToggleFavorite,
  required ValueChanged<ModelPickerOption> onSelect,
}) => ListView.separated(
  key: const Key('model_picker_list'),
  controller: unified ? null : controller,
  shrinkWrap: unified || items.length <= 12,
  physics: unified ? const NeverScrollableScrollPhysics() : null,
  padding: BistreSpacing.steb(12, 0, 12, 4),
  itemCount: items.length,
  separatorBuilder: (_, _) => const FolioDivider(),
  itemBuilder: (_, i) => switch (items[i]) {
    ModelPickerSectionItem(
      :final title,
      :final sectionKey,
      :final provider,
      :final count,
    ) =>
      buildModelPickerSectionHeader(
        theme,
        title,
        key: ValueKey('model_picker_section_$sectionKey'),
        provider: provider,
        count: count,
      ),
    ModelPickerOptionItem(:final option) => buildModelPickerOptionRow(
      theme,
      l10n,
      provider: option.provider,
      modelId: option.modelId,
      selected: isActive(option),
      highlighted: keyboardHighlight && i == highlightedListIdx,
      showProviderBadge: showProviderBadge,
      storesReplies:
          providerMayStoreReplies(option.provider) &&
          option.provider.useServerStateCache,
      catalog: option.catalog,
      minHeight: rowMinHeight,
      isFavorite: isFavorite(option),
      onHoverChanged: (inside) {
        if (inside) onHoverItemIndex(i);
      },
      onToggleFavorite: () => onToggleFavorite(option),
      onSelect: () => onSelect(option),
    ),
  },
);
