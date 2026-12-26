import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/layout/formatters.dart';
import '../../design/motion/bistre_motion_widgets.dart';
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
    return SubagentOverlayHost(
      controller: widget.controller,
      child: runs.isEmpty
          ? const SizedBox.shrink()
          : ValueListenableBuilder<int>(
              valueListenable: SubagentOverlayCoordinator.openDrawerCount,
              builder: (ctx, openDrawers, _) {
                final theme = BistreTheme.of(ctx);
                final l10n = BistreLocalizations.of(ctx);
                final card = BistreSpacing.only(t: 4, b: 6).pad(
                  ReadingColumn(
                    child: KeyedSubtree(
                      key: const ValueKey<String>('chat_inline_helper_strip'),
                      child: FolioSurface(
                        tone: FolioTone.elevated,
                        borderRadius: BistreRadius.r12,
                        boxShadow: theme.cardShadow,
                        padding: EdgeInsets.zero,
                        child: bistreColumn([
                          _buildHeader(ctx, theme, l10n, runs.length),
                          if (_open)
                            FolioFadeSlide(
                              beginOffset: const Offset(0, -0.04),
                              fade: true,
                              reduceMotionOverride:
                                  widget.controller.reduceMotionOverride,
                              child: bistreColumn([
                                const FolioDivider(),
                                for (var i = 0; i < runs.length; i++) ...[
                                  if (i > 0) const FolioDivider(),
                                  _buildHelperRow(ctx, theme, l10n, runs[i]),
                                ],
                              ]),
                            ),
                        ]),
                      ),
                    ),
                  ),
                );
                if (openDrawers <= 0) return card;
                return LayoutBuilder(
                  builder: (_, c) {
                    const drawerWidth = 460.0;
                    if (c.maxWidth - drawerWidth < 280.0) {
                      return const SizedBox.shrink();
                    }
                    return const EdgeInsetsDirectional.only(end: drawerWidth)
                        .pad(card);
                  },
                );
              },
            ),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    int count,
  ) {
    final label = l10n.t(L10nKey.subagentStripHeader, {'count': count});
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return BistreInteractive(
      semanticsLabel: label,
      expanded: _open,
      focusBorderRadius: 10,
      onTap: () => setState(() => _open = !_open),
      builder: (_, hovered, _) => bistrePanel(
        hovered ? theme.hoverTint : theme.bgElevated,
        radius: BistreRadius.card,
        padding: BistreSpacing.xy(12, 8),
        child: bistreRow(
          [
            InkText(
              label,
              role: InkTextRole.labelStrong,
              color: theme.inkPrimary,
              singleLine: true,
              tabularFigures: true,
            ).exp,
            RepaintBoundary(
              child: AnimatedRotation(
                turns: _open ? 0.0 : (isRtl ? 0.25 : -0.25),
                duration: BistreMotion.microDuration(
                  context,
                  reduceMotionOverride: widget.controller.reduceMotionOverride,
                ),
                curve: BistreMotion.easeOut,
                child: BistreUiIcon.chevronDown.glyph(12, theme.inkMuted),
              ),
            ),
          ],
          spacing: 8,
          max: true,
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
    void inspect() => SubagentOverlayCoordinator.openDrawer(context, run);

    return BistreSpacing.xy(12, 8).pad(
      bistreColumn([
        bistreWrap(
          [
            BistreInteractive(
              semanticsLabel: '$profile · $summary',
              focusBorderRadius: 6,
              onTap: inspect,
              builder: (_, hovered, _) => bistrePanel(
                hovered ? theme.hoverTint : theme.bgElevated,
                radius: BistreRadius.tiny,
                padding: BistreSpacing.xy(2, 2),
                child: bistreWrap(
                  [
                    subagentStatusDot(subagentStatusColor(theme, run.status)),
                    InkText.label(profile, color: theme.inkPrimary),
                    InkText.caption(
                      summary,
                      color: theme.inkMuted,
                      tabularFigures: true,
                    ),
                  ],
                  spacing: 8,
                  runSpacing: 2,
                  center: true,
                ),
              ),
            ),
            if (approvals.isEmpty)
              bistreWrap([
                ...buildSubagentRunButtons(context, widget.controller, run),
                if (run.isActive) subagentControlBtn(l10n, run),
              ], spacing: 6),
          ],
          spacing: 8,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          center: true,
        ),
        for (final ap in approvals)
          buildSubagentApprovalCard(
            context,
            widget.controller,
            profile,
            ap,
            onInspect: inspect,
          ),
      ]),
    );
  }
}
