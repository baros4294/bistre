import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/sidebar_dock_motion.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../subagents/chat_inline_helper_strip.dart';
import '../chrome/inline_title_editor.dart';
import '../controller/folio_controller.dart';

export 'boot_failed_page.dart' show BootFailedPage;

/// Formats toast arguments, converting `durationMs` into a localized duration label.
Map<String, Object?> resolveToastArgs(
  Map<String, Object?>? raw,
  BistreLocalizationController l10n,
) {
  if (raw == null || raw.isEmpty) return const <String, Object?>{};
  final durationMs = raw['durationMs'];
  if (durationMs is! int) return raw;
  return <String, Object?>{
    ...raw,
    'duration': l10n.formatDuration(durationMs, subSecondDecimals: true),
  };
}

/// Compact header tab counter badge shown on narrow screens (`TopEditorialBar`,
/// Compact tab switcher badge shown when `> 1` tab is open or any
/// background chat is streaming.
class CompactTabBadge extends StatelessWidget {
  const CompactTabBadge({
    super.key,
    required this.count,
    required this.backgroundStreaming,
    required this.reduceMotionOverride,
    required this.semanticsLabel,
    required this.onPressed,
  });

  final int count;
  final bool backgroundStreaming, reduceMotionOverride;
  final String semanticsLabel;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final active = backgroundStreaming;
    final streamingLabel = BistreLocalizations.of(context)
        .t(L10nKey.shellTabsReplyingBackground);
    final label = active && !semanticsLabel.contains(streamingLabel)
        ? '$semanticsLabel · $streamingLabel'
        : semanticsLabel;
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: label,
        child: BistreInteractive(
          semanticsLabel: label,
          excludeSemantics: true,
          showDefaultFocusRing: false,
          onTap: onPressed,
          builder: (_, hovered, focused) => bistrePanel(
            active
                ? theme.accentBrass.withValues(alpha: 0.16)
                : (hovered ? theme.hoverTint : theme.bgSurface),
            radius: BistreRadius.chip,
            border: focused || active
                ? theme.accentBrass
                : theme.borderHairline,
            borderWidth: focused ? 1.8 : 1,
            child: BistreSpacing.sym(6).pad(
              Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                spacing: 4,
                children: [
                  if (active)
                    StreamingPulseDot(
                      color: theme.accentBrass,
                      size: 6,
                      reduceMotionOverride: reduceMotionOverride,
                    ),
                  InkText.label(
                    count.toString(),
                    color: active ? theme.accentBrass : theme.inkPrimary,
                  ),
                ],
              ),
            ),
          ).constrain(minWidth: 32, minHeight: 32),
        ),
      ),
    );
  }
}

/// A focusable, labelled header control (title rename, model picker): keyboard Enter/Space
/// activates it, and a 2 px focus ring appears only for keyboard focus.
class HeaderPressable extends StatelessWidget {
  const HeaderPressable({
    super.key,
    required this.child,
    required this.semanticsLabel,
    required this.onPressed,
    this.expanded,
    this.focusNode,
    this.cursor = SystemMouseCursors.click,
  });

  final Widget child;
  final String semanticsLabel;
  final VoidCallback? onPressed;
  final bool? expanded;
  final FocusNode? focusNode;
  final MouseCursor cursor;

  @override
  Widget build(BuildContext context) => HoverHint(
    message: onPressed != null ? semanticsLabel : '',
    child: BistreInteractive(
      focusNode: focusNode,
      semanticsLabel: semanticsLabel,
      expanded: expanded,
      enabled: onPressed != null,
      cursor: onPressed != null ? cursor : MouseCursor.defer,
      focusBorderRadius: BistreRadius.r6,
      onTap: onPressed,
      builder: (_, _, _) => Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1,
        heightFactor: 1,
        child: child,
      ).constrain(minHeight: 24),
    ),
  );
}

/// Top OTA banner covering all lifecycle phases: available, downloading (with live progress bar),
/// verifying, ready to install (one-click Install button), and installing.
Widget _buildUpdateTopBanner(
  BistreLocalizationController l10n,
  FolioController ctrl, {
  bool suppressed = false,
}) => ValueListenableBuilder(
  valueListenable: ctrl.updateDownloadProgress,
  builder: (context, progress, _) {
    final check = ctrl.updateCheck, pending = ctrl.pendingUpdateVersion;
    final isStaging =
        ctrl.stagingUpdate ||
        (progress != null && (progress.isDownloading || progress.isVerifying));
    final deferNonUrgent =
        MediaQuery.viewInsetsOf(context).bottom > 0 && isCompactHeight(context);
    final visible =
        !suppressed &&
        ctrl.showUpdateBanner &&
        (!deferNonUrgent || ctrl.installingUpdate || isStaging);
    String message = '';
    String? actionLabel;
    VoidCallback? onAction;
    bool actionEnabled = true;
    double? barProgress;
    BistreUiIcon icon = BistreUiIcon.download;
    if (ctrl.installingUpdate) {
      message = l10n.t(L10nKey.settingsOtaInstalling);
      barProgress = -1;
    } else if (isStaging) {
      final s =
          progress ??
          UpdateDownloadProgress(
            version: check?.latestVersion ?? '',
            downloadedBytes: 0,
            totalBytes: check?.downloadSizeBytes ?? 0,
            phase: 'downloading',
          );
      message = updateProgressLabel(l10n, s);
      barProgress = s.isVerifying ? -1 : (s.fraction ?? -1);
    } else if (pending != null) {
      icon = BistreUiIcon.check;
      message = l10n.t(L10nKey.settingsOtaStagedReady, {'version': pending});
      actionLabel = l10n.t(L10nKey.settingsOtaInstall);
      actionEnabled = !ctrl.hasAnyActiveRun;
      onAction = () => unawaited(ctrl.installUpdate());
    } else if (check != null && check.updateAvailable) {
      message = l10n.t(L10nKey.settingsUpdatesAvailable, {
        'version': check.latestVersion,
      });
      actionLabel = l10n.t(L10nKey.settingsUpdatesStage);
      onAction = () => unawaited(ctrl.stageAvailableUpdate());
    }
    return FolioTopBanner(
      visible: visible && message.isNotEmpty,
      icon: icon,
      message: message,
      actionLabel: actionLabel,
      onAction: onAction,
      actionEnabled: actionEnabled,
      actionPrimary: pending != null,
      dismissLabel: l10n.t(L10nKey.shellDismiss),
      onDismiss: ctrl.stagingUpdate || ctrl.installingUpdate
          ? null
          : ctrl.dismissUpdateBanner,
      progress: barProgress,
      reduceMotionOverride: ctrl.settings.reduceMotionOverride,
    );
  },
);

/// Formats OTA update download/verify progress for banners and settings.
String updateProgressLabel(
  BistreLocalizationController l10n,
  UpdateDownloadProgress s,
) {
  final dl = UpdateDownloadProgress.formatBytes(s.downloadedBytes);
  return s.isVerifying
      ? l10n.t(L10nKey.settingsOtaVerifying, {'version': s.version})
      : s.totalBytes > 0
      ? l10n.t(L10nKey.settingsOtaDownloadingProgress, {
          'version': s.version,
          'percent':
              '${((s.downloadedBytes * 100) ~/ s.totalBytes).clamp(0, 100)}',
          'downloaded': dl,
          'total': UpdateDownloadProgress.formatBytes(s.totalBytes),
        })
      : l10n.t(L10nKey.settingsOtaDownloadingBytes, {
          'version': s.version,
          'downloaded': dl,
        });
}

/// Editable chat title with inline Regenerate title and Pin controls in the top header.
class HeaderTitleRow extends StatelessWidget {
  const HeaderTitleRow({
    super.key,
    required this.active,
    required this.controller,
  });

  final EngineThread? active;
  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final thread = active;
    final title = thread?.title ?? '';
    final titleDir = contentDirection(title);
    final hasMessages = controller.visibleBranchNodes.isNotEmpty;
    final compact = isCompactViewport(context);
    return Row(
      spacing: 2,
      children: [
        InlineTitleEditor(
          // One editor per chat (and per Settings visit): switching ends
          // an edit without saving it into the next chat.
          key: ValueKey('${thread?.id}|${controller.settingsOpen}'),
          title: title,
          placeholder: l10n.t(L10nKey.threadRenamePlaceholder),
          onRename: (next) {
            if (thread != null) {
              unawaited(controller.renameThread(thread.id, next));
            }
          },
          displayBuilder: (context, startEditing, focusNode) =>
              TapTargetExpander(
                minSize: minTapTarget,
                child: HeaderPressable(
                  focusNode: focusNode,
                  semanticsLabel: l10n.t(L10nKey.threadRenamePlaceholder),
                  cursor: SystemMouseCursors.text,
                  onPressed: thread != null ? startEditing : null,
                  child: OwnDirection(
                    text: title,
                    child: InkText(
                      thread?.title ?? l10n.t(L10nKey.shellThreadDefaultTitle),
                      role: InkTextRole.titleMedium,
                      singleLine: true,
                      softWrap: false,
                      textAlign:
                          titleDir != null &&
                              titleDir != Directionality.of(context)
                          ? TextAlign.end
                          : TextAlign.start,
                    ),
                  ),
                ),
              ).flexible,
        ),
        if (!compact && thread != null && hasMessages)
          BistreIconButton(
            icon: BistreUiIcon.refresh,
            size: 14,
            color: controller.isGeneratingTitle(thread.id)
                ? theme.accentBrass
                : theme.inkMuted,
            semanticsLabel: l10n.t(L10nKey.threadRegenerateTitle),
            onPressed:
                controller.isStreaming ||
                    controller.isGeneratingTitle(thread.id)
                ? null
                : () => unawaited(controller.regenerateThreadTitle(thread.id)),
          ),
        if (!compact && thread != null && (thread.isPinned || hasMessages))
          BistreIconButton(
            icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            size: 15,
            color: thread.isPinned ? theme.accentBrass : theme.inkMuted,
            semanticsLabel: thread.isPinned
                ? l10n.t(L10nKey.threadUnpin)
                : l10n.t(L10nKey.threadPin),
            onPressed: () => unawaited(controller.togglePinThread(thread.id)),
          ),
      ],
    );
  }
}

/// Interactive header model subtitle with inline trailing chevron that stays attached on wrap.
class HeaderModelSubtitle extends StatelessWidget {
  const HeaderModelSubtitle({
    super.key,
    required this.label,
    required this.maxLines,
  });

  final String label;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Text.rich(
      TextSpan(
        text: label,
        style: BistreTypography.captionMeta(
          theme.inkSecondary,
          config: theme.typography,
        ),
        children: [
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: BistreSpacing.only(s: 4)
                .pad(BistreUiIcon.chevronDown.glyph(11, theme.inkMuted)),
          ),
        ],
      ),
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// Primary feed + optional composer column inside the shell workspace.
Widget buildShellChatColumn({
  required bool centerEmpty,
  required bool splitDocked,
  required bool hideComposer,
  required Widget feed,
  required Widget composer,
  FolioController? controller,
  Widget? helperStrip,
}) => SidebarDockSlideFollower(
  leadingFactor: splitDocked ? 0.75 : 0.5,
  trailingFactor: splitDocked ? 0.25 : 0.5,
  child: LayoutBuilder(
    builder: (context, constraints) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(flex: centerEmpty ? 2 : 1, child: feed),
        if (helperStrip != null)
          helperStrip
        else if (controller case final ctrl?)
          ListenableBuilder(
            listenable: ctrl.stores.header,
            builder: (_, _) => ChatInlineHelperStrip(controller: ctrl),
          ),
        if (!hideComposer)
          SingleChildScrollView(
            reverse: true,
            child: composer,
          ).constrain(maxHeight: constraints.maxHeight),
        if (centerEmpty) const Spacer(flex: 3),
      ],
    ),
  ),
);

/// Top shell banner stack: persistent safe-mode banner, crash report banner, and OTA update banner.
Widget buildFolioShellBanners(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final hasCrash = ctrl.pendingCrashReport != null;
  final inSafeMode = ctrl.safeMode;
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      FolioTopBanner(
        key: const Key('shell.safe_mode_banner'),
        visible: inSafeMode,
        icon: BistreUiIcon.shield,
        accentColor: theme.statusWarn,
        message: l10n.t(L10nKey.shellSafeModeBanner),
        actionLabel: l10n.t(L10nKey.shellSafeModeExit),
        actionPrimary: true,
        onAction: ctrl.exitSafeMode,
        reduceMotionOverride: ctrl.reduceMotionOverride,
      ),
      FolioTopBanner(
        visible: hasCrash,
        icon: BistreUiIcon.info,
        message: l10n.t(L10nKey.shellCrashBanner),
        actionLabel: l10n.t(L10nKey.shellCrashCopy),
        onAction: () => unawaited(ctrl.copyCrashReport()),
        dismissLabel: l10n.t(L10nKey.shellDismiss),
        onDismiss: ctrl.dismissCrashReport,
      ),
      _buildUpdateTopBanner(l10n, ctrl, suppressed: hasCrash || inSafeMode),
    ],
  );
}
