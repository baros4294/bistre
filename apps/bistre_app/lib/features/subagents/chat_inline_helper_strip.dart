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
          : Builder(
              builder: (ctx) {
                final theme = BistreTheme.of(ctx);
                final l10n = BistreLocalizations.of(ctx);
                return BistreSpacing.only(t: 4, b: 6).pad(
                  ReadingColumn(
                    child: KeyedSubtree(
                      key: const ValueKey<String>('chat_inline_helper_strip'),
                      child: bistrePanel(
                        theme.bgSurface,
                        radius: BistreRadius.card,
                        border: theme.reducedEffects
                            ? theme.borderControl
                            : theme.borderHairline,
                        child: bistreColumn([
                          _buildHeader(ctx, theme, l10n, runs.length),
                          if (_open)
                            FolioFadeSlide(
                              beginOffset: const Offset(0, -0.06),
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
        hovered
            ? theme.hoverTint
            : theme.reducedEffects
            ? theme.bgSurface
            : theme.bgSurface.withValues(alpha: theme.isDark ? 0.38 : 0.45),
        radius: _open
            ? const BorderRadius.vertical(top: Radius.circular(9))
            : BistreRadius.card,
        padding: BistreSpacing.xy(14, 10),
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
    final statusLabel = l10n.t(subagentStatusKey(run.status));
    final metrics = l10n.joinMeta([
      formatSubagentElapsed(run, widget.controller.now()),
      formatMicrosUsd(
        run.costMicros,
        showSubCent: true,
        isolateLtr: l10n.textDirection == TextDirection.rtl,
      ),
    ]);
    final summary = l10n.joinMeta([statusLabel, metrics]);
    void inspect() => SubagentOverlayCoordinator.openDrawer(context, run);

    return BistreSpacing.xy(14, 10).pad(
      bistreColumn([
        bistreWrap(
          [
            BistreInteractive(
              semanticsLabel: '$profile · $summary',
              focusBorderRadius: 6,
              onTap: inspect,
              builder: (_, hovered, _) => bistrePanel(
                hovered ? theme.hoverTint : const Color(0x00000000),
                radius: BistreRadius.tiny,
                padding: BistreSpacing.xy(4, 3),
                child: bistreWrap(
                  [
                    bistreRow([
                      if (run.isActive)
                        Container(
                          width: 11,
                          height: 11,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: subagentStatusColor(
                              theme,
                              run.status,
                            ).withValues(alpha: 0.20),
                          ),
                          child: Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: subagentStatusColor(theme, run.status),
                            ),
                          ),
                        )
                      else
                        subagentStatusDot(
                          subagentStatusColor(theme, run.status),
                          7,
                        ),
                      InkText.label(profile, color: theme.inkPrimary),
                    ], spacing: 8),
                    InkText.caption(
                      statusLabel,
                      color: theme.inkSecondary,
                      singleLine: true,
                    ),
                    InkText.caption(
                      metrics,
                      color: theme.inkMuted,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                  ],
                  spacing: 10,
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
