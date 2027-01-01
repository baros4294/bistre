import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/model_picker/model_picker_metadata.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';

export 'provider_create_panel.dart' show ProviderCreatePanel, ProviderIconRow;

class ProviderListRow extends StatelessWidget {
  const ProviderListRow({
    super.key,
    required this.provider,
    required this.selected,
    required this.isActiveGlobal,
    required this.onTap,
    this.cardRow = false,
    this.suppressActiveChrome = false,
  });

  final EngineProvider provider;
  final bool selected, isActiveGlobal, cardRow, suppressActiveChrome;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final showStatusText =
        !(isPhoneWidth(context) && textScaleOf(context) >= 1.6);
    final tone = isActiveGlobal
        ? theme.accentWax
        : provider.isReady
        ? theme.statusOk
        : null;
    final pillFill = theme.reducedEffects
        ? theme.bgSurface
        : tone != null
        ? theme.surfaceWash(
            tone,
            darkAlpha: 0.16,
            lightAlpha: 0.10,
            blendOver: theme.bgElevated,
          )
        : folioRecessedFill(theme, host: theme.bgElevated);
    final statusColor = tone == null
        ? theme.inkMuted
        : BistreAccentOption.readableInk(
            tone,
            <Color>[pillFill, theme.bgElevated],
            theme.inkPrimary,
            minRatio: theme.reducedEffects ? 7.0 : 4.5,
          );
    final statusLabel = l10n.t(
      BistreStatusMark.providerStatusKey(
        isActiveGlobal: isActiveGlobal,
        isReady: provider.isReady,
      ),
    );
    return SettingsEntityTile(
      label: provider.name,
      subtitle: provider.defaultModel,
      muted: !provider.isEnabled,
      selected: selected,
      cardRow: cardRow,
      tonalHighlight: cardRow && isActiveGlobal,
      suppressActiveChrome: suppressActiveChrome,
      onTap: onTap,
      leading: folioIconPlaque(
        theme,
        size: 38,
        accented: isActiveGlobal,
        child: providerLabIcon(provider, size: 20),
      ),
      trailing: folioTonePill(
        theme,
        tone: tone,
        padding: showStatusText
            ? BistreSpacing.xy(9, 4)
            : BistreSpacing.xy(6, 5),
        child: bistreRow([
          BistreStatusMark.providerStatus(
            context,
            isActiveGlobal: isActiveGlobal,
            isReady: provider.isReady,
          ),
          if (showStatusText)
            InkText.caption(
              statusLabel,
              color: statusColor,
              fontWeight: isActiveGlobal
                  ? FontWeight.w600
                  : provider.isReady
                  ? FontWeight.w500
                  : FontWeight.w400,
              singleLine: true,
            ),
        ], spacing: 6),
      ),
    );
  }
}

String _isolatedModelLabel(EngineProviderModel model) {
  final name = model.displayName.trim();
  return bidiIsolateLtr(name.isNotEmpty ? name : model.id);
}

/// Shared model title, capability indicators, ledger columns, and check mark row body
/// reused by `ModelPickerField` and [SelectableModelRow].
class ModelCatalogRowContent extends StatelessWidget {
  const ModelCatalogRowContent({
    super.key,
    required this.model,
    required this.selected,
    required this.isLocal,
    required this.inlineLedger,
    this.subItemSpacing = 6,
  });

  final EngineProviderModel model;
  final bool selected, isLocal, inlineLedger;
  final double subItemSpacing;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final indicators = buildModelCapabilityIndicators(
      theme,
      l10n,
      model.catalog,
    );
    final ledger = buildModelLedgerColumns(
      theme,
      catalog: model.catalog,
      isLocal: isLocal,
      compact: true,
    );
    final subItems = <Widget>[
      ...indicators,
      if (!inlineLedger && ledger != null) ledger,
    ];
    return bistreRow(
      [
        bistreColumn([
          InkText.compact(
            _isolatedModelLabel(model),
            color: selected ? theme.accentBrass : theme.inkPrimary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            singleLine: true,
          ),
          if (subItems.isNotEmpty)
            Padding(
              padding: BistreSpacing.only(t: 2),
              child: bistreWrap(
                subItems,
                spacing: subItemSpacing,
                runSpacing: 2,
              ),
            ),
        ]).exp,
        if (inlineLedger && ledger != null) ledger,
        if (selected) const BistreIcon.accent(BistreUiIcon.check, size: 13),
      ],
      spacing: 8,
      max: true,
    );
  }
}

/// Floating vertical searchable model list surface anchored by `ModelPickerField`.
class ModelPickerPopover extends StatelessWidget {
  const ModelPickerPopover({
    super.key,
    required this.controller,
    required this.providerId,
    required this.matches,
    required this.totalCount,
    required this.loading,
    required this.filtered,
    required this.isLocal,
    required this.currentModelId,
    required this.highlightIndex,
    required this.listScroll,
    required this.width,
    required this.maxHeight,
    required this.maxListHeight,
    required this.onSelect,
    required this.onClose,
  });

  final FolioController controller;
  final String providerId, currentModelId;
  final List<EngineProviderModel> matches;
  final int totalCount, highlightIndex;
  final bool loading, filtered, isLocal;
  final ScrollController listScroll;
  final double width, maxHeight, maxListHeight;
  final ValueChanged<String> onSelect;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final touchList = isTouchPlatform || isTouchViewport(context);
    final scale = textScaleOf(context);
    final estRowH = (touchList ? 54.0 : 48.0) * scale;
    final listH = math.min(
      maxListHeight,
      math.max(estRowH, matches.length * estRowH),
    );
    final activeLabel = matches.isEmpty
        ? ''
        : _isolatedModelLabel(
            matches[highlightIndex.clamp(0, matches.length - 1)],
          );
    final stackHeader = width < 380 || scale >= 1.5;
    final loadButton = EngravedButton(
      label: l10n.t(L10nKey.providerActionLoadModels),
      compact: true,
      onPressed: (loading || providerId.isEmpty)
          ? null
          : () => unawaited(
              controller.providerCatalogController.fetchModelsForProvider(
                providerId,
              ),
            ),
    );
    final headerTitleRow = bistreRow(
      [
        InkText.caption(
          l10n.t(
            loading
                ? L10nKey.providerActionLoadingModels
                : L10nKey.providerFieldModel,
          ),
          color: theme.inkMuted,
          singleLine: true,
        ).exp,
        if (totalCount > 0)
          buildMatchCountReadout(
            theme,
            matched: matches.length,
            total: totalCount,
            filtered: filtered,
          ),
        if (!stackHeader) loadButton,
        bistreCloseButton(l10n.t(L10nKey.shellClose), onClose, size: 12),
      ],
      spacing: 8,
      max: true,
    );
    return folioLiftedFrame(
      theme,
      key: const ValueKey<String>('model_picker_popover'),
      radius: BistreRadius.r12,
      shadows: paletteElevatedShadows(theme),
      child: BistreSpacing.xy(10, 10).pad(
        bistreColumn([
          BistreListboxLiveAnnouncement(announcement: activeLabel),
          headerTitleRow,
          if (stackHeader) ...[
            const SizedBox(height: 6),
            loadButton.align(AlignmentDirectional.centerStart),
          ],
          const SizedBox(height: 8),
          const FolioDivider(),
          if (matches.isEmpty)
            BistreLiveStatus.text(
              l10n.t(
                loading
                    ? L10nKey.providerActionLoadingModels
                    : L10nKey.settingsModelNoLoaded,
              ),
              color: theme.inkMuted,
              padding: BistreSpacing.xy(8, 8),
              debounce: BistreLiveStatus.defaultDebounce,
            )
          else
            SizedBox(
              height: listH,
              child: ExcludeFocus(
                child: ScrollEdgeFade(
                  fadeColor: theme.bgElevated,
                  child: ListView.separated(
                    controller: listScroll,
                    padding: EdgeInsetsDirectional.zero,
                    itemCount: matches.length,
                    separatorBuilder: (_, _) => const FolioDivider(),
                    itemBuilder: (_, i) => _buildRow(
                      theme,
                      matches[i],
                      selected: currentModelId == matches[i].id,
                      highlighted: i == highlightIndex,
                    ),
                  ),
                ),
              ),
            ).flexible,
        ]),
      ),
    ).constrain(minWidth: width, maxWidth: width, maxHeight: maxHeight);
  }

  Widget _buildRow(
    BistreThemeData theme,
    EngineProviderModel model, {
    required bool selected,
    required bool highlighted,
  }) => BistreInteractive(
    semanticsLabel: _isolatedModelLabel(model),
    selected: selected,
    onTap: () => onSelect(model.id),
    builder: (context, hovered, focused) {
      final touchRow = isTouchPlatform || isTouchViewport(context);
      return EaseDecoration(
        decoration: activeRailDecoration(
          theme,
          selected: selected,
          hovered: hovered,
          highlighted: highlighted || focused,
        ),
        child: Padding(
          padding: BistreSpacing.only(
            s: 12,
            e: 10,
            t: touchRow ? 10 : 8,
            b: touchRow ? 10 : 8,
          ),
          child: ModelCatalogRowContent(
            model: model,
            selected: selected,
            isLocal: isLocal,
            inlineLedger: width >= 360 && textScaleOf(context) < 1.5,
          ),
        ).constrain(minHeight: touchRow ? 48.0 : 40.0),
      );
    },
  );
}

class SelectableModelRow extends StatelessWidget {
  const SelectableModelRow({
    super.key,
    required this.model,
    required this.selected,
    required this.onTap,
    required this.onConfigure,
    required this.onHide,
    this.highlighted = false,
    this.isLocal = false,
  });

  final EngineProviderModel model;
  final bool selected, highlighted, isLocal;
  final VoidCallback onTap, onConfigure, onHide;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    Widget iconBtn(BistreUiIcon icon, L10nKey labelKey, VoidCallback onTap) =>
        AdaptiveTapTarget(
          compact: true,
          child: BistreIconButton(
            icon: icon,
            size: 12,
            dimension: 28,
            semanticsLabel: l10n.t(labelKey, {
              'model': _isolatedModelLabel(model),
            }),
            onPressed: onTap,
          ),
        );
    return BistreActionRow(
      selected: selected,
      repaintBoundary: true,
      builder: (context, hovered, hasFocusWithin) => EaseDecoration(
        decoration: activeRailDecoration(
          theme,
          selected: selected,
          hovered: hovered,
          highlighted: highlighted || hasFocusWithin,
        ),
        child: Padding(
          padding: BistreSpacing.only(s: 10, e: 6, t: 6, b: 6),
          child: LayoutBuilder(
            builder: (context, constraints) => bistreRow(
              [
                BistreInteractive(
                  semanticsLabel: _isolatedModelLabel(model),
                  selected: selected,
                  onTap: onTap,
                  builder: (_, _, _) => ModelCatalogRowContent(
                    model: model,
                    selected: selected,
                    isLocal: isLocal,
                    inlineLedger:
                        constraints.maxWidth >= 320 &&
                        textScaleOf(context) < 1.5,
                    subItemSpacing: 8,
                  ),
                ).exp,
                iconBtn(
                  BistreUiIcon.settings,
                  L10nKey.providerModelSettingsNamed,
                  onConfigure,
                ),
                iconBtn(
                  BistreUiIcon.trash,
                  L10nKey.settingsProviderRemoveModel,
                  onHide,
                ),
              ],
              spacing: 4,
              max: true,
            ),
          ),
        ),
      ),
    );
  }
}

/// The empty state of the Providers page.
Widget buildProviderEmptyState(
  BistreThemeData theme,
  BistreLocalizationController l10n, {
  required void Function(EngineProviderPreset? tpl) onOpenCreate,
}) => FolioEmptyState(
  icon: BistreUiIcon.server,
  title: l10n.t(L10nKey.providerEmptyTitle),
  cue: l10n.t(L10nKey.providerEmptyBody),
  actionLabel: l10n.t(L10nKey.providerAddButton),
  onAction: () => onOpenCreate(null),
  emphasizeRail: true,
  isHeader: true,
  padding: const EdgeInsetsDirectional.symmetric(vertical: BistreSpacing.s8),
);

List<Widget> buildProviderFooterActions({
  required BistreLocalizationController l10n,
  required EngineProvider provider,
  required VoidCallback onSave,
  required VoidCallback onDeleteConfirmed,
}) => <Widget>[
  BistreSpacing.xy(BistreSpacing.s4, 14).pad(
    BistreActionBar(
      primary: EngravedButton(
        label: l10n.t(L10nKey.providerActionSaveConfig),
        primary: true,
        onPressed: onSave,
      ),
      secondary: [
        BistreTwoPressConfirmButton.labeled(
          key: ValueKey('provider_delete_${provider.id}'),
          label: l10n.t(L10nKey.providerDeleteButton),
          confirmLabel: l10n.t(L10nKey.providerDeleteConfirm),
          icon: BistreUiIcon.trash,
          iconSize: 13,
          compact: false,
          onConfirmed: onDeleteConfirmed,
        ),
      ],
    ),
  ),
];
