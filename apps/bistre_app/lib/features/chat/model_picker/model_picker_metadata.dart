import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/fuzzy_search.dart';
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
  final inVal = catalog.inputPerMtokMicros ?? 0;
  final outVal = catalog.outputPerMtokMicros ?? 0;
  return inVal <= 0 && outVal <= 0
      ? null
      : '${_formatMicrosUsd(inVal)} / ${_formatMicrosUsd(outVal)}';
}

/// Searchable capability keywords indexed by [FuzzySearchIndex] for a model.
List<String> capabilitySearchTokens(EngineModelCatalogInfo? c) => c == null
    ? const []
    : [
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
) {
  if (c == null) return const [];
  final out = <Widget>[];
  void add(bool on, BistreUiIcon icon, L10nKey key, Color color) {
    if (on) out.add(buildModelMicroIndicator(icon, l10n.t(key), color));
  }

  add(
    c.readsImages == true,
    BistreUiIcon.eye,
    L10nKey.chatModelCapVision,
    theme.accentBrass,
  );
  add(
    c.reasoning == true,
    BistreUiIcon.think,
    L10nKey.chatModelCapReasoning,
    theme.accentBrass,
  );
  add(
    c.supportsTools == true,
    BistreUiIcon.mcpPlug,
    L10nKey.chatModelCapTools,
    theme.inkMuted,
  );
  add(
    c.readsPdf == true,
    BistreUiIcon.document,
    L10nKey.chatModelCapPdf,
    theme.inkMuted,
  );
  add(
    c.writesImages,
    BistreUiIcon.palette,
    L10nKey.chatModelCapImage,
    theme.statusOk,
  );
  add(
    c.writesAudio || c.readsAudio == true,
    BistreUiIcon.audioLines,
    L10nKey.chatModelCapAudio,
    theme.inkMuted,
  );
  add(
    c.writesVideo || c.readsVideo == true,
    BistreUiIcon.diagram,
    L10nKey.chatModelCapVideo,
    theme.inkMuted,
  );
  add(
    c.writesEmbeddings,
    BistreUiIcon.memory,
    L10nKey.chatModelCapEmbeddings,
    theme.inkMuted,
  );
  return out;
}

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
  Widget col(String text, double minW, Color color) => InkText.caption(
    text,
    color: color,
    tabularFigures: true,
    textAlign: TextAlign.end,
    singleLine: true,
  ).constrain(minWidth: minW);
  final items = <Widget>[
    if (ctx != null) col(ctx, compact ? 38 : 42, theme.inkMuted),
    if (price != null) col(price, compact ? 64 : 76, theme.inkSecondary),
  ];
  return Directionality(
    textDirection: TextDirection.ltr,
    child: compact
        ? bistreWrap(items, spacing: 8, runSpacing: 2, center: true)
        : bistreRow(items, spacing: 10),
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

/// Groups [matched] options into `Favorites`, `Recent`, and `All models` when [query] is empty.
List<ModelPickerListItem> buildGroupedModelPickerItems({
  required List<ModelPickerOption> matched,
  required String query,
  required List<CatalogModelRef> favorites,
  required List<CatalogModelRef> recents,
  required bool Function(ModelPickerOption) isActive,
  required BistreLocalizationController l10n,
}) {
  if (query.isNotEmpty) {
    return [for (final o in matched) ModelPickerOptionItem(o)];
  }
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

/// Whether a provider may keep replies on its servers (the picker's storage badge).
/// Dialect ids are core's (`google_gemini`, never `gemini`).
bool providerMayStoreReplies(EngineProvider p) =>
    !p.isLocal &&
    (p.dialect == 'openai' ||
        p.dialect == 'google_gemini' ||
        p.useServerStateCache);

/// Pure cached fuzzy-search index and filter projection for ready-provider models.
final class ModelPickerCatalogIndex {
  String _cachedKey = '';
  List<ModelPickerOption> _options = const <ModelPickerOption>[];
  FuzzySearchIndex<ModelPickerOption>? _index;

  List<ModelPickerOption> sync({
    required List<EngineProvider> readyProviders,
    required List<EngineProviderModel> Function(String providerId)
    modelsForProvider,
    required EngineModelCatalogInfo? Function(String providerId, String modelId)
    catalogInfoFor,
  }) {
    final keyBuf = StringBuffer();
    final pairs = [
      for (final p in readyProviders) (p, modelsForProvider(p.id)),
    ];
    for (final (p, loaded) in pairs) {
      final def = p.defaultModel.trim();
      final defCat = loaded.isEmpty && def.isNotEmpty
          ? catalogInfoFor(p.id, def)
          : null;
      keyBuf
        ..write(
          '${p.id}:$def:${modelCatalogSignature(defCat)}:${loaded.length}:',
        )
        ..writeAll(
          loaded.map(
            (m) =>
                '${m.id}=${modelCatalogSignature(m.catalog ?? catalogInfoFor(p.id, m.id))}',
          ),
          ',',
        )
        ..write('|');
    }
    final sig = keyBuf.toString();
    if (_index != null && _cachedKey == sig) return _options;
    ModelPickerOption mk(
      EngineProvider p,
      String id,
      EngineModelCatalogInfo? c,
    ) => (
      provider: p,
      modelId: id,
      vendorGroup: id.contains('/') ? id.split('/').first.trim() : '',
      catalog: c,
    );
    _options = <ModelPickerOption>[
      for (final (p, loaded) in pairs)
        if (loaded.isNotEmpty)
          for (final m in loaded)
            mk(p, m.id, m.catalog ?? catalogInfoFor(p.id, m.id))
        else if (p.defaultModel.trim() case final def when def.isNotEmpty)
          mk(p, def, catalogInfoFor(p.id, def)),
    ];
    _cachedKey = sig;
    _index = FuzzySearchIndex<ModelPickerOption>(
      _options,
      fieldsOf: (o) => <String>[
        o.modelId,
        o.provider.name,
        o.vendorGroup,
        ...capabilitySearchTokens(o.catalog),
      ],
    );
    return _options;
  }

  List<MapEntry<String, int>> vendorCountsFor(String providerFilter) {
    final counts = <String, int>{};
    for (final o in _options) {
      if ((providerFilter.isEmpty || o.provider.id == providerFilter) &&
          o.vendorGroup.isNotEmpty) {
        counts[o.vendorGroup] = (counts[o.vendorGroup] ?? 0) + 1;
      }
    }
    return counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  }

  List<ModelPickerOption> search({
    required String query,
    required String providerFilter,
    required String vendorFilter,
  }) {
    final index = _index;
    if (index == null) return const <ModelPickerOption>[];
    final vendorLower = vendorFilter.toLowerCase();
    return index.search(
      query,
      where: (o) =>
          (providerFilter.isEmpty || o.provider.id == providerFilter) &&
          (vendorLower.isEmpty || o.vendorGroup.toLowerCase() == vendorLower),
    );
  }

  /// Resolves the provider id to refresh when the user taps Refresh in the picker header.
  static String? refreshTargetId(
    List<EngineProvider> readyProviders, {
    required String providerFilter,
    required String activeProviderId,
  }) {
    if (providerFilter.isNotEmpty) return providerFilter;
    if (activeProviderId.isNotEmpty &&
        readyProviders.any((p) => p.id == activeProviderId)) {
      return activeProviderId;
    }
    return readyProviders.firstOrNull?.id;
  }
}
