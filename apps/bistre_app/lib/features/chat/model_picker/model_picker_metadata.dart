import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/catalog_store.dart';

/// A single selectable ready-provider model entry inside [ModelPickerPopover].
typedef ModelPickerOption = ({
  EngineProvider provider,
  String modelId,
  String vendorGroup,
  EngineModelCatalogInfo? catalog,
});

/// Either a section heading or a selectable model row in the grouped picker list.
sealed class ModelPickerListItem {
  const ModelPickerListItem();
}

final class ModelPickerSectionItem extends ModelPickerListItem {
  const ModelPickerSectionItem(
    this.title,
    this.sectionKey, {
    this.provider,
    this.count,
  });
  final String title, sectionKey;
  final EngineProvider? provider;
  final int? count;
}

final class ModelPickerOptionItem extends ModelPickerListItem {
  const ModelPickerOptionItem(this.option);
  final ModelPickerOption option;
}

/// Formats a model's context window token count compactly (`128k`, `1M`, `1.5M`),
/// or returns `null` when missing or non-positive.
String? formatModelContextWindow(int? tokens) {
  if (tokens == null || tokens <= 0) return null;
  if (tokens >= 1000000) {
    final tenths = (tokens + 50000) ~/ 100000;
    return tenths % 10 == 0
        ? '${tenths ~/ 10}M'
        : '${tenths ~/ 10}.${tenths % 10}M';
  }
  return tokens >= 1000 ? '${(tokens + 500) ~/ 1000}k' : '$tokens';
}

String _formatMicrosUsd(int micros) {
  final dollars = micros ~/ 1000000, rem = micros % 1000000;
  if (rem == 0) return '\$$dollars';
  if (rem % 10000 == 0) {
    return '\$$dollars.${(rem ~/ 10000).toString().padLeft(2, '0')}';
  }
  final padded = ((rem + 500) ~/ 1000).toString().padLeft(3, '0');
  return '\$$dollars.${padded.endsWith('0') ? padded.substring(0, 2) : padded}';
}

/// Formats compact input/output pricing per million tokens (`$2.50 / $10`),
/// omitting pricing for non-text, uncataloged, or zero-priced local/custom models.
String? formatModelTokenPricing(
  EngineModelCatalogInfo? catalog, {
  required bool isLocal,
}) {
  if (catalog == null || !catalog.writesText) return null;
  final inVal = catalog.inputPerMtokMicros ?? 0,
      outVal = catalog.outputPerMtokMicros ?? 0;
  return inVal <= 0 && outVal <= 0
      ? null
      : '${_formatMicrosUsd(inVal)} / ${_formatMicrosUsd(outVal)}';
}

/// Searchable capability keywords indexed by [FuzzySearchIndex] for a model.
List<String> capabilitySearchTokens(EngineModelCatalogInfo? c) => c == null
    ? const []
    : <String>[
        if (c.readsImages == true) ...const ['vision', 'image'],
        if (c.reasoning == true) ...const ['reasoning', 'thinking'],
        if (c.supportsTools == true) ...const ['tools', 'function-calling'],
        if (c.readsPdf == true) ...const ['pdf', 'document'],
        if (c.writesImages) ...const ['image', 'image-output'],
        if (c.writesAudio || c.readsAudio == true) ...const [
          'audio',
          'speech',
          'voice',
        ],
        if (c.writesVideo || c.readsVideo == true) 'video',
        if (c.writesEmbeddings) ...const ['embedding', 'embeddings'],
      ];

/// Quiet, unboxed optical icon + typographic micro-indicator (zero pill borders or fills).
Widget buildModelMicroIndicator(BistreUiIcon icon, String label, Color color) =>
    Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 3,
      children: [
        icon.glyph(11, color),
        Flexible(child: InkText.caption(label, color: color, singleLine: true)),
      ],
    );

/// Builds unboxed optical [BistreUiIcon] + micro-label capability indicators from [catalog].
List<Widget> buildModelCapabilityIndicators(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineModelCatalogInfo? c,
) => c == null
    ? const []
    : <Widget>[
        for (final (on, icon, key, color)
            in <(bool, BistreUiIcon, L10nKey, Color)>[
              (
                c.readsImages == true,
                BistreUiIcon.eye,
                L10nKey.chatModelCapVision,
                theme.accentBrass,
              ),
              (
                c.reasoning == true,
                BistreUiIcon.think,
                L10nKey.chatModelCapReasoning,
                theme.accentBrass,
              ),
              (
                c.supportsTools == true,
                BistreUiIcon.mcpPlug,
                L10nKey.chatModelCapTools,
                theme.inkMuted,
              ),
              (
                c.readsPdf == true,
                BistreUiIcon.document,
                L10nKey.chatModelCapPdf,
                theme.inkMuted,
              ),
              (
                c.writesImages,
                BistreUiIcon.palette,
                L10nKey.chatModelCapImage,
                theme.statusOk,
              ),
              (
                c.writesAudio || c.readsAudio == true,
                BistreUiIcon.audioLines,
                L10nKey.chatModelCapAudio,
                theme.inkMuted,
              ),
              (
                c.writesVideo || c.readsVideo == true,
                BistreUiIcon.diagram,
                L10nKey.chatModelCapVideo,
                theme.inkMuted,
              ),
              (
                c.writesEmbeddings,
                BistreUiIcon.memory,
                L10nKey.chatModelCapEmbeddings,
                theme.inkMuted,
              ),
            ])
          if (on) buildModelMicroIndicator(icon, l10n.t(key), color),
      ];

/// Right-aligned tabular-numeral context window and pricing ledger columns.
Widget? buildModelLedgerColumns(
  BistreThemeData theme, {
  required EngineModelCatalogInfo? catalog,
  required bool isLocal,
  bool compact = false,
}) {
  final ctx = formatModelContextWindow(catalog?.contextWindow);
  final price = formatModelTokenPricing(catalog, isLocal: isLocal);
  if (ctx == null && price == null) return null;
  final items = <Widget>[
    if (ctx != null)
      ConstrainedBox(
        constraints: BoxConstraints(minWidth: compact ? 38 : 42),
        child: InkText.caption(
          ctx,
          color: theme.inkMuted,
          tabularFigures: true,
          textAlign: TextAlign.end,
          singleLine: true,
        ),
      ),
    if (price != null)
      ConstrainedBox(
        constraints: BoxConstraints(minWidth: compact ? 64 : 76),
        child: InkText.caption(
          price,
          color: theme.inkSecondary,
          tabularFigures: true,
          textAlign: TextAlign.end,
          singleLine: true,
        ),
      ),
  ];
  return Directionality(
    textDirection: TextDirection.ltr,
    child: compact
        ? Wrap(
            spacing: 8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: items,
          )
        : Row(mainAxisSize: MainAxisSize.min, spacing: 10, children: items),
  );
}

/// Quiet tabular-numeral match count readout (`120` or `4 / 120`) for searchable pickers.
Widget buildMatchCountReadout(
  BistreThemeData theme, {
  required int matched,
  required int total,
  bool filtered = false,
}) => Directionality(
  textDirection: TextDirection.ltr,
  child: InkText.caption(
    filtered ? '$matched / $total' : '$total',
    color: theme.inkMuted,
    tabularFigures: true,
    singleLine: true,
  ),
);

/// Clean rounded-rectangle container decoration (`BistreRadius.control`,
/// subtle surface fill + 1 px hairline border) for active list rows.
BoxDecoration activeRailDecoration(
  BistreThemeData theme, {
  required bool selected,
  bool hovered = false,
  bool highlighted = false,
  bool useWaxAccent = false,
}) {
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final selectedFill = theme.reducedEffects ? theme.hoverTint : theme.bgSurface;
  final fill = selected
      ? selectedFill
      : (highlighted || hovered ? theme.hoverTint : null);
  return BoxDecoration(
    color: fill,
    borderRadius: BistreRadius.control,
    border: Border.all(color: selected ? hairline : const Color(0x00000000)),
  );
}

/// Compact deterministic signature of [catalog] for options-index cache invalidation.
String modelCatalogSignature(EngineModelCatalogInfo? c) => c == null
    ? '-'
    : '${c.contextWindow ?? ''}:${c.inputPerMtokMicros ?? ''}:'
          '${c.outputPerMtokMicros ?? ''}:${c.reasoning ?? ''}:'
          '${c.supportsTools ?? ''}:${c.readsImages ?? ''}:'
          '${c.readsAudio ?? ''}:${c.readsVideo ?? ''}:${c.readsPdf ?? ''}:'
          '${c.writesImages}:${c.writesAudio}:${c.writesVideo}:'
          '${c.writesEmbeddings}';

/// Groups [matched] options into `Favorites`, `Recent` (up to [kMaxRecentModels]
/// non-favorite models in MRU order), and `All models` when [query] is empty.
List<ModelPickerListItem> buildGroupedModelPickerItems({
  required List<ModelPickerOption> matched,
  required String query,
  required List<CatalogModelRef> favorites,
  required List<CatalogModelRef> recents,
  required bool Function(ModelPickerOption) isActive,
  required BistreLocalizationController l10n,
}) {
  if (query.isNotEmpty)
    return [for (final o in matched) ModelPickerOptionItem(o)];
  String refKey(String pid, String mid) => '$pid\u0000$mid';
  final byKey = {for (final o in matched) refKey(o.provider.id, o.modelId): o};
  final claimed = <String>{};
  List<ModelPickerOption> takeRefs(List<CatalogModelRef> refs, [int? limit]) =>
      [
        for (final r in refs)
          if (byKey[refKey(r.providerId, r.modelId)] case final opt?
              when claimed.add(refKey(r.providerId, r.modelId)))
            opt,
      ].take(limit ?? refs.length).toList(growable: false);

  final favItems = takeRefs(favorites);
  final recItems = takeRefs(recents, kMaxRecentModels);
  final orderedRest = [
    for (final wantActive in const [true, false])
      for (final o in matched)
        if (!claimed.contains(refKey(o.provider.id, o.modelId)) &&
            isActive(o) == wantActive)
          o,
  ];
  if (favItems.isEmpty && recItems.isEmpty) {
    return [for (final o in orderedRest) ModelPickerOptionItem(o)];
  }
  return [
    for (final (key, id, items) in [
      (L10nKey.chatModelSectionFavorites, 'favorites', favItems),
      (L10nKey.chatModelSectionRecent, 'recent', recItems),
      (L10nKey.chatModelSectionAll, 'all', orderedRest),
    ])
      if (items.isNotEmpty) ...[
        ModelPickerSectionItem(l10n.t(key), id, count: items.length),
        for (final o in items) ModelPickerOptionItem(o),
      ],
  ];
}
