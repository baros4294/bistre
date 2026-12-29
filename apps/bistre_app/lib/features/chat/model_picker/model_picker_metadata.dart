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
    final t = (tokens + 50000) ~/ 100000;
    return t % 10 == 0 ? '${t ~/ 10}M' : '${t ~/ 10}.${t % 10}M';
  }
  return tokens >= 1000 ? '${(tokens + 500) ~/ 1000}k' : '$tokens';
}

String _formatMicrosUsd(int micros) {
  final d = micros ~/ 1000000, r = micros % 1000000;
  if (r == 0) return '\$$d';
  if (r % 10000 == 0) return '\$$d.${(r ~/ 10000).toString().padLeft(2, '0')}';
  final p = ((r + 500) ~/ 1000).toString().padLeft(3, '0');
  return '\$$d.${p.endsWith('0') ? p.substring(0, 2) : p}';
}

/// Formats compact input/output pricing per million tokens (`$2.50 / $10`),
/// omitting pricing for non-text, uncataloged, or zero-priced local/custom models.
String? formatModelTokenPricing(
  EngineModelCatalogInfo? catalog, {
  required bool isLocal,
}) {
  if (catalog == null || !catalog.writesText) return null;
  final inV = catalog.inputPerMtokMicros ?? 0;
  final outV = catalog.outputPerMtokMicros ?? 0;
  return inV <= 0 && outV <= 0
      ? null
      : '${_formatMicrosUsd(inV)} / ${_formatMicrosUsd(outV)}';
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
  void add(bool on, BistreUiIcon icon, L10nKey key, [Color? color]) {
    if (on) {
      out.add(
        buildModelMicroIndicator(icon, l10n.t(key), color ?? theme.inkMuted),
      );
    }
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
  add(c.supportsTools == true, BistreUiIcon.mcpPlug, L10nKey.chatModelCapTools);
  add(c.readsPdf == true, BistreUiIcon.document, L10nKey.chatModelCapPdf);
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
  );
  add(
    c.writesVideo || c.readsVideo == true,
    BistreUiIcon.diagram,
    L10nKey.chatModelCapVideo,
  );
  add(c.writesEmbeddings, BistreUiIcon.memory, L10nKey.chatModelCapEmbeddings);
  return out;
}

/// Right-aligned tabular-numeral context window and pricing ledger columns.
/// When [reserveColumns] is true, reserves uniform column slots so context window
/// and pricing align on a vertical baseline even when one metric is absent.
Widget? buildModelLedgerColumns(
  BistreThemeData theme, {
  required EngineModelCatalogInfo? catalog,
  required bool isLocal,
  bool compact = false,
  bool reserveColumns = false,
}) {
  final ctx = formatModelContextWindow(catalog?.contextWindow);
  final price = formatModelTokenPricing(catalog, isLocal: isLocal);
  if (ctx == null && price == null) return null;
  final ctxW = compact ? 42.0 : 44.0;
  final priceW = compact ? 84.0 : 88.0;
  Widget col(
    String text,
    double minW,
    Color color, {
    FontWeight? fontWeight,
    Key? key,
  }) => InkText.caption(
    text,
    key: key,
    color: color,
    fontWeight: fontWeight,
    tabularFigures: true,
    textAlign: TextAlign.end,
    singleLine: true,
  ).constrain(minWidth: minW);
  final items = <Widget>[
    if (ctx != null)
      col(ctx, ctxW, theme.inkMuted, key: const ValueKey('model_ledger_ctx'))
    else if (reserveColumns)
      SizedBox(width: ctxW),
    if (price != null)
      col(
        price,
        priceW,
        theme.inkSecondary,
        fontWeight: FontWeight.w500,
        key: const ValueKey('model_ledger_price'),
      )
    else if (reserveColumns)
      SizedBox(width: priceW),
  ];
  return Directionality(
    textDirection: TextDirection.ltr,
    child: compact && !reserveColumns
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
}) => InkText.caption(
  filtered ? '$matched / $total' : '$total',
  color: theme.inkMuted,
  tabularFigures: true,
  singleLine: true,
  textDirection: TextDirection.ltr,
);

/// Clean rounded-rectangle container decoration (`BistreRadius.control`,
/// soot-and-sepia blended surface fill + hairline border / keyboard highlight ring)
/// for active list rows.
BoxDecoration activeRailDecoration(
  BistreThemeData theme, {
  required bool selected,
  bool hovered = false,
  bool highlighted = false,
}) {
  final selFill = theme.reducedEffects
      ? theme.hoverTint
      : BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
          theme.bgElevated,
        );
  final borderColor = selected
      ? (theme.reducedEffects
            ? theme.borderControl
            : theme.accentWax.withValues(alpha: theme.isDark ? 0.28 : 0.20))
      : highlighted
      ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
      : const Color(0x00000000);
  return BoxDecoration(
    color: selected
        ? selFill
        : (highlighted || hovered ? theme.hoverTint : null),
    borderRadius: BistreRadius.control,
    border: Border.all(
      color: borderColor,
      width: highlighted && !selected ? 1.5 : 1.0,
    ),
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
  if (query.isNotEmpty)
    return [for (final o in matched) ModelPickerOptionItem(o)];
  String rk(String p, String m) => '$p\u0000$m';
  final byKey = {for (final o in matched) rk(o.provider.id, o.modelId): o};
  final claimed = <String>{};
  List<ModelPickerOption> take(List<CatalogModelRef> refs, [int? limit]) => [
    for (final r in refs)
      if (byKey[rk(r.providerId, r.modelId)] case final o?
          when claimed.add(rk(r.providerId, r.modelId)))
        o,
  ].take(limit ?? refs.length).toList(growable: false);

  final favs = take(favorites), recs = take(recents, kMaxRecentModels);
  final rest = [
    for (final active in const [true, false])
      for (final o in matched)
        if (!claimed.contains(rk(o.provider.id, o.modelId)) &&
            isActive(o) == active)
          o,
  ];
  if (favs.isEmpty && recs.isEmpty) {
    return [for (final o in rest) ModelPickerOptionItem(o)];
  }
  return [
    for (final (key, id, items) in [
      (L10nKey.chatModelSectionFavorites, 'favorites', favs),
      (L10nKey.chatModelSectionRecent, 'recent', recs),
      (L10nKey.chatModelSectionAll, 'all', rest),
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
    final next = <ModelPickerOption>[];
    void push(EngineProvider p, String id, EngineModelCatalogInfo? c) {
      next.add((
        provider: p,
        modelId: id,
        vendorGroup: id.contains('/') ? id.split('/').first.trim() : '',
        catalog: c,
      ));
      keyBuf.write('$id=${modelCatalogSignature(c)},');
    }

    for (final p in readyProviders) {
      final loaded = modelsForProvider(p.id);
      keyBuf.write('${p.id}:${loaded.length}:');
      if (loaded.isNotEmpty) {
        for (final m in loaded) {
          push(p, m.id, m.catalog ?? catalogInfoFor(p.id, m.id));
        }
      } else if (p.defaultModel.trim() case final def when def.isNotEmpty) {
        push(p, def, catalogInfoFor(p.id, def));
      }
      keyBuf.write('|');
    }
    final sig = keyBuf.toString();
    if (_index != null && _cachedKey == sig) return _options;
    _cachedKey = sig;
    _options = next;
    _index = FuzzySearchIndex<ModelPickerOption>(
      next,
      fieldsOf: (o) => [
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

  /// Live match counts per provider against [query] (resetting vendor filter on provider pick).
  ({int total, Map<String, int> byProvider}) providerMatchCounts({
    required String query,
  }) {
    final hits = search(query: query, providerFilter: '', vendorFilter: '');
    final counts = <String, int>{};
    for (final o in hits) {
      counts[o.provider.id] = (counts[o.provider.id] ?? 0) + 1;
    }
    return (total: hits.length, byProvider: counts);
  }

  /// Live match counts per vendor family (lowercased key) against [query] and [providerFilter].
  ({int total, Map<String, int> byVendor}) vendorMatchCounts({
    required String query,
    required String providerFilter,
  }) {
    final hits = search(
      query: query,
      providerFilter: providerFilter,
      vendorFilter: '',
    );
    final counts = <String, int>{};
    for (final o in hits) {
      if (o.vendorGroup.isEmpty) continue;
      final key = o.vendorGroup.toLowerCase();
      counts[key] = (counts[key] ?? 0) + 1;
    }
    return (total: hits.length, byVendor: counts);
  }

  List<ModelPickerOption> search({
    required String query,
    required String providerFilter,
    required String vendorFilter,
  }) => _index == null
      ? const []
      : _index!.search(
          query,
          where: (o) =>
              (providerFilter.isEmpty || o.provider.id == providerFilter) &&
              (vendorFilter.isEmpty ||
                  o.vendorGroup.toLowerCase() == vendorFilter.toLowerCase()),
        );
}
