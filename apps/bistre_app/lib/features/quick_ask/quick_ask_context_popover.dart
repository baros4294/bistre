import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/composer/composer_notice.dart';
import '../chat/composer/folio_composer_parts.dart' show ComposerBackoffNotice;
import '../shell/controller/folio_controller.dart';

/// Anchored popover for the Quick Ask header context pill (`Act | Plan`, Project, Recent).
class QuickAskContextPopover extends StatelessWidget {
  const QuickAskContextPopover({
    super.key,
    required this.controller,
    required this.link,
    required this.onDismiss,
    required this.selectedProjectId,
    required this.onSelectProject,
    required this.onSelectThread,
    this.anchorKey,
  });

  final FolioController controller;
  final LayerLink link;
  final GlobalKey? anchorKey;
  final VoidCallback onDismiss;
  final String? selectedProjectId;
  final ValueChanged<String?> onSelectProject;
  final ValueChanged<String> onSelectThread;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    final usableH =
        (MediaQuery.sizeOf(context).height -
                MediaQuery.viewInsetsOf(context).bottom -
                MediaQuery.paddingOf(context).top -
                72)
            .clamp(160.0, 400.0);
    return BistreAnchoredPopover(
      anchorContext: anchorKey?.currentContext ?? context,
      link: link,
      onDismiss: onDismiss,
      preferredWidth: 236,
      preferredMaxHeight: usableH,
      preferBelow: true,
      reduceMotionOverride: controller.reduceMotionOverride,
      child: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => _buildBody(t, l),
      ),
    );
  }

  Widget _buildBody(BistreThemeData t, BistreLocalizationController l) {
    final activeMode = controller.activeThread?.mode == 'plan' ? 'plan' : 'act';
    final recent =
        (List<EngineThread>.of(controller.threads)
              ..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs)))
            .take(5)
            .toList(growable: false);
    final activeId = controller.activeThread?.id;
    return ScrollEdgeFade(
      child: SingleChildScrollView(
        padding: BistreSpacing.sym(10),
        child: bistreColumn([
          bistrePanel(
            t.bgSurface,
            radius: BistreRadius.control,
            border: t.borderHairline,
            padding: BistreSpacing.sym(2),
            child: Row(
              children: [
                for (final (m, k) in const [
                  ('act', L10nKey.modeAct),
                  ('plan', L10nKey.modePlan),
                ])
                  _modeBtn(t, l.t(k), m, activeMode == m).exp,
              ],
            ),
          ),
          _section(t, l.t(L10nKey.chatInspectorProject), [
            for (final p in controller.projects)
              _row(
                t,
                ValueKey('quick_ask_project_${p.id}'),
                p.name,
                selectedProjectId == p.id,
                true,
                () => onSelectProject(p.id),
              ),
            _row(
              t,
              const ValueKey('quick_ask_project_loose'),
              l.t(L10nKey.quickAskContextLoose),
              selectedProjectId == null,
              true,
              () => onSelectProject(null),
            ),
          ]),
          if (recent.isNotEmpty) ...[
            const FolioDivider(),
            _section(t, l.t(L10nKey.chatModelSectionRecent), [
              for (final th in recent)
                _row(
                  t,
                  ValueKey('quick_ask_recent_${th.id}'),
                  th.title.trim().isNotEmpty ? th.title.trim() : '...',
                  th.id == activeId,
                  false,
                  () {
                    onDismiss();
                    onSelectThread(th.id);
                  },
                ),
            ]),
          ],
        ], spacing: 10),
      ),
    );
  }

  Widget _section(BistreThemeData t, String heading, List<Widget> rows) =>
      bistreColumn([
        BistreSpacing.xy(6, 2).pad(
          InkText.caption(
            heading,
            color: t.inkMuted,
            fontWeight: FontWeight.w500,
            singleLine: true,
          ),
        ),
        ...rows,
      ], spacing: 2);

  Widget _modeBtn(BistreThemeData t, String label, String mode, bool sel) =>
      BistreInteractive(
        key: ValueKey('quick_ask_mode_$mode'),
        onTap: () => unawaited(controller.setActiveThreadMode(mode)),
        semanticsLabel: label,
        selected: sel,
        builder: (_, hov, foc) => bistrePanel(
          sel ? t.accentWax : (hov ? t.hoverTint : null),
          radius: BistreRadius.control,
          border: foc ? t.accentBrass : null,
          padding: BistreSpacing.xy(8, 5),
          child: InkText.caption(
            label,
            color: sel ? t.onAccentWax : t.inkSecondary,
            fontWeight: sel ? FontWeight.w600 : FontWeight.w500,
            singleLine: true,
            textAlign: TextAlign.center,
          ),
        ),
      );

  Widget _row(
    BistreThemeData t,
    Key k,
    String label,
    bool sel,
    bool accent,
    VoidCallback onTap,
  ) => BistreInteractive(
    key: k,
    onTap: onTap,
    semanticsLabel: label,
    selected: sel,
    builder: (_, hov, foc) => bistrePanel(
      hov
          ? t.hoverTint
          : sel
          ? (accent ? t.accentBrass : t.bgSurface).withValues(
              alpha: accent ? 0.12 : 0.7,
            )
          : null,
      radius: BistreRadius.control,
      border: foc ? t.accentBrass : null,
      padding: BistreSpacing.xy(8, 6),
      child: Row(
        spacing: 6,
        children: [
          InkText.caption(
            label,
            color: sel
                ? (accent ? t.accentBrass : t.inkPrimary)
                : (accent ? t.inkPrimary : t.inkSecondary),
            fontWeight: sel
                ? FontWeight.w600
                : (accent ? FontWeight.w500 : FontWeight.w400),
            singleLine: true,
          ).exp,
          if (sel && accent) BistreUiIcon.check.glyph(14, t.accentBrass),
        ],
      ),
    ),
  );
}

Widget quickAskIconButton(
  BistreUiIcon icon,
  String label,
  VoidCallback? onPressed, {
  bool active = false,
  Color? color,
}) => BistreIconButton(
  icon: icon,
  dimension: 30,
  size: 15,
  active: active,
  selected: active,
  color: color,
  semanticsLabel: label,
  onPressed: onPressed,
);

Widget buildQuickAskHeaderPill({
  Key? buttonKey,
  required GlobalKey targetKey,
  required FolioOverlayController overlayController,
  required LayerLink link,
  required BistreThemeData theme,
  required String label,
  required WidgetBuilder overlayBuilder,
  bool accented = false,
}) => anchoredPopoverTrigger(
  targetKey: targetKey,
  controller: overlayController,
  link: link,
  overlayBuilder: overlayBuilder,
  builder: (_, open) => BistreInteractive(
    key: buttonKey,
    onTap: overlayController.toggle,
    semanticsLabel: label,
    expanded: open,
    builder: (_, hov, foc) => bistrePanel(
      hov ? theme.hoverTint : theme.bgCanvas.withValues(alpha: 0.6),
      radius: BistreRadius.control,
      border: foc
          ? theme.accentBrass
          : accented
          ? theme.accentBrass.withValues(alpha: 0.5)
          : theme.borderControl,
      padding: BistreSpacing.xy(8, 5),
      child: bistreRow([
        InkText.caption(
          label,
          color: accented ? theme.accentBrass : theme.inkPrimary,
          fontWeight: FontWeight.w500,
          singleLine: true,
        ).flexible,
        BistreUiIcon.chevronDown.glyph(
          13,
          accented ? theme.accentBrass : theme.inkMuted,
        ),
      ], spacing: 4),
    ),
  ),
);

Widget buildQuickAskQueuedStrip(
  BistreThemeData t,
  BistreLocalizationController l,
  FolioController ctrl,
) => SingleChildScrollView(
  scrollDirection: Axis.horizontal,
  child: Row(
    spacing: 6,
    children: [
      for (final item in ctrl.pendingSteering)
        bistrePanel(
          t.bgCanvas.withValues(alpha: 0.7),
          radius: BistreRadius.control,
          border: t.borderHairline,
          padding: BistreSpacing.steb(8, 3, 4, 3),
          child: bistreRow([
            bistreDot(t.accentBrass, 6),
            InkText.caption(
              l.t(L10nKey.quickAskQueuedItem, {'text': item.content}),
              color: t.inkSecondary,
              singleLine: true,
            ).constrain(maxWidth: 260),
            bistreCloseButton(
              l.t(L10nKey.shellRemove),
              () => unawaited(ctrl.removeSteeringMessage(item.id)),
              size: 10,
              dimension: 18,
            ),
          ], spacing: 5),
        ),
    ],
  ),
);

Widget buildQuickAskHeader({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required Widget modelPill,
  required Widget contextPill,
  required bool pinned,
  required VoidCallback onNewChat,
  required VoidCallback onTogglePin,
  required VoidCallback onSendToMain,
  required VoidCallback onOpenInMain,
}) => Container(
  height: 44,
  padding: BistreSpacing.xy(10, 0),
  decoration: BoxDecoration(
    color: theme.bgSurface,
    border: Border(bottom: BorderSide(color: theme.borderHairline)),
  ),
  child: Row(
    children: [
      bistreRow([modelPill.flexible, contextPill.flexible], spacing: 6).exp,
      const SizedBox(width: 6),
      quickAskIconButton(
        BistreUiIcon.newChat,
        l10n.t(L10nKey.sidebarNewFolio),
        onNewChat,
      ),
      quickAskIconButton(
        pinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
        l10n.t(pinned ? L10nKey.quickAskUnpin : L10nKey.quickAskPin),
        onTogglePin,
        active: pinned,
      ),
      quickAskIconButton(
        BistreUiIcon.reply,
        l10n.t(L10nKey.quickAskSendToMain),
        onSendToMain,
      ),
      quickAskIconButton(
        BistreUiIcon.exportIcon,
        l10n.t(L10nKey.quickAskOpenInMain),
        onOpenInMain,
      ),
    ],
  ),
);

Widget buildQuickAskToastBanner(
  BistreThemeData t,
  BistreLocalizationController l,
  FolioController ctrl,
) => ListenableBuilder(
  listenable: ctrl.toast,
  builder: (_, _) => ctrl.toast.value == null
      ? const SizedBox.shrink()
      : Container(
          padding: BistreSpacing.xy(12, 6),
          color: t.bgSurface,
          child: InkText.caption(
            l.t(ctrl.toast.value!.key),
            color: t.inkSecondary,
          ),
        ),
);

Widget buildQuickAskNotices(FolioController ctrl, VoidCallback onOpenMain) {
  final banners = [
    if (ctrl.backoffRetryAt != null)
      ComposerBackoffNotice(
        retryAt: ctrl.backoffRetryAt!,
        attempt: ctrl.backoffAttempt,
        reasonDetail: ctrl.retryReasonDetail,
        onRetryNow: () => unawaited(ctrl.retryNow()),
      ),
    if (ComposerNotice.shows(ctrl))
      ComposerNotice(controller: ctrl, onOpenMainWindow: onOpenMain),
  ];
  return banners.isEmpty
      ? const SizedBox.shrink()
      : SingleChildScrollView(
          child: BistreSpacing.steb(
            10,
            4,
            10,
            6,
          ).pad(bistreColumn(banners, spacing: 6)),
        ).constrain(maxHeight: 132);
}
