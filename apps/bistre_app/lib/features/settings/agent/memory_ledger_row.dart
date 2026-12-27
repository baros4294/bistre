import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Formats a compact, tabular-numeral timestamp for a memory ledger row using
/// system-aware clock time today (defaulting to universal 24-hour `HH:mm`),
/// localized `Nd` within 7 days, and universal ISO `YYYY-MM-DD` for older
/// entries. Returns `null` for synthetic test timestamps below epoch 1e9 ms.
String? formatMemoryTimestamp(
  int updatedAtMs, {
  required DateTime now,
  required BistreLocalizationController l10n,
  bool use24Hour = true,
}) {
  if (updatedAtMs < 1000000000) return null;
  final todayStart = DateTime(now.year, now.month, now.day);
  final todayMs = todayStart.millisecondsSinceEpoch;
  final dt = DateTime.fromMillisecondsSinceEpoch(updatedAtMs);
  if (updatedAtMs >= todayMs) {
    return l10n.formatClockTime(dt, use24Hour: use24Hour);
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
/// rail (`accentBrass` when pinned, `accentWax` on active/focus/edit, mirrored
/// in Arabic RTL), quiet hover/focus-reveal actions via [RestAccessibleActions]
/// with zero vertical layout jump, and system-aware tabular timestamps.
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
    this.recentlySaved = false,
    this.reduceMotionOverride = false,
  });

  final EngineMemoryEntry entry;
  final EdgeInsetsGeometry rowPadding;
  final bool isEditing;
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

  static const double _kRailWidth = 2.0;
  static const double _kRailStartInset = 12.0;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    if (isEditing) {
      return _buildEditRow(t, l);
    }
    final alwaysShowActions = isPhoneWidth(context);
    final pinnedTint = entry.pinned && !t.reducedEffects
        ? BistreHsv.blendOver(
            t.accentBrass.withValues(alpha: t.isDark ? 0.08 : 0.045),
            t.bgElevated,
          )
        : null;

    return BistreActionRow(
      selected: entry.pinned,
      builder: (ctx, hovered, hasFocusWithin) {
        final showActions = alwaysShowActions || hovered || hasFocusWithin;
        final bg = hovered
            ? t.hoverTint
            : hasFocusWithin
            ? t.hoverTint.withValues(alpha: 0.72)
            : pinnedTint;
        final Color? railColor = hasFocusWithin || entry.pinned
            ? (t.reducedEffects ? t.borderControl : t.accentBrass)
            : hovered
            ? (t.reducedEffects
                  ? t.borderControl
                  : t.accentBrass.withValues(alpha: 0.72))
            : null;
        final body = _buildRestingBody(t, l, showActions: showActions);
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

  Widget _buildRestingBody(
    BistreThemeData t,
    BistreLocalizationController l, {
    required bool showActions,
  }) {
    final ts = timestampLabel;
    final hasMeta =
        entry.pinned || recentlySaved || (ts != null && ts.isNotEmpty);
    final actions = bistreRow([
      if (onCopy != null)
        BistreCopyIconButton(
          key: ValueKey<String>('memory_copy_${entry.id}'),
          onCopy: onCopy!,
          size: 14,
          dimension: 28,
          color: t.inkMuted,
          semanticsLabel: l.t(L10nKey.chatActionCopy),
          copiedSemanticsLabel: l.t(L10nKey.chatActionCopied),
        ),
      BistreIconButton(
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
      BistreIconButton(
        key: ValueKey<String>('memory_edit_${entry.id}'),
        icon: BistreUiIcon.edit,
        size: 14,
        dimension: 28,
        color: t.inkMuted,
        semanticsLabel: l.t(L10nKey.memoryEdit, {'content': entry.content}),
        onPressed: onBeginEdit,
      ),
      BistreTwoPressConfirmButton.icon(
        key: ValueKey<String>('memory_delete_${entry.id}'),
        semanticsLabel: l.t(L10nKey.memoryDelete, {'content': entry.content}),
        confirmLabel: l.t(L10nKey.memoryDeleteConfirm),
        onConfirmed: () => unawaited(onDelete()),
      ),
    ], spacing: 2);

    return rowPadding.pad(
      BistreSpacing.only(s: _kRailStartInset).pad(
        bistreRow([
          bistreColumn(
            [
              InkText.compact(entry.content, color: t.inkPrimary),
              if (hasMeta)
                bistreWrap(
                  [
                    if (entry.pinned)
                      InkText.caption(
                        l.t(L10nKey.memoryPinnedBadge),
                        color: t.accentBrass,
                        fontWeight: FontWeight.w600,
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
                  ],
                  spacing: BistreSpacing.s8,
                  runSpacing: 2,
                  center: true,
                ),
            ],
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
