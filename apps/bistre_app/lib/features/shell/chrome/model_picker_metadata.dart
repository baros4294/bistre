import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/catalog_store.dart';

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
  const ModelPickerSectionItem(this.title, this.sectionKey);
  final String title;
  final String sectionKey;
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
    final whole = tenths ~/ 10;
    final frac = tenths % 10;
    return frac == 0 ? '${whole}M' : '$whole.${frac}M';
  }
  if (tokens >= 1000) {
    return '${(tokens + 500) ~/ 1000}k';
  }
  return '$tokens';
}

String _formatMicrosUsd(int micros) {
  final dollars = micros ~/ 1000000;
  final rem = micros % 1000000;
  if (rem == 0) return '\$$dollars';
  if (rem % 10000 == 0) {
    final cents = (rem ~/ 10000).toString().padLeft(2, '0');
    return '\$$dollars.$cents';
  }
  final millis = (rem + 500) ~/ 1000;
  final padded = millis.toString().padLeft(3, '0');
  final trimmed = padded.endsWith('0') ? padded.substring(0, 2) : padded;
  return '\$$dollars.$trimmed';
}

/// Formats compact input/output pricing per million tokens (`$2.50 / $10`),
/// omitting pricing for non-text, uncataloged, or zero-priced local/custom models.
String? formatModelTokenPricing(
  EngineModelCatalogInfo? catalog, {
  required bool isLocal,
}) {
  if (catalog == null || !catalog.writesText) return null;
  final inp = catalog.inputPerMtokMicros;
  final out = catalog.outputPerMtokMicros;
  if (inp == null && out == null) return null;
  final inVal = inp ?? 0;
  final outVal = out ?? 0;
  if (inVal <= 0 && outVal <= 0) return null;
  if (isLocal && inVal <= 0 && outVal <= 0) return null;
  return '${_formatMicrosUsd(inVal)} / ${_formatMicrosUsd(outVal)}';
}

/// Searchable capability keywords indexed by [FuzzySearchIndex] for a model.
List<String> capabilitySearchTokens(EngineModelCatalogInfo? catalog) {
  if (catalog == null) return const [];
  return <String>[
    if (catalog.readsImages == true) ...const ['vision', 'image'],
    if (catalog.reasoning == true) ...const ['reasoning', 'thinking'],
    if (catalog.readsPdf == true) ...const ['pdf', 'document'],
    if (catalog.writesImages) ...const ['image', 'image-output'],
    if (catalog.writesAudio || catalog.readsAudio == true) ...const [
      'audio',
      'speech',
      'voice',
    ],
    if (catalog.writesVideo || catalog.readsVideo == true) 'video',
  ];
}

/// Builds compact capability badges from [catalog] metadata.
List<Widget> buildModelCapabilityBadges(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  EngineModelCatalogInfo? catalog,
  Widget Function(String label, Color color) badgeBuilder,
) {
  if (catalog == null) return const [];
  return <Widget>[
    if (catalog.readsImages == true)
      badgeBuilder(l10n.t(L10nKey.chatModelCapVision), theme.accentBrass),
    if (catalog.reasoning == true)
      badgeBuilder(l10n.t(L10nKey.chatModelCapReasoning), theme.accentBrass),
    if (catalog.readsPdf == true)
      badgeBuilder(l10n.t(L10nKey.chatModelCapPdf), theme.inkSecondary),
    if (catalog.writesImages)
      badgeBuilder(l10n.t(L10nKey.chatModelCapImage), theme.statusOk),
    if (catalog.writesAudio || catalog.readsAudio == true)
      badgeBuilder(l10n.t(L10nKey.chatModelCapAudio), theme.inkSecondary),
    if (catalog.writesVideo || catalog.readsVideo == true)
      badgeBuilder(l10n.t(L10nKey.chatModelCapVideo), theme.inkSecondary),
  ];
}

/// Compact deterministic signature of [catalog] for options-index cache invalidation.
String modelCatalogSignature(EngineModelCatalogInfo? c) {
  if (c == null) return '-';
  return '${c.contextWindow ?? ''}:${c.inputPerMtokMicros ?? ''}:'
      '${c.outputPerMtokMicros ?? ''}:${c.reasoning ?? ''}:'
      '${c.readsImages ?? ''}:${c.readsPdf ?? ''}:'
      '${c.writesImages}:${c.writesAudio}:${c.writesVideo}';
}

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
  if (query.isNotEmpty) {
    return [for (final o in matched) ModelPickerOptionItem(o)];
  }
  String refKey(String pid, String mid) => '$pid\u0000$mid';
  final byKey = <String, ModelPickerOption>{
    for (final o in matched) refKey(o.provider.id, o.modelId): o,
  };
  final favKeys = <String>{};
  final favItems = <ModelPickerOption>[];
  for (final ref in favorites) {
    final k = refKey(ref.providerId, ref.modelId);
    final opt = byKey[k];
    if (opt != null && favKeys.add(k)) favItems.add(opt);
  }
  final recKeys = <String>{};
  final recItems = <ModelPickerOption>[];
  for (final ref in recents) {
    if (recItems.length >= kMaxRecentModels) break;
    final k = refKey(ref.providerId, ref.modelId);
    if (favKeys.contains(k)) continue;
    final opt = byKey[k];
    if (opt != null && recKeys.add(k)) recItems.add(opt);
  }
  final rest = [
    for (final o in matched)
      if (!favKeys.contains(refKey(o.provider.id, o.modelId)) &&
          !recKeys.contains(refKey(o.provider.id, o.modelId)))
        o,
  ];
  final orderedRest = [
    for (final o in rest)
      if (isActive(o)) o,
    for (final o in rest)
      if (!isActive(o)) o,
  ];
  if (favItems.isEmpty && recItems.isEmpty) {
    return [for (final o in orderedRest) ModelPickerOptionItem(o)];
  }
  return <ModelPickerListItem>[
    if (favItems.isNotEmpty) ...[
      ModelPickerSectionItem(
        l10n.t(L10nKey.chatModelSectionFavorites),
        'favorites',
      ),
      for (final o in favItems) ModelPickerOptionItem(o),
    ],
    if (recItems.isNotEmpty) ...[
      ModelPickerSectionItem(l10n.t(L10nKey.chatModelSectionRecent), 'recent'),
      for (final o in recItems) ModelPickerOptionItem(o),
    ],
    if (orderedRest.isNotEmpty) ...[
      ModelPickerSectionItem(l10n.t(L10nKey.chatModelSectionAll), 'all'),
      for (final o in orderedRest) ModelPickerOptionItem(o),
    ],
  ];
}
