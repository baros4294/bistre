import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import 'memory_ledger_facets.dart';

/// Formats a compact, tabular-numeral timestamp for a memory ledger row using
/// system-aware clock time today (respecting [BistreLocalizationController.use24HourClock],
/// defaulting to universal 24-hour `HH:mm`), localized `Nd` within 7 days, and
/// universal ISO `YYYY-MM-DD` for older entries. Returns `null` for synthetic
/// test timestamps below epoch 1e9 ms.
String? formatMemoryTimestamp(
  int updatedAtMs, {
  required DateTime now,
  required BistreLocalizationController l10n,
  bool? use24Hour,
}) {
  if (updatedAtMs < 1000000000) return null;
  final todayStart = DateTime(now.year, now.month, now.day);
  final todayMs = todayStart.millisecondsSinceEpoch;
  final dt = DateTime.fromMillisecondsSinceEpoch(updatedAtMs);
  if (updatedAtMs >= todayMs) {
    return l10n.formatClockTime(
      dt,
      use24Hour: use24Hour ?? l10n.use24HourClock,
    );
  }
  final weekMs = todayMs - 7 * Duration.millisecondsPerDay;
  if (updatedAtMs >= weekMs) {
    final dtDayStart = DateTime(
      dt.year,
      dt.month,
      dt.day,
    ).millisecondsSinceEpoch;
    final days = ((todayMs - dtDayStart) ~/ Duration.millisecondsPerDay).clamp(
      1,
      7,
    );
    return l10n.t(L10nKey.usageUnitDays, {'value': '$days'});
  }
  final mm = dt.month.toString().padLeft(2, '0');
  final dd = dt.day.toString().padLeft(2, '0');
  final raw = '${dt.year}-$mm-$dd';
  return l10n.textDirection == TextDirection.rtl ? l10n.isolateLtr(raw) : raw;
}

/// Editorial memory ledger row with a directional `2.5 px` start-edge rubric
/// rail (`accentBrass` when pinned/selected, `accentWax` when editing, mirrored
/// in Arabic RTL), borderless inline tabular metadata, quiet hover/focus-reveal
/// desktop actions via [RestAccessibleActions] with zero vertical layout jump,
/// and `AdaptiveTapTarget` (`>= 48 dp` on mobile).
class MemoryLedgerRow extends StatelessWidget {
  const MemoryLedgerRow({
    super.key,
    required this.entry,
    required this.rowPadding,
    required this.isEditing,
    required this.editController,
    required this.editFocus,
    required this.placeholder,
    required this.timestampLabel,
    required this.onTogglePin,
    required this.onBeginEdit,
    required this.onCancelEdit,
    required this.onCommitEdit,
    required this.onDelete,
    this.onCopy,
    this.onSelect,
    this.selected = false,
    this.recentlySaved = false,
    this.reduceMotionOverride = false,
  });

  final EngineMemoryEntry entry;
  final EdgeInsetsGeometry rowPadding;
  final bool isEditing;
  final bool selected;
  final bool recentlySaved;
  final bool reduceMotionOverride;
  final TextEditingController editController;
  final FocusNode editFocus;
  final String placeholder;
  final String? timestampLabel;
  final Future<void> Function() onTogglePin;
  final VoidCallback onBeginEdit;
  final VoidCallback onCancelEdit;
  final Future<void> Function() onCommitEdit;
  final Future<void> Function() onDelete;
  final VoidCallback? onCopy;
  final VoidCallback? onSelect;

  static const double _kRailWidth = 2.5;
  static const double _kRailStartInset = 12.0;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    if (isEditing) {
      return _buildEditRow(t, l);
    }
    final compactPhone = isPhoneWidth(context);
    final pinnedTint = (entry.pinned || selected) && !t.reducedEffects
        ? BistreHsv.blendOver(
            t.accentBrass.withValues(
              alpha: selected
                  ? (t.isDark ? 0.11 : 0.065)
                  : (t.isDark ? 0.075 : 0.04),
            ),
            t.bgElevated,
          )
        : null;

    return BistreActionRow(
      selected: entry.pinned || selected,
      builder: (ctx, hovered, hasFocusWithin) {
        final showActions = compactPhone || hovered || hasFocusWithin;
        final bg = hovered
            ? t.hoverTint
            : hasFocusWithin
            ? t.hoverTint.withValues(alpha: 0.72)
            : pinnedTint;
        final Color? railColor = hasFocusWithin || entry.pinned || selected
            ? (t.reducedEffects ? t.borderControl : t.accentBrass)
            : hovered
            ? (t.reducedEffects
                  ? t.borderControl
                  : t.accentBrass.withValues(alpha: 0.72))
            : null;
        final body = _buildRestingBody(
          t,
          l,
          compactPhone: compactPhone,
          showActions: showActions,
        );
        final framed = Stack(
          children: [
            body,
            if (railColor != null)
              PositionedDirectional(
                key: ValueKey<String>('memory_rail_${entry.id}'),
                start: 0,
                top: 6,
                bottom: 6,
                width: _kRailWidth,
                child: ColoredBox(color: railColor),
              ),
          ],
        );
        final surface = bg == null
            ? framed
            : ColoredBox(color: bg, child: framed);
        return entry.pinned
            ? KeyedSubtree(
                key: ValueKey<String>('memory_pinned_row_${entry.id}'),
                child: surface,
              )
            : surface;
      },
    );
  }

  Widget _buildActions(BistreThemeData t, BistreLocalizationController l) =>
      bistreRow([
        if (onCopy != null)
          AdaptiveTapTarget(
            compact: true,
            child: BistreCopyIconButton(
              key: ValueKey<String>('memory_copy_${entry.id}'),
              onCopy: onCopy!,
              size: 14,
              dimension: 28,
              color: t.inkMuted,
              semanticsLabel: l.t(L10nKey.chatActionCopy),
              copiedSemanticsLabel: l.t(L10nKey.chatActionCopied),
            ),
          ),
        AdaptiveTapTarget(
          compact: true,
          child: BistreIconButton(
            key: ValueKey<String>('memory_pin_${entry.id}'),
            icon: entry.pinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            size: 14,
            dimension: 28,
            color: entry.pinned ? t.accentBrass : t.inkMuted,
            semanticsLabel: l.t(
              entry.pinned ? L10nKey.memoryUnpin : L10nKey.memoryPin,
              {'content': entry.content},
            ),
            onPressed: () => unawaited(onTogglePin()),
          ),
        ),
        AdaptiveTapTarget(
          compact: true,
          child: BistreIconButton(
            key: ValueKey<String>('memory_edit_${entry.id}'),
            icon: BistreUiIcon.edit,
            size: 14,
            dimension: 28,
            color: t.inkMuted,
            semanticsLabel: l.t(L10nKey.memoryEdit, {'content': entry.content}),
            onPressed: onBeginEdit,
          ),
        ),
        AdaptiveTapTarget(
          compact: true,
          child: BistreTwoPressConfirmButton.icon(
            key: ValueKey<String>('memory_delete_${entry.id}'),
            semanticsLabel: l.t(L10nKey.memoryDelete, {
              'content': entry.content,
            }),
            confirmLabel: l.t(L10nKey.memoryDeleteConfirm),
            onConfirmed: () => unawaited(onDelete()),
          ),
        ),
      ], spacing: 2);

  Widget? _buildMetaStrip(BistreThemeData t, BistreLocalizationController l) {
    final ts = timestampLabel;
    final scope = entry.scope.trim();
    final tags = extractLedgerTags(entry.content, key: entry.key);
    final items = <Widget>[
      if (entry.pinned)
        InkText.caption(
          l.t(L10nKey.memoryPinnedBadge),
          color: t.reducedEffects ? t.inkPrimary : t.accentBrass,
          fontWeight: FontWeight.w600,
        ),
      if (scope.isNotEmpty)
        InkText.caption(scope, color: t.inkMuted, singleLine: true),
      if (tags.isNotEmpty)
        InkText.caption(
          tags.first,
          color: t.inkMuted,
          tabularFigures: true,
          singleLine: true,
        ),
      if (ts != null && ts.isNotEmpty)
        Directionality(
          textDirection: TextDirection.ltr,
          child: InkText.caption(
            ts,
            key: ValueKey<String>('memory_ts_${entry.id}'),
            color: t.inkMuted,
            tabularFigures: true,
            textDirection: TextDirection.ltr,
          ),
        ),
      if (recentlySaved)
        BistreSavedHairlinePulse(
          key: ValueKey<String>('memory_saved_pulse_${entry.id}'),
          active: recentlySaved,
          reduceMotionOverride: reduceMotionOverride,
        ),
    ];
    if (items.isEmpty) return null;
    return bistreWrap(
      items,
      spacing: BistreSpacing.s8,
      runSpacing: 2,
      center: true,
    );
  }

  Widget _buildRestingBody(
    BistreThemeData t,
    BistreLocalizationController l, {
    required bool compactPhone,
    required bool showActions,
  }) {
    final actions = _buildActions(t, l);
    final meta = _buildMetaStrip(t, l);
    final prose = OwnDirection(
      text: entry.content,
      child: InkText.compact(entry.content, color: t.inkPrimary),
    );
    final selectableProse = onSelect == null
        ? prose
        : BistreInteractive(
            key: ValueKey<String>('memory_select_${entry.id}'),
            onTap: onSelect,
            selected: selected,
            semanticsLabel: entry.content,
            focusBorderRadius: BistreRadius.r6,
            builder: (_, _, _) => prose,
          );

    if (compactPhone) {
      return rowPadding.pad(
        BistreSpacing.only(s: _kRailStartInset).pad(
          bistreColumn(
            [
              selectableProse,
              bistreWrap(
                [if (meta != null) meta, actions],
                spacing: BistreSpacing.s8,
                runSpacing: 4,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
            ],
            spacing: 6,
            start: true,
          ),
        ),
      );
    }

    return rowPadding.pad(
      BistreSpacing.only(s: _kRailStartInset).pad(
        bistreRow([
          bistreColumn(
            [selectableProse, if (meta != null) meta],
            spacing: 4,
            start: true,
          ).exp,
          const SizedBox(width: 8),
          RestAccessibleActions(
            visible: showActions,
            collapseWhenHidden: false,
            child: actions,
          ),
        ], max: true),
      ),
    );
  }

  Widget _buildEditRow(BistreThemeData t, BistreLocalizationController l) =>
      Stack(
        children: [
          ColoredBox(
            color: t.hoverTint,
            child: rowPadding.pad(
              BistreSpacing.only(s: _kRailStartInset).pad(
                bistreColumn([
                  QuillInput(
                    controller: editController,
                    focusNode: editFocus,
                    placeholder: placeholder,
                    semanticsLabel: l.t(L10nKey.memoryEdit, {
                      'content': entry.content,
                    }),
                    maxLines: 3,
                    compact: true,
                    onSubmitted: () => unawaited(onCommitEdit()),
                  ),
                  bistreWrap(
                    [
                      EngravedButton(
                        label: l.t(L10nKey.threadCancel),
                        compact: true,
                        onPressed: onCancelEdit,
                      ),
                      EngravedButton(
                        label: l.t(L10nKey.threadSave),
                        primary: true,
                        compact: true,
                        onPressed: () => unawaited(onCommitEdit()),
                      ),
                    ],
                    spacing: BistreSpacing.s8,
                    alignment: WrapAlignment.end,
                  ),
                ], spacing: BistreSpacing.s8),
              ),
            ),
          ),
          PositionedDirectional(
            key: ValueKey<String>('memory_rail_${entry.id}'),
            start: 0,
            top: 6,
            bottom: 6,
            width: _kRailWidth,
            child: ColoredBox(
              color: t.reducedEffects ? t.borderControl : t.accentWax,
            ),
          ),
        ],
      );
}
