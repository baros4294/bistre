import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';
import 'composer_attachments_tray.dart';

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

Widget _composerBanner(Color bg, Widget child) => bistreColumn([
  bistrePanel(
    bg,
    radius: const BorderRadius.vertical(top: Radius.circular(15)),
    padding: BistreSpacing.steb(BistreSpacing.s12, 8, 8, 8),
    child: child,
  ),
  const FolioDivider(),
]);

/// Queued steering & follow-up banner rendered above the composer input.
Widget buildComposerSteeringBanner(
  BuildContext context,
  FolioController controller,
  void Function(String steeringId) onEdit,
) {
  final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
  final items = controller.pendingSteering;
  return _composerBanner(
    t.bgSurface.withValues(alpha: 0.65),
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(
          start: BorderSide(color: t.statusWarn, width: 2.5),
        ),
      ),
      child: BistreSpacing.only(s: 10).pad(
        bistreColumn([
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
            ),
          ], spacing: 6).align(AlignmentDirectional.centerStart),
          for (final (i, item) in items.indexed) ...[
            if (i > 0) const FolioDivider(),
            _buildSteeringItemRow(t, l, controller, item, onEdit),
          ],
        ], spacing: 5),
      ),
    ),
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
            ),
          ], spacing: 5),
        ),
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
      bistreWrap(
        [
          for (final a in atts)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
              child: bistreRow([
                BistreIcon(
                  BistreUiIcon.paperclip,
                  size: 11,
                  color: t.inkSecondary,
                ),
                Flexible(
                  child: InkText.caption(
                    a.name,
                    color: t.inkSecondary,
                    singleLine: true,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ], spacing: 3),
            ),
          if (ctxCount > 0)
            InkText.caption(
              '@$ctxCount',
              key: ValueKey('steering_ctx_${item.id}'),
              color: t.inkSecondary,
              fontWeight: FontWeight.w500,
              singleLine: true,
              tabularFigures: true,
            ),
        ],
        spacing: 6,
        runSpacing: 4,
        center: true,
      ),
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

Widget _composerAccentRailBanner(
  BistreThemeData theme, {
  required Key bannerKey,
  required Key railKey,
  bool topRounded = true,
  required Widget child,
}) {
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  final bg = theme.reducedEffects
      ? theme.bgElevated
      : BistreHsv.blendOver(
          theme.accentBrass.withValues(alpha: theme.isDark ? 0.08 : 0.045),
          theme.bgElevated,
        );
  final content = DecoratedBox(
    key: bannerKey,
    decoration: BoxDecoration(
      color: bg,
      border: Border(bottom: BorderSide(color: hairline)),
    ),
    child: Stack(
      children: [
        PositionedDirectional(
          start: 0,
          top: 0,
          bottom: 0,
          width: 2.0,
          child: IgnorePointer(
            child: ColoredBox(key: railKey, color: theme.accentBrass),
          ),
        ),
        BistreSpacing.steb(BistreSpacing.s12, 6, 8, 6).pad(child),
      ],
    ),
  );
  return Padding(
    padding: EdgeInsetsDirectional.fromSTEB(1, topRounded ? 1 : 0, 1, 0),
    child: topRounded
        ? ClipRRect(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(15)),
            child: content,
          )
        : content,
  );
}

/// Editorial draft-recovery banner shown when a thread restores an unsent draft.
Widget buildComposerDraftRecoveryBanner(
  BuildContext context, {
  required VoidCallback onDiscard,
}) {
  final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
  return _composerAccentRailBanner(
    t,
    bannerKey: const Key('composer_draft_recovery_banner'),
    railKey: const Key('composer_draft_recovery_rail'),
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
  return _composerAccentRailBanner(
    t,
    bannerKey: const Key('composer_quote_banner'),
    railKey: const Key('composer_quote_rail'),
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
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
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
              fadeColor: theme.bgElevated,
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
      InkText.compact(
        ctrl.sideQuestion,
        color: theme.inkSecondary,
        fontWeight: FontWeight.w500,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      const SizedBox(height: BistreSpacing.s8),
      if (compact) liveAnswer else liveAnswer.flexible,
    ]);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated,
        border: theme.reducedEffects
            ? Border.all(color: theme.borderControl)
            : BorderDirectional(
                start: BorderSide(color: theme.accentBrass, width: 2.5),
                top: BorderSide(color: theme.borderHairline),
                bottom: BorderSide(color: theme.borderHairline),
              ),
      ),
      child:
          BistreSpacing.steb(
            BistreSpacing.s12,
            compact ? 4 : 8,
            6,
            compact ? 4 : 10,
          ).pad(
            compact
                ? ScrollEdgeFade.singleChild(
                    fadeColor: theme.bgElevated,
                    child: content,
                  )
                : content,
          ),
    ).constrain(maxHeight: viewportCap);
  }
}

/// Builds the composer's staged attachment tray above the text field.
Widget buildComposerAttachments(BuildContext context, FolioController ctrl) =>
    ComposerAttachmentsTray(controller: ctrl);

/// Editorial removable attachment row shown inside [ComposerAttachmentsTray].
Widget buildComposerAttachmentChip(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  ComposerAttachment att,
) => buildComposerAttachmentRow(theme, l10n, ctrl, att);
