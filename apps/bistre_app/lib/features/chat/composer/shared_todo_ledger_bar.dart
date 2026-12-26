import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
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
    final statusColor = allDone ? theme.statusOk : theme.accentBrass;
    final countArgs = <String, Object>{'done': done, 'total': total};

    return FolioSurface(
      key: const Key('shared_todo_ledger_bar'),
      tone: FolioTone.elevated,
      borderRadius: BistreRadius.r12,
      child: bistreColumn([
        BistreInteractive(
          key: const Key('shared_todo_ledger_toggle'),
          semanticsLabel: l10n.t(L10nKey.chatTodoLedgerSemantics, countArgs),
          expanded: _expanded,
          onTap: () => setState(() => _expanded = !_expanded),
          builder: (_, hovered, _) => bistrePanel(
            hovered ? theme.hoverTint : null,
            radius: BistreRadius.card,
            padding: BistreSpacing.xy(BistreSpacing.s12, BistreSpacing.s8),
            child: bistreRow(
              [
                BistreUiIcon.check.glyph(14, statusColor),
                WaxSealBadge(
                  label: l10n.t(L10nKey.chatTodoLedgerBadge, countArgs),
                  status: allDone ? WaxSealStatus.ok : WaxSealStatus.neutral,
                  tabularFigures: true,
                ),
                InkText.compact(
                  headline.title,
                  color: theme.inkPrimary,
                  maxLines: 1,
                ).exp,
                (_expanded ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown)
                    .glyph(14, theme.inkMuted),
              ],
              spacing: BistreSpacing.s8,
              max: true,
            ),
          ),
        ),
        DisclosureReveal(
          open: _expanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: bistreColumn([
            const FolioDivider(),
            BistreSpacing.xy(BistreSpacing.s12, BistreSpacing.s8).pad(
              bistreColumn([
                for (final todo in todos) _buildTodoRow(theme, todo),
              ], spacing: BistreSpacing.s8),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _buildTodoRow(BistreThemeData theme, EngineTodoItemRecord todo) {
    final (glyph, color) = switch (todo.status) {
      'completed' => (
        BistreUiIcon.check.glyph(13, theme.statusOk),
        theme.statusOk,
      ),
      'in_progress' => (
        BistreUiIcon.refresh.glyph(13, theme.accentBrass),
        theme.accentBrass,
      ),
      'cancelled' => (
        BistreUiIcon.close.glyph(13, theme.inkMuted),
        theme.inkMuted,
      ),
      _ => (
        Container(
          width: 8,
          height: 8,
          margin: const EdgeInsetsDirectional.all(2.5),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: theme.inkMuted, width: 1.5),
          ),
        ),
        theme.inkMuted,
      ),
    };
    final muted = todo.isCompleted || todo.isCancelled;
    return bistreRow(
      [
        BistreSpacing.only(t: 2).pad(glyph),
        bistreColumn(
          [
            InkText.compact(
              todo.title,
              maxLines: 2,
              color: muted ? theme.inkMuted : theme.inkPrimary,
            ),
            if (todo.details.trim().isNotEmpty)
              InkText.caption(
                todo.details.trim(),
                color: theme.inkMuted,
                maxLines: 2,
              ),
            if (todo.proofLinks.isNotEmpty)
              bistreWrap(
                [
                  for (final link in todo.proofLinks)
                    WaxSealBadge(
                      label: '${link.kind}: ${link.displayLabel}',
                      status: WaxSealStatus.neutral,
                    ),
                ],
                spacing: BistreSpacing.s4,
                runSpacing: BistreSpacing.s4,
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
  }
}
