import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';

/// Tallest side answer above the composer before it scrolls, at 100% text.
const double kSideAnswerMaxHeight = 280;

/// What sits above the composer beside the chat: the side question (`/btw`)
/// with its answer. It is not a message of the chat.
class ComposerAsides extends StatelessWidget {
  const ComposerAsides({super.key, required this.controller});

  final FolioController controller;

  /// Whether there is anything to show.
  static bool shows(FolioController ctrl) => ctrl.sideQuestion.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final ctrl = controller;
    if (ctrl.sideQuestion.isEmpty) return const SizedBox.shrink();
    return _SideAnswerCard(ctrl: ctrl);
  }
}

Color _cardBg(BistreThemeData t) => t.bgElevated;

Widget _composerCalloutBanner(
  BistreThemeData theme, {
  required Key bannerKey,
  bool topRounded = false,
  EdgeInsetsGeometry padding = const EdgeInsetsDirectional.fromSTEB(
    BistreSpacing.s12,
    7,
    10,
    7,
  ),
  required Widget child,
}) {
  final fill = theme.reducedEffects
      ? theme.bgSurface
      : theme.bgSurface.withValues(alpha: theme.isDark ? 0.42 : 0.48);
  final band = ColoredBox(
    key: bannerKey,
    color: fill,
    child: bistreColumn([padding.pad(child), const FolioDivider()]),
  );
  if (!topRounded) return band;
  return ClipRRect(
    borderRadius: const BorderRadius.vertical(
      top: Radius.circular(BistreRadius.r14 - 1),
    ),
    child: band,
  );
}

/// Queued steering & follow-up banner rendered above the composer input.
Widget buildComposerSteeringBanner(
  BuildContext context,
  FolioController controller,
  void Function(String steeringId) onEdit,
) {
  final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
  final items = controller.pendingSteering;
  return _composerCalloutBanner(
    t,
    bannerKey: const Key('composer_steering_banner'),
    padding: BistreSpacing.steb(BistreSpacing.s12, 8, 8, 8),
    child: bistreColumn([
      bistreRow([
        BistreStatusMark(
          shape: BistreStatusShape.dot,
          color: t.statusWarn,
          size: 8,
        ),
        InkText.caption(
          l.t(L10nKey.composerSteerQueued, {'count': items.length}),
          color: t.statusWarn,
          fontWeight: FontWeight.w600,
          singleLine: true,
          tabularFigures: true,
        ).flexible,
      ], spacing: 6).align(AlignmentDirectional.centerStart),
      for (final (i, item) in items.indexed) ...[
        if (i > 0) const FolioDivider(),
        _buildSteeringItemRow(t, l, controller, item, onEdit),
      ],
    ], spacing: 5),
  );
}

Widget _buildSteeringItemRow(
  BistreThemeData t,
  BistreLocalizationController l,
  FolioController controller,
  EngineSteeringMessage item,
  void Function(String steeringId) onEdit,
) {
  final atts = item.attachments;
  final ctxCount = item.contextAttachmentCount;
  return bistreColumn([
    bistreRow(
      [
        KeyedSubtree(
          key: ValueKey('steering_lane_${item.id}'),
          child: bistreRow([
            BistreStatusMark(
              shape: item.isSteerLane
                  ? BistreStatusShape.dot
                  : BistreStatusShape.ring,
              color: item.isSteerLane ? t.statusWarn : t.inkMuted,
              size: 7,
            ),
            InkText.caption(
              l.t(
                item.isSteerLane
                    ? L10nKey.composerSteerLaneSteer
                    : L10nKey.composerSteerLaneFollowUp,
              ),
              color: item.isSteerLane ? t.statusWarn : t.inkSecondary,
              fontWeight: FontWeight.w500,
              singleLine: true,
            ).flexible,
          ], spacing: 5),
        ).flexible,
        if (item.content.isNotEmpty)
          InkText.caption(
            item.content,
            color: t.inkPrimary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ).exp,
      ],
      spacing: 8,
      max: true,
      crossAxisAlignment: CrossAxisAlignment.start,
    ),
    if (atts.isNotEmpty || ctxCount > 0)
      bistreVerticalList([
        for (final a in atts)
          bistreRow([
            BistreIcon(BistreUiIcon.paperclip, size: 11, color: t.inkSecondary),
            Flexible(
              child: InkText.caption(
                a.name,
                color: t.inkSecondary,
                singleLine: true,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ], spacing: 4),
        if (ctxCount > 0)
          InkText.caption(
            '@$ctxCount',
            key: ValueKey('steering_ctx_${item.id}'),
            color: t.inkSecondary,
            fontWeight: FontWeight.w500,
            singleLine: true,
            tabularFigures: true,
          ),
      ], key: ValueKey<String>('steering_attachments_${item.id}')),
    bistreWrap(
      [
        EngravedButton(
          key: ValueKey('steering_edit_${item.id}'),
          label: l.t(L10nKey.chatActionEdit),
          compact: true,
          borderless: true,
          onPressed: () => onEdit(item.id),
        ),
        if (!item.isSteerLane)
          EngravedButton(
            key: ValueKey('steering_promote_${item.id}'),
            label: l.t(L10nKey.composerSteerNextAction),
            compact: true,
            borderless: true,
            onPressed: () => unawaited(
              controller.sessionOpsController.promoteQueuedSteering(item),
            ),
          ),
        bistreCloseButton(
          l.t(L10nKey.shellRemove),
          () => unawaited(
            controller.sessionOpsController.removeSteeringMessage(item.id),
          ),
          size: 12,
          dimension: 22,
        ),
      ],
      spacing: 4,
      alignment: WrapAlignment.end,
      center: true,
    ),
  ], spacing: 4);
}

/// Draft-recovery banner shown when a thread restores an unsent draft.
Widget buildComposerDraftRecoveryBanner(
  BuildContext context, {
  required VoidCallback onDiscard,
}) {
  final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
  return _composerCalloutBanner(
    t,
    bannerKey: const Key('composer_draft_recovery_banner'),
    topRounded: true,
    child: bistreRow(
      [
        const BistreIcon.accent(BistreUiIcon.edit, size: 13),
        InkText.caption(
          l.t(L10nKey.composerDraftResumed),
          color: t.inkPrimary,
          fontWeight: FontWeight.w500,
          singleLine: true,
        ).exp,
        EngravedButton(
          key: const Key('composer_draft_discard'),
          label: l.t(L10nKey.composerDraftDiscard),
          compact: true,
          borderless: true,
          quiet: true,
          onPressed: onDiscard,
        ),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    ),
  );
}

Widget buildComposerQuoteBanner(
  BuildContext context, {
  required String quote,
  required VoidCallback onClear,
  bool topRounded = true,
}) {
  final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
  final preview = quote.replaceAll(RegExp(r'\s+'), ' ').trim();
  return _composerCalloutBanner(
    t,
    bannerKey: const Key('composer_quote_banner'),
    topRounded: topRounded,
    child: bistreRow(
      [
        const BistreIcon.accent(BistreUiIcon.reply, size: 13),
        InkText.caption(
          l.t(L10nKey.chatReplyingTo, {'excerpt': preview}),
          color: t.inkSecondary,
          singleLine: true,
        ).exp,
        bistreCloseButton(l.t(L10nKey.chatReplyClear), onClear, dimension: 24),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    ),
  );
}

Widget _sideAnswerHeaderRow(
  BistreLocalizationController l10n,
  FolioController ctrl,
  String? answer,
) => BistrePanelHeader(
  title: l10n.t(L10nKey.composerSideTitle),
  role: InkTextRole.titleMedium,
  leading: const BistreIcon.accent(BistreUiIcon.chat, size: 15),
  badge: answer == null
      ? null
      : BistreIconButton(
          icon: BistreUiIcon.copy,
          size: 13,
          dimension: 28,
          semanticsLabel: l10n.t(L10nKey.chatActionCopy),
          onPressed: () => unawaited(ctrl.copyText(answer)),
        ),
  trailing: bistreCloseButton(
    l10n.t(L10nKey.shellDismiss),
    ctrl.messageMutationController.dismissSideQuestion,
  ),
);

class _SideAnswerCard extends StatelessWidget {
  const _SideAnswerCard({required this.ctrl});

  final FolioController ctrl;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final answer = ctrl.sideAnswer;
    final avail = math.max(
      0.0,
      MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom -
          MediaQuery.paddingOf(context).vertical,
    );
    final scaler = MediaQuery.textScalerOf(context);
    final scale = scaler.scale(1.0);
    final viewportCap = math.min(
      scale > 1.0 ? 480.0 : 420.0,
      avail * math.min(0.62, 0.38 + math.max(0.0, scale - 1.0) * 0.24),
    );
    final compact = viewportCap < 96.0;
    final surfaceBg = _cardBg(theme);
    final answerView = answer == null
        ? InkText.compact(
            l10n.t(L10nKey.composerSideAnswering),
            color: theme.inkMuted,
          )
        : MarkdownFolioView(
            markdown: answer,
            onCopyCode: ctrl.copyCode,
            onOpenLink: ctrl.openLink,
            renderMath: ctrl.uiPrefs.renderMathFormulas,
          );
    final liveAnswer = Semantics(
      liveRegion: true,
      child: compact || answer == null
          ? answerView
          : ScrollEdgeFade.singleChild(
              fadeColor: surfaceBg,
              child: answerView,
            ).constrain(
              maxHeight: math.min(
                scaler.scale(kSideAnswerMaxHeight),
                viewportCap,
              ),
            ),
    );
    final content = bistreColumn([
      _sideAnswerHeaderRow(l10n, ctrl, answer),
      BistreSpacing.only(b: BistreSpacing.s8).pad(
        InkText.compact(
          ctrl.sideQuestion,
          color: theme.inkPrimary,
          fontWeight: FontWeight.w500,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      const FolioDivider(),
      const SizedBox(height: BistreSpacing.s8),
      if (compact) liveAnswer else liveAnswer.flexible,
    ]);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        folioLiftedFrame(
          theme,
          rimInset: 16,
          child:
              BistreSpacing.steb(
                BistreSpacing.s12,
                compact ? 6 : 12,
                8,
                compact ? 4 : 10,
              ).pad(
                compact
                    ? ScrollEdgeFade.singleChild(
                        fadeColor: surfaceBg,
                        child: content,
                      )
                    : content,
              ),
        ),
        PositionedDirectional(
          top: -5,
          start: 16,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.reducedEffects ? theme.accentWax : null,
                gradient: theme.reducedEffects
                    ? null
                    : satinBronzeGradient(theme),
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(3),
                  bottom: Radius.circular(4),
                ),
                border: Border.all(
                  color: theme.reducedEffects
                      ? theme.borderControl
                      : (theme.isDark
                            ? const Color(0xFFE6BC80)
                            : const Color(0xFF5A3110)),
                  width: 0.8,
                ),
                boxShadow: satinBronzeShadows(theme),
              ),
              child: const SizedBox(width: 14, height: 18),
            ),
          ),
        ),
      ],
    ).constrain(maxHeight: viewportCap);
  }
}
