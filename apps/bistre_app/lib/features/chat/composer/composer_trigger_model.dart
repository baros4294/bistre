import 'dart:math' as math;

import 'package:flutter/widgets.dart' show TextDirection, immutable;

import '../../../bridge/action_stream.dart'
    show ActionTriggerRoute, parseActionTrigger;
import '../../../design/primitives/bistre_icons.dart';

/// Extracts the active `/` slash or `@` mention trigger route (prefix, query, and
/// UTF-16 replacement span) from composer [text] at [cursorUtf16] via the single
/// Rust trigger-prefix router (`bistre_protocol::parse_action_trigger`).
ActionTriggerRoute parseComposerTrigger(String text, {int? cursorUtf16}) {
  final route = parseActionTrigger(text, cursorUtf16: cursorUtf16);
  return route.prefix.isEmpty ? ActionTriggerRoute.empty : route;
}

/// Replaces the active `@mention` span in [text] using [route] (or by parsing
/// [text] at [cursorUtf16] when [route] is omitted) and returns the updated text
/// paired with the new collapsed UTF-16 caret offset right after [replacement].
({String text, int cursorOffset}) replaceComposerMentionToken(
  String text,
  String replacement, {
  int? cursorUtf16,
  ActionTriggerRoute? route,
  int? cursorOffsetInReplacement,
}) {
  final resolved =
      route ?? parseComposerTrigger(text, cursorUtf16: cursorUtf16);
  if (resolved.prefix != '@') {
    final fallbackCaret = (cursorUtf16 != null && cursorUtf16 >= 0)
        ? cursorUtf16.clamp(0, text.length)
        : text.length;
    return (text: text, cursorOffset: fallbackCaret);
  }
  final start = resolved.replaceStart.clamp(0, text.length);
  final end = resolved.replaceEnd.clamp(start, text.length);
  final nextText = text.replaceRange(start, end, replacement);
  final relativeCaret = (cursorOffsetInReplacement ?? replacement.length).clamp(
    0,
    replacement.length,
  );
  return (text: nextText, cursorOffset: start + relativeCaret);
}

/// One selectable entry in the vertical `@` mention or `/` slash command menu.
@immutable
class ComposerTriggerItem {
  const ComposerTriggerItem({
    required this.token,
    required this.label,
    required this.description,
    required this.icon,
    this.cursorOffset,
    this.badge,
    this.group,
    this.labelDirection = TextDirection.ltr,
    this.descriptionDirection,
  });

  final String token, label, description;
  final BistreUiIcon icon;
  final int? cursorOffset;
  final String? badge, group;
  final TextDirection? labelDirection, descriptionDirection;

  String get semanticLabel =>
      description.isEmpty ? label : '$label $description';
}

/// Flattened virtualized list entry for `ComposerTriggerMenu`.
sealed class TriggerListEntry {
  const TriggerListEntry();
}

final class TriggerGroupHeaderEntry extends TriggerListEntry {
  const TriggerGroupHeaderEntry({
    required this.title,
    required this.count,
    required this.showTopDivider,
  });

  final String title;
  final int count;
  final bool showTopDivider;
}

final class TriggerRowEntry extends TriggerListEntry {
  const TriggerRowEntry({
    required this.item,
    required this.itemIndex,
    required this.showTopDivider,
  });

  final ComposerTriggerItem item;
  final int itemIndex;
  final bool showTopDivider;
}

/// Flattens grouped [items] into virtualizable header and row entries.
List<TriggerListEntry> buildTriggerEntries(
  List<ComposerTriggerItem> items, {
  required String menuTitle,
}) {
  final hasGroups = items.any((item) => (item.group ?? '').trim().isNotEmpty);
  if (!hasGroups) {
    return <TriggerListEntry>[
      for (var i = 0; i < items.length; i++)
        TriggerRowEntry(item: items[i], itemIndex: i, showTopDivider: i > 0),
    ];
  }
  final out = <TriggerListEntry>[];
  final cleanTitle = menuTitle.trim();
  var i = 0;
  while (i < items.length) {
    final grp = (items[i].group ?? '').trim();
    var j = i + 1;
    while (j < items.length && (items[j].group ?? '').trim() == grp) {
      j++;
    }
    final emitHeader = grp.isNotEmpty && !(out.isEmpty && grp == cleanTitle);
    if (emitHeader) {
      out.add(
        TriggerGroupHeaderEntry(
          title: grp,
          count: j - i,
          showTopDivider: out.isNotEmpty,
        ),
      );
    }
    for (var k = i; k < j; k++) {
      out.add(
        TriggerRowEntry(
          item: items[k],
          itemIndex: k,
          showTopDivider: k > i || (!emitHeader && out.isNotEmpty),
        ),
      );
    }
    i = j;
  }
  return out;
}

/// Maps a selectable [itemIndex] to its flat index in [entries].
int flatIndexForTriggerItem(List<TriggerListEntry> entries, int itemIndex) {
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    if (e is TriggerRowEntry && e.itemIndex == itemIndex) return i;
  }
  return 0;
}

/// Viewport-bounded layout metrics for `ComposerTriggerMenu`.
typedef TriggerMenuMetrics = ({
  bool showKeyFooter,
  int visibleRows,
  double listMaxHeight,
});

/// Computes bounded visible row count and list max-height so the menu never
/// overflows on compact screens or at 200% text scale.
TriggerMenuMetrics computeTriggerMenuMetrics({
  required double viewportHeight,
  required double viewInsetBottom,
  required double verticalPadding,
  required double textScale,
  required bool phone,
  required bool compactHeight,
}) {
  final scale = math.max(1.0, textScale);
  final showKeyFooter = !phone && !compactHeight && scale < 1.5;
  final usableH = math.max(
    0.0,
    viewportHeight - viewInsetBottom - verticalPadding,
  );
  final availH = usableH * 0.44;
  final rowH = (phone ? 48.0 : 34.0) * scale + 12.0;
  final chromeH = (showKeyFooter ? 64.0 : 34.0) * scale;
  final maxSafeListH = math.max(rowH, usableH - chromeH - 24.0);
  final availListH = math.min(
    maxSafeListH,
    math.max(rowH + 8.0, availH - chromeH),
  );
  final visibleRows = (math.max(0.0, availListH - 8.0) / rowH).floor().clamp(
    2,
    6,
  );
  return (
    showKeyFooter: showKeyFooter,
    visibleRows: visibleRows,
    listMaxHeight: math.min(maxSafeListH, visibleRows * rowH),
  );
}
