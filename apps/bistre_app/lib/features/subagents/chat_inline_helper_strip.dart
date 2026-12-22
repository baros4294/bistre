import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/layout/formatters.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/feed/folio_message_cards.dart' show ReadingColumn;
import '../shell/controller/folio_controller.dart';
import 'subagent_overlay_coordinator.dart';

/// Collapsible active-thread helper strip docked above the composer inside the chat column.
/// Renders nothing when the active chat has no active, awaiting-approval, or conflict-preserved
/// helpers so normal chats retain full reading space with zero persistent chrome.
class ChatInlineHelperStrip extends StatefulWidget {
  const ChatInlineHelperStrip({super.key, required this.controller});

  final FolioController controller;

  @override
  State<ChatInlineHelperStrip> createState() => _ChatInlineHelperStripState();
}

class _ChatInlineHelperStripState extends State<ChatInlineHelperStrip>
    with SubagentRunControlMixin<ChatInlineHelperStrip> {
  bool _open = true;

  @override
  FolioController get subagentController => widget.controller;

  @override
  Widget build(BuildContext context) {
    final runs = inlineStripSubagents(widget.controller);
    if (runs.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return SubagentOverlayHost(
      controller: widget.controller,
      child: Builder(
        builder: (ctx) => BistreSpacing.only(t: 4, b: 6).pad(
          ReadingColumn(
            child: KeyedSubtree(
              key: const ValueKey<String>('chat_inline_helper_strip'),
              child: bistrePanel(
                theme.bgSurface,
                radius: BistreRadius.card,
                border: theme.borderHairline,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildHeader(theme, l10n, runs.length),
                    if (_open) ...[
                      const FolioDivider(),
                      for (var i = 0; i < runs.length; i++) ...[
                        if (i > 0) const FolioDivider(),
                        _buildHelperRow(ctx, theme, l10n, runs[i]),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int count,
  ) {
    final label = l10n.t(L10nKey.subagentStripHeader, {'count': count});
    return BistreInteractive(
      semanticsLabel: label,
      expanded: _open,
      focusBorderRadius: 10,
      onTap: () => setState(() => _open = !_open),
      builder: (_, hovered, _) => bistrePanel(
        hovered ? theme.hoverTint : theme.bgSurface,
        radius: BistreRadius.card,
        child: BistreSpacing.xy(12, 8).pad(
          Row(
            spacing: 8,
            children: [
              InkText.label(
                label,
                color: theme.inkPrimary,
                singleLine: true,
              ).exp,
              (_open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd)
                  .glyph(12, theme.inkMuted),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHelperRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineAgentRun run,
  ) {
    final profile = l10n.t(subagentProfileKey(run));
    final approvals = pendingSubagentApprovalsFor(widget.controller, run);
    final summary =
        '${l10n.t(subagentStatusKey(run.status))} · '
        '${formatSubagentElapsed(run, widget.controller.now())} · '
        '${formatMicrosUsd(run.costMicros, showSubCent: true, isolateLtr: l10n.textDirection == TextDirection.rtl)}';
    void inspect() =>
        SubagentOverlayCoordinator.openDrawer(context, widget.controller, run);

    return BistreSpacing.xy(12, 8).pad(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              BistreInteractive(
                semanticsLabel: '$profile · $summary',
                focusBorderRadius: 6,
                onTap: inspect,
                builder: (_, hovered, _) => bistrePanel(
                  hovered ? theme.hoverTint : theme.bgSurface,
                  radius: BistreRadius.tiny,
                  child: BistreSpacing.xy(2, 2).pad(
                    Wrap(
                      spacing: 8,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        subagentStatusDot(
                          subagentStatusColor(theme, run.status),
                        ),
                        InkText.label(profile, color: theme.inkPrimary),
                        InkText.caption(summary, color: theme.inkMuted),
                      ],
                    ),
                  ),
                ),
              ),
              if (approvals.isEmpty)
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    ...buildSubagentRunButtons(context, widget.controller, run),
                    if (run.isActive)
                      buildSubagentControlButton(
                        l10n,
                        run,
                        busy: isSubagentBusy(run),
                        onPressed: () =>
                            unawaited(runSubagentControl(run, 'stop')),
                      ),
                  ],
                ),
            ],
          ),
          for (final ap in approvals)
            buildSubagentApprovalCard(
              context,
              widget.controller,
              profile,
              ap,
              onInspect: inspect,
            ),
        ],
      ),
    );
  }
}
