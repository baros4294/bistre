import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'shared_todo_ledger_visuals.dart';

export 'shared_todo_ledger_visuals.dart'
    show TodoLedgerSummary, TodoProgressPainter;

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
    final summary = TodoLedgerSummary.fromTodos(todos);
    final allDone = summary.allDone;
    final statusColor = allDone ? theme.statusOk : theme.accentBrass;
    final progressColor = allDone ? theme.statusOk : theme.accentWax;
    final countArgs = <String, Object>{
      'done': summary.done,
      'total': summary.total,
    };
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
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return DecoratedBox(
      key: const Key('shared_todo_ledger_bar'),
      decoration: BoxDecoration(
        color: theme.bgElevated,
        borderRadius: BistreRadius.card,
        border: Border.all(color: hairline),
      ),
      child: ClipRRect(
        borderRadius: BistreRadius.card,
        child: bistreColumn([
          BistreInteractive(
            key: const Key('shared_todo_ledger_toggle'),
            semanticsLabel: l10n.t(L10nKey.chatTodoLedgerSemantics, countArgs),
            expanded: _expanded,
            onTap: () => setState(() => _expanded = !_expanded),
            builder: (_, hovered, _) => ColoredBox(
              color: hovered ? theme.hoverTint : const Color(0x00000000),
              child: BistreSpacing.steb(12, 10, 10, 8).pad(
                bistreColumn([
                  bistreRow(
                    [
                      TodoStatusGlyph(
                        key: const Key('shared_todo_header_glyph'),
                        status: allDone ? 'completed' : 'pending_header',
                        color: statusColor,
                        reduceMotionOverride: widget.reduceMotionOverride,
                      ),
                      DecoratedBox(
                        key: const Key('shared_todo_header_badge'),
                        decoration: BoxDecoration(
                          color: countFill,
                          borderRadius: BistreRadius.tiny,
                        ),
                        child: BistreSpacing.xy(7, 2).pad(
                          InkText.caption(
                            l10n.t(L10nKey.chatTodoLedgerBadge, countArgs),
                            color: allDone
                                ? theme.statusOk
                                : theme.inkSecondary,
                            fontWeight: FontWeight.w600,
                            singleLine: true,
                            tabularFigures: true,
                          ),
                        ),
                      ),
                      Container(width: 1, height: 13, color: hairline),
                      InkText.compact(
                        summary.headline.title,
                        key: const Key('shared_todo_header_title'),
                        color: theme.inkPrimary,
                        fontWeight: FontWeight.w500,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ).exp,
                      VSyncDisclosureChevron(
                        key: const Key('shared_todo_header_chevron'),
                        open: _expanded,
                        vertical: true,
                        size: 14,
                        color: theme.inkMuted,
                        reduceMotionOverride: widget.reduceMotionOverride,
                      ),
                    ],
                    spacing: BistreSpacing.s8,
                    max: true,
                  ),
                  const SizedBox(height: 6),
                  TodoAnimatedProgressBar(
                    progress: summary.progress,
                    color: progressColor,
                    trackColor: theme.contextRingTrack,
                    trackBorderColor: hairline,
                    reduceMotionOverride: widget.reduceMotionOverride,
                  ),
                ]),
              ),
            ),
          ),
          DisclosureReveal(
            open: _expanded,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: bistreColumn([
              const FolioDivider(),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: listMaxHeight),
                child: ScrollEdgeFade.singleChild(
                  fadeColor: theme.bgElevated,
                  padding: EdgeInsetsDirectional.zero,
                  child: bistreColumn([
                    for (var i = 0; i < todos.length; i++) ...[
                      if (i > 0) const FolioDivider(),
                      _buildTodoRow(theme, todos[i]),
                    ],
                  ]),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _buildTodoRow(BistreThemeData theme, EngineTodoItemRecord todo) {
    final muted = todo.isCompleted || todo.isCancelled;
    final active = todo.isInProgress;
    final row = bistreRow(
      [
        BistreSpacing.only(t: 2).pad(
          TodoStatusGlyph(
            key: ValueKey<String>('todo_glyph_${todo.id}'),
            status: todo.status,
            color: todo.isCompleted
                ? theme.statusOk
                : active
                ? theme.accentBrass
                : theme.inkMuted,
            reduceMotionOverride: widget.reduceMotionOverride,
          ),
        ),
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
              bistreVerticalList(
                [
                  for (final link in todo.proofLinks)
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.bgSurface,
                        borderRadius: BistreRadius.tiny,
                      ),
                      child: BistreSpacing.xy(6, 2).pad(
                        bistreRow([
                          BistreUiIcon.document.glyph(10, theme.inkMuted),
                          InkText.caption(
                            '${link.kind}: ${link.displayLabel}',
                            color: theme.inkSecondary,
                            singleLine: true,
                          ).flexible,
                        ], spacing: 4),
                      ),
                    ),
                ],
                key: ValueKey<String>('todo_proof_links_${todo.id}'),
                padding: BistreSpacing.only(t: 2),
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
    if (!active) return BistreSpacing.xy(12, 9).pad(row);
    return BistreSpacing.xy(6, 2).pad(
      DecoratedBox(
        decoration: BoxDecoration(
          color: theme.bgSurface,
          borderRadius: BistreRadius.control,
        ),
        child: BistreSpacing.xy(8, 7).pad(row),
      ),
    );
  }
}
