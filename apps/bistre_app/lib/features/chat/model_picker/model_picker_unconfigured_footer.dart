part of 'model_picker_popover.dart';

/// Footer action row in [ModelPickerPopover] to open Provider Settings.
Widget buildManageProvidersRow(
  BistreThemeData theme, {
  required String label,
  required VoidCallback onTap,
}) => BistreInteractive(
  semanticsLabel: label,
  onTap: onTap,
  builder: (_, hovered, focused) => EaseDecoration(
    decoration: BoxDecoration(
      color: hovered || focused ? theme.hoverTint : null,
      borderRadius: BistreRadius.control,
      border: Border.all(
        color: focused
            ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
            : const Color(0x00000000),
      ),
    ),
    child: BistreSpacing.xy(10, 8).pad(
      bistreRow(
        [
          const BistreIcon.accent(BistreUiIcon.settings, size: 14),
          InkText.label(label, color: theme.accentBrass, singleLine: true).exp,
          BistreUiIcon.chevronEnd.glyph(
            12,
            hovered || focused ? theme.accentBrass : theme.inkMuted,
          ),
        ],
        spacing: 8,
        max: true,
      ),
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
  builder: (_, hovered, focused) {
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentWax;
    return ClipRRect(
      borderRadius: BistreRadius.control,
      child: Stack(
        children: [
          EaseDecoration(
            decoration: activeRailDecoration(
              theme,
              selected: selected,
              hovered: hovered,
              highlighted: highlighted || focused,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              heightFactor: 1,
              child: BistreSpacing.only(
                s: selected ? 12 : 10,
                e: 8,
                t: vPad,
                b: vPad,
              ).pad(child),
            ).constrain(minHeight: minHeight),
          ),
          if (selected)
            PositionedDirectional(
              start: 0,
              top: 5,
              bottom: 5,
              width: 2.5,
              child: ColoredBox(color: railColor),
            ),
        ],
      ),
    );
  },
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
    ),
    DisclosureReveal(
      open: open,
      reduceMotionOverride: reduceMotionOverride,
      child: BistreSpacing.only(t: 4).pad(
        ScrollEdgeFade(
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
  child: BistreSpacing.xy(10, 6).pad(
    bistreRow(
      [
        if (provider != null) providerLabIcon(provider, size: 12),
        InkText(
          title,
          role: InkTextRole.sectionEyebrow,
          color: theme.inkSecondary,
          singleLine: true,
        ).exp,
        if (count != null)
          InkText.caption(
            '$count',
            color: theme.inkMuted,
            tabularFigures: true,
            singleLine: true,
            textDirection: TextDirection.ltr,
          ),
      ],
      spacing: 6,
      max: true,
    ),
  ),
);

List<Widget> _optionIndicators(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ModelPickerOption option,
  bool showProviderBadge,
) {
  final p = option.provider;
  final showName =
      showProviderBadge &&
      p.customIconPath.trim().isEmpty &&
      LabIconCatalog.resolve(
            iconSlug: p.iconSlug,
            dialect: p.dialect,
            providerName: p.name,
          ) ==
          null;
  return <Widget>[
    if (showName)
      InkText.caption(p.name, color: theme.inkMuted, singleLine: true),
    if (p.isLocal)
      buildModelMicroIndicator(
        BistreUiIcon.server,
        l10n.t(L10nKey.chatModelLocal),
        theme.statusOk,
      ),
    if (providerMayStoreReplies(p) && p.useServerStateCache)
      buildModelMicroIndicator(
        BistreUiIcon.shield,
        l10n.t(L10nKey.chatModelStored),
        theme.statusWarn,
      ),
    ...buildModelCapabilityIndicators(theme, l10n, option.catalog),
  ];
}

Widget _buildModelNameText(
  BistreThemeData theme,
  String modelId, {
  required bool selected,
}) {
  final slash = modelId.indexOf('/');
  if (slash <= 0 || slash + 1 >= modelId.length) {
    return InkText.compact(
      modelId,
      color: selected ? theme.accentWax : theme.inkPrimary,
      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
      singleLine: true,
    );
  }
  final prefix = modelId.substring(0, slash + 1);
  final name = modelId.substring(slash + 1);
  final base = BistreTypography.bodyCompact(
    selected ? theme.accentWax : theme.inkPrimary,
    config: theme.typography,
  );
  return Text.rich(
    TextSpan(
      children: [
        TextSpan(
          text: prefix,
          style: base.copyWith(
            color: selected
                ? theme.accentWax.withValues(alpha: 0.72)
                : theme.inkMuted,
            fontWeight: FontWeight.w400,
          ),
        ),
        TextSpan(
          text: name,
          style: base.copyWith(
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ],
    ),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    textDirection: TextDirection.ltr,
  );
}

/// Selectable ready-model row inside [ModelPickerPopover] with 2.5 px start-edge
/// active rail, unboxed optical capability indicators, and aligned tabular ledger columns.
Widget buildModelPickerOptionRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  ModelPickerOption option, {
  required bool selected,
  required bool showProviderBadge,
  required VoidCallback onSelect,
  bool highlighted = false,
  bool isFavorite = false,
  double minHeight = 36,
  VoidCallback? onToggleFavorite,
  ValueChanged<bool>? onHoverChanged,
}) {
  final provider = option.provider, modelId = option.modelId;
  final indicators = _optionIndicators(theme, l10n, option, showProviderBadge);
  final wideLedgerWidget = buildModelLedgerColumns(
    theme,
    catalog: option.catalog,
    isLocal: provider.isLocal,
    compact: true,
    reserveColumns: true,
  );
  final compactLedgerWidget = buildModelLedgerColumns(
    theme,
    catalog: option.catalog,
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
            wideLedgerWidget != null &&
            constraints.maxWidth >= 320 &&
            textScaleOf(context) < 1.5;
        final sub = [
          ...indicators,
          if (!wideLedger && compactLedgerWidget != null) compactLedgerWidget,
        ];
        return bistreRow(
          [
            BistreSpacing.only(t: sub.isNotEmpty ? 2 : 0)
                .pad(providerLabIcon(provider, modelId: modelId, size: 15)),
            bistreColumn([
              _buildModelNameText(theme, modelId, selected: selected),
              if (sub.isNotEmpty)
                BistreSpacing.only(t: 3)
                    .pad(bistreWrap(sub, spacing: 8, runSpacing: 2)),
            ]).exp,
            if (wideLedger) wideLedgerWidget,
            if (selected)
              const BistreIcon.accent(BistreUiIcon.check, size: 13)
            else if (wideLedger)
              const SizedBox(width: 13),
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
          crossAxisAlignment: sub.isNotEmpty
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
    actionKey: hasFilter ? const ValueKey('model_picker_empty_clear') : null,
    onAction: hasFilter ? onClearFilters : null,
    announce: true,
    padding: BistreSpacing.xy(2, 10),
  ),
);
