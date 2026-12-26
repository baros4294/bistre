import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Compact, scannable DAG-anchored Shared Todo Ledger bar mounted above the
/// composer whenever the active branch has todo items.
class SharedTodoLedgerBar extends StatefulWidget {
  const SharedTodoLedgerBar({
    super.key,
    required this.todos,
    this.reduceMotionOverride = false,
  });

  final List<EngineTodoItemRecord> todos;
  final bool reduceMotionOverride;

  @override
  State<SharedTodoLedgerBar> createState() => _SharedTodoLedgerBarState();
}

class _SharedTodoLedgerBarState extends State<SharedTodoLedgerBar> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final todos = widget.todos;
    if (todos.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final activeTodos = [
      for (final t in todos)
        if (!t.isCancelled) t,
    ];
    final total = activeTodos.isEmpty ? todos.length : activeTodos.length;
    final done = activeTodos.where((t) => t.isCompleted).length;
    final headline =
        todos.where((t) => t.isInProgress).firstOrNull ??
        todos.where((t) => t.isPending).firstOrNull ??
        todos.last;
    final allDone = total > 0 && done == total;
    final progress = total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0;
    final statusColor = allDone ? theme.statusOk : theme.accentBrass;
    final countArgs = <String, Object>{'done': done, 'total': total};
    final countFill = allDone
        ? BistreHsv.blendOver(
            theme.statusOk.withValues(alpha: theme.isDark ? 0.16 : 0.10),
            theme.bgSurface,
          )
        : theme.bgSurface;

    final availHeight = math.max(
      0.0,
      MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom -
          MediaQuery.paddingOf(context).vertical,
    );
    final listMaxHeight = (availHeight * 0.34).clamp(96.0, 320.0);

    return FolioSurface(
      key: const Key('shared_todo_ledger_bar'),
      tone: FolioTone.elevated,
      borderRadius: BistreRadius.r12,
      padding: EdgeInsetsDirectional.zero,
      boxShadow: theme.cardShadow,
      child: bistreColumn([
        BistreInteractive(
          key: const Key('shared_todo_ledger_toggle'),
          semanticsLabel: l10n.t(L10nKey.chatTodoLedgerSemantics, countArgs),
          expanded: _expanded,
          onTap: () => setState(() => _expanded = !_expanded),
          builder: (_, hovered, _) => bistrePanel(
            hovered ? theme.hoverTint : null,
            radius: BistreRadius.card,
            padding: BistreSpacing.steb(12, 9, 10, 9),
            child: bistreColumn([
              bistreRow(
                [
                  BistreUiIcon.check.glyph(14, statusColor),
                  bistrePanel(
                    countFill,
                    radius: BistreRadius.full,
                    border: allDone
                        ? theme.statusOk.withValues(alpha: 0.36)
                        : theme.borderHairline,
                    padding: BistreSpacing.xy(8, 2),
                    child: InkText.caption(
                      l10n.t(L10nKey.chatTodoLedgerBadge, countArgs),
                      color: allDone ? theme.statusOk : theme.inkSecondary,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                  ),
                  InkText.compact(
                    headline.title,
                    color: theme.inkPrimary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ).exp,
                  (_expanded
                          ? BistreUiIcon.chevronUp
                          : BistreUiIcon.chevronDown)
                      .glyph(14, theme.inkMuted),
                ],
                spacing: BistreSpacing.s8,
                max: true,
              ),
              const SizedBox(height: 7),
              SizedBox(
                height: 4,
                child: ClipRRect(
                  borderRadius: BistreRadius.full,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(
                        color: theme.borderHairline.withValues(alpha: 0.8),
                      ),
                      FractionallySizedBox(
                        alignment: AlignmentDirectional.centerStart,
                        widthFactor: progress,
                        child: ColoredBox(color: statusColor),
                      ),
                    ],
                  ),
                ),
              ),
            ]),
          ),
        ),
        DisclosureReveal(
          open: _expanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: bistreColumn([
            const FolioDivider(),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: listMaxHeight),
              child: ClipRRect(
                borderRadius: BistreRadius.card,
                child: ScrollEdgeFade.singleChild(
                  fadeColor: theme.bgElevated,
                  padding: BistreSpacing.xy(BistreSpacing.s12, 10),
                  child: bistreColumn([
                    for (final todo in todos) _buildTodoRow(theme, todo),
                  ], spacing: BistreSpacing.s8),
                ),
              ),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _buildTodoRow(BistreThemeData theme, EngineTodoItemRecord todo) {
    final glyph = switch (todo.status) {
      'completed' => BistreUiIcon.check.glyph(13, theme.statusOk),
      'in_progress' => BistreUiIcon.refresh.glyph(13, theme.accentBrass),
      'cancelled' => BistreUiIcon.close.glyph(13, theme.inkMuted),
      _ => Container(
        width: 8,
        height: 8,
        margin: const EdgeInsetsDirectional.all(2.5),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: theme.inkMuted, width: 1.5),
        ),
      ),
    };
    final muted = todo.isCompleted || todo.isCancelled;
    final active = todo.isInProgress;
    final row = bistreRow(
      [
        BistreSpacing.only(t: 2).pad(glyph),
        bistreColumn(
          [
            InkText.compact(
              todo.title,
              maxLines: 2,
              color: muted ? theme.inkMuted : theme.inkPrimary,
              fontWeight: active ? FontWeight.w500 : null,
            ),
            if (todo.details.trim().isNotEmpty)
              InkText.caption(
                todo.details.trim(),
                color: theme.inkMuted,
                maxLines: 2,
              ),
            if (todo.proofLinks.isNotEmpty)
              BistreSpacing.only(t: 3).pad(
                bistreWrap(
                  [
                    for (final link in todo.proofLinks)
                      bistrePanel(
                        theme.bgSurface,
                        radius: BistreRadius.full,
                        border: theme.borderHairline,
                        padding: BistreSpacing.xy(8, 2),
                        child: InkText.caption(
                          '${link.kind}: ${link.displayLabel}',
                          color: theme.inkSecondary,
                          singleLine: true,
                        ),
                      ),
                  ],
                  spacing: BistreSpacing.s4,
                  runSpacing: BistreSpacing.s4,
                ),
              ),
          ],
          spacing: 3,
          start: true,
        ).exp,
      ],
      spacing: BistreSpacing.s8,
      crossAxisAlignment: CrossAxisAlignment.start,
      max: true,
    );
    if (!active) return BistreSpacing.xy(8, 2).pad(row);
    return bistrePanel(
      theme.reducedEffects
          ? theme.bgSurface
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.12 : 0.07),
      radius: BistreRadius.control,
      border: theme.reducedEffects
          ? theme.accentBrass
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.28 : 0.22),
      padding: BistreSpacing.xy(8, 6),
      child: row,
    );
  }
}
