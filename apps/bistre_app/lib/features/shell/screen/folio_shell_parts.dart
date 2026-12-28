import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/sidebar_drawer_host.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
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
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final tightPhone =
        isPhoneWidth(context) &&
        (ViewportLayoutScope.isTightPhoneOf(context) ||
            textScaleOf(context) >= 1.5);
    return AdaptiveTapTarget(
      child: HoverHint(
        message: onPressed != null ? semanticsLabel : '',
        child: BistreInteractive(
          focusNode: focusNode,
          semanticsLabel: semanticsLabel,
          expanded: expanded,
          enabled: onPressed != null,
          cursor: onPressed != null ? cursor : MouseCursor.defer,
          focusBorderRadius: BistreRadius.r6,
          onTap: onPressed,
          builder: (_, hovered, _) => EaseDecoration(
            decoration: bistreBox(
              color: hovered && onPressed != null ? theme.hoverTint : null,
              radius: BistreRadius.chip,
            ),
            child: BistreSpacing.xy(tightPhone ? 4 : 8, tightPhone ? 3 : 4).pad(
              Align(
                alignment: AlignmentDirectional.centerStart,
                widthFactor: 1,
                heightFactor: 1,
                child: child,
              ).constrain(minHeight: tightPhone ? 24 : 26),
            ),
          ),
        ),
      ),
    );
  }
}

/// Action descriptor for a non-urgent OTA update deferred out of the top banner.
typedef DeferredOtaAction = ({
  BistreUiIcon icon,
  String label,
  VoidCallback? onPressed,
});

/// Whether non-urgent OTA notices should defer out of the top banner strip.
bool shouldDeferNonUrgentOtaBanner(BuildContext context) =>
    (ViewportLayoutScope.keyboardOpenOf(context) && isCompactHeight(context)) ||
    (isCompactViewport(context) &&
        textScaleOf(context) >= kHeaderStackTextScale);

/// Returns the deferred non-urgent OTA update action when hidden from the top banner.
DeferredOtaAction? deferredOtaBannerAction(
  BuildContext context,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  if (ctrl.safeMode ||
      ctrl.pendingCrashReport != null ||
      !shouldDeferNonUrgentOtaBanner(context) ||
      !ctrl.showUpdateBanner) {
    return null;
  }
  final progress = ctrl.updateDownloadProgress.value;
  final isStaging =
      ctrl.stagingUpdate ||
      (progress != null && (progress.isDownloading || progress.isVerifying));
  if (ctrl.installingUpdate || isStaging) return null;
  final pending = ctrl.pendingUpdateVersion;
  if (pending != null) {
    return (
      icon: BistreUiIcon.check,
      label: l10n.t(L10nKey.settingsOtaInstall),
      onPressed: ctrl.hasAnyActiveRun
          ? null
          : () => unawaited(ctrl.otaStorageController.installUpdate()),
    );
  }
  final check = ctrl.updateCheck;
  if (check != null && check.updateAvailable) {
    return (
      icon: BistreUiIcon.download,
      label: l10n.t(L10nKey.settingsUpdatesAvailable, {
        'version': check.latestVersion,
      }),
      onPressed: () =>
          unawaited(ctrl.otaStorageController.stageAvailableUpdate()),
    );
  }
  return null;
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
    final deferNonUrgent = shouldDeferNonUrgentOtaBanner(context);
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
      onAction = () => unawaited(ctrl.otaStorageController.installUpdate());
    } else if (check != null && check.updateAvailable) {
      message = l10n.t(L10nKey.settingsUpdatesAvailable, {
        'version': check.latestVersion,
      });
      actionLabel = l10n.t(L10nKey.settingsUpdatesStage);
      onAction = () =>
          unawaited(ctrl.otaStorageController.stageAvailableUpdate());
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
          : () => ctrl.otaStorageController.dismissUpdateBanner(),
      progress: barProgress,
      topGap: 6.0,
      bottomGap: 10.0,
      reduceMotionOverride: ctrl.settings.reduceMotionOverride,
    );
  },
);

/// Formats OTA update download/verify progress for banners and settings.
String updateProgressLabel(
  BistreLocalizationController l10n,
  UpdateDownloadProgress s,
) {
  final rtl = l10n.textDirection == TextDirection.rtl;
  final version = rtl ? l10n.isolateLtr(s.version) : s.version;
  final dl = l10n.fileSize(s.downloadedBytes);
  if (s.isVerifying) {
    return l10n.t(L10nKey.settingsOtaVerifying, {'version': version});
  }
  if (s.totalBytes > 0) {
    final pct = '${((s.downloadedBytes * 100) ~/ s.totalBytes).clamp(0, 100)}';
    final raw = l10n.t(L10nKey.settingsOtaDownloadingProgress, {
      'version': version,
      'percent': pct,
      'downloaded': dl,
      'total': l10n.fileSize(s.totalBytes),
    });
    return isolateRtlPercent(l10n, raw, pct);
  }
  return l10n.t(L10nKey.settingsOtaDownloadingBytes, {
    'version': version,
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
    final assistantName = _resolveAssistantCue(context, compact, thread);
    return bistreRow(
      [
        InlineTitleEditor(
          // One editor per chat (and per Settings visit): switching ends
          // an edit without saving it into the next chat.
          key: ValueKey('${thread?.id}|${controller.settingsOpen}'),
          title: title,
          placeholder: l10n.t(L10nKey.threadRenamePlaceholder),
          onRename: (next) {
            if (thread != null) {
              unawaited(
                controller.threadController.renameThread(thread.id, next),
              );
            }
          },
          displayBuilder: (context, startEditing, focusNode) => HeaderPressable(
            focusNode: focusNode,
            semanticsLabel: l10n.t(L10nKey.threadRenamePlaceholder),
            cursor: SystemMouseCursors.text,
            onPressed: thread != null ? startEditing : null,
            child: FolioSwitchTransition(
              transitionKey: thread?.id ?? '__empty__',
              beginOffset: const Offset(0, 0.08),
              beginOpacity: 0.25,
              duration: BistreMotion.micro,
              reduceMotionOverride: controller.reduceMotionOverride,
              child: OwnDirection(
                text: title,
                child: InkText(
                  thread?.title ?? l10n.t(L10nKey.shellThreadDefaultTitle),
                  role: InkTextRole.titleMedium,
                  singleLine: true,
                  softWrap: false,
                  textAlign:
                      titleDir != null && titleDir != Directionality.of(context)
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
            dimension: 34,
            color: controller.sessionOpsController.isGeneratingTitle(thread.id)
                ? theme.accentBrass
                : theme.inkMuted,
            semanticsLabel: l10n.t(L10nKey.threadRegenerateTitle),
            onPressed:
                controller.isStreaming ||
                    controller.sessionOpsController.isGeneratingTitle(thread.id)
                ? null
                : () => unawaited(
                    controller.threadController.regenerateThreadTitle(
                      thread.id,
                    ),
                  ),
          ),
        if (!compact && thread != null && (thread.isPinned || hasMessages))
          BistreIconButton(
            icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            morphIcon: true,
            size: 15,
            dimension: 34,
            color: thread.isPinned ? theme.accentBrass : theme.inkMuted,
            semanticsLabel: thread.isPinned
                ? l10n.t(L10nKey.threadUnpin)
                : l10n.t(L10nKey.threadPin),
            onPressed: () => unawaited(
              controller.threadController.togglePinThread(thread.id),
            ),
          ),
        if (assistantName != null) _buildAssistantCue(theme, assistantName),
      ],
      spacing: 2,
      max: true,
    );
  }

  String? _resolveAssistantCue(
    BuildContext context,
    bool compact,
    EngineThread? thread,
  ) {
    if (compact ||
        thread == null ||
        textScaleOf(context) >= kHeaderStackTextScale ||
        MediaQuery.sizeOf(context).width < BistreBreakpoints.inspectorDock) {
      return null;
    }
    final assistant = controller.activeAssistant;
    if (assistant == null || assistant.id == 'default_assistant') return null;
    final name = assistant.name.trim();
    return name.isEmpty ? null : name;
  }

  Widget _buildAssistantCue(BistreThemeData theme, String name) => Flexible(
    flex: 0,
    child: BistreSpacing.only(s: 6).pad(
      bistreRow([
        ColoredBox(
          color: theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline,
          child: const SizedBox(width: 1, height: 14),
        ),
        const SizedBox(width: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 168),
          child: OwnDirection(
            text: name,
            child: InkText.caption(
              name,
              key: const ValueKey<String>('shell.header_assistant_cue'),
              color: theme.inkMuted,
              singleLine: true,
              softWrap: false,
            ),
          ),
        ),
      ]),
    ),
  );
}

/// Interactive header model subtitle with a non-wrapping inline trailing chevron.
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
    return bistreRow([
      InkText.caption(
        label,
        color: theme.inkSecondary,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      ).flexible,
      BistreUiIcon.chevronDown.glyph(11, theme.inkMuted),
    ], spacing: 4);
  }
}

enum _ChatColumnSlot { feed, helper, composer }

class _ShellChatColumnDelegate extends MultiChildLayoutDelegate {
  _ShellChatColumnDelegate({
    required this.centerEmpty,
    required this.textScale,
  });

  final bool centerEmpty;
  final double textScale;

  @override
  void performLayout(Size size) {
    var composerHeight = 0.0;
    if (hasChild(_ChatColumnSlot.composer)) {
      composerHeight = layoutChild(
        _ChatColumnSlot.composer,
        BoxConstraints(
          minWidth: size.width,
          maxWidth: size.width,
          maxHeight: size.height,
        ),
      ).height;
    }
    var helperHeight = 0.0;
    if (hasChild(_ChatColumnSlot.helper)) {
      helperHeight = layoutChild(
        _ChatColumnSlot.helper,
        BoxConstraints(minWidth: size.width, maxWidth: size.width),
      ).height;
    }
    final remaining = (size.height - composerHeight - helperHeight).clamp(
      0.0,
      size.height,
    );
    final minCenteredFeed = 420.0 * textScale;
    final feedHeight = centerEmpty
        ? math.min(remaining, math.max(remaining * 0.68, minCenteredFeed))
        : remaining;
    if (hasChild(_ChatColumnSlot.feed)) {
      layoutChild(
        _ChatColumnSlot.feed,
        BoxConstraints.tight(Size(size.width, feedHeight)),
      );
      positionChild(_ChatColumnSlot.feed, Offset.zero);
    }
    if (hasChild(_ChatColumnSlot.helper)) {
      positionChild(_ChatColumnSlot.helper, Offset(0.0, feedHeight));
    }
    if (hasChild(_ChatColumnSlot.composer)) {
      positionChild(
        _ChatColumnSlot.composer,
        Offset(0.0, feedHeight + helperHeight),
      );
    }
  }

  @override
  bool shouldRelayout(covariant _ShellChatColumnDelegate oldDelegate) =>
      oldDelegate.centerEmpty != centerEmpty ||
      oldDelegate.textScale != textScale;
}

/// Primary feed + optional composer column inside the shell workspace.
Widget buildShellChatColumn({
  required bool centerEmpty,
  required bool hideComposer,
  required Widget feed,
  required Widget composer,
  double textScale = 1.0,
  FolioController? controller,
  Widget? helperStrip,
}) => SidebarDockSlideFollower(
  leadingFactor: 0.5,
  trailingFactor: 0.5,
  child: CustomMultiChildLayout(
    delegate: _ShellChatColumnDelegate(
      centerEmpty: centerEmpty,
      textScale: textScale,
    ),
    children: [
      LayoutId(id: _ChatColumnSlot.feed, child: feed),
      if (helperStrip != null)
        LayoutId(id: _ChatColumnSlot.helper, child: helperStrip)
      else if (controller case final ctrl?)
        LayoutId(
          id: _ChatColumnSlot.helper,
          child: ListenableBuilder(
            listenable: ctrl.stores.header,
            builder: (_, _) => ChatInlineHelperStrip(controller: ctrl),
          ),
        ),
      if (!hideComposer)
        LayoutId(
          id: _ChatColumnSlot.composer,
          child: SingleChildScrollView(reverse: true, child: composer),
        ),
    ],
  ),
);

/// Connectivity banner rendering offline and reconnecting states
/// with live VSYNC pulse, hairline activity sweep, tabular countdown, and manual reconnect.
class FolioConnectivityBanner extends StatefulWidget {
  const FolioConnectivityBanner({
    super.key,
    required this.phase,
    required this.onReconnect,
    this.retryAt,
    this.changedAt,
    this.attempt = 0,
    this.reduceMotionOverride = false,
  });

  final ConnectivityPhase phase;
  final VoidCallback onReconnect;
  final DateTime? retryAt, changedAt;
  final int attempt;
  final bool reduceMotionOverride;

  @override
  State<FolioConnectivityBanner> createState() =>
      _FolioConnectivityBannerState();
}

class _FolioConnectivityBannerState extends State<FolioConnectivityBanner> {
  Timer? _ticker;
  int _secondsLeft = 0;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant FolioConnectivityBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.phase != widget.phase ||
        oldWidget.retryAt != widget.retryAt) {
      _syncTicker();
    }
  }

  void _syncTicker() {
    _ticker?.cancel();
    _ticker = null;
    if (widget.phase != ConnectivityPhase.reconnecting ||
        widget.retryAt == null) {
      _secondsLeft = 0;
      return;
    }
    final ms = widget.retryAt!.difference(DateTime.now()).inMilliseconds;
    _secondsLeft = ms <= 0 ? 0 : (ms + 999) ~/ 1000;
    if (_secondsLeft <= 0) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _secondsLeft = _secondsLeft > 0 ? _secondsLeft - 1 : 0);
      if (_secondsLeft == 0) _ticker?.cancel();
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final visible = widget.phase != ConnectivityPhase.connected;
    final isReconnecting = widget.phase == ConnectivityPhase.reconnecting;
    final message = isReconnecting
        ? (_secondsLeft > 0
              ? l10n.t(
                  widget.attempt > 0
                      ? L10nKey.chatBackoffNoticeAttempt
                      : L10nKey.chatBackoffNotice,
                  {
                    'duration': l10n.formatDuration(_secondsLeft * 1000),
                    if (widget.attempt > 0) 'attempt': widget.attempt,
                  },
                )
              : l10n.t(L10nKey.chatFixReconnect))
        : l10n.resolveDiagnosticText('diag.daemon.disconnected');
    final stamp = widget.changedAt != null
        ? formatFolioTimestamp(context, widget.changedAt!)
        : null;
    return FolioTopBanner(
      visible: visible,
      icon: BistreUiIcon.refresh,
      accentColor: isReconnecting ? theme.statusWarn : theme.statusErr,
      livePulse: isReconnecting,
      message: message,
      timestamp: stamp,
      actionLabel: l10n.t(L10nKey.chatFixReconnect),
      actionPrimary: !isReconnecting,
      actionEnabled: !isReconnecting,
      onAction: widget.onReconnect,
      progress: isReconnecting ? -1.0 : null,
      bottomGap: 8.0,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
  }
}

/// Top shell banner stack: connectivity banner, safe-mode banner, crash report banner, and OTA update banner.
Widget buildFolioShellBanners(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final hasCrash = ctrl.pendingCrashReport != null;
  final inSafeMode = ctrl.safeMode;
  final connPhase = ctrl.connectivityPhase;
  final hasConnectivityBanner = connPhase != ConnectivityPhase.connected;
  return bistreColumn([
    FolioConnectivityBanner(
      key: const Key('shell.connectivity_banner'),
      phase: connPhase,
      retryAt: ctrl.session.reconnectRetryAt,
      changedAt: ctrl.session.connectivityChangedAt,
      attempt: ctrl.session.reconnectAttempt,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onReconnect: () =>
          unawaited(ctrl.engineEventController.reconnectEventStream()),
    ),
    FolioTopBanner(
      key: const Key('shell.safe_mode_banner'),
      visible: inSafeMode,
      icon: BistreUiIcon.shield,
      accentColor: theme.statusWarn,
      message: l10n.t(L10nKey.shellSafeModeBanner),
      actionLabel: l10n.t(L10nKey.shellSafeModeExit),
      actionPrimary: true,
      onAction: ctrl.lifecycleController.exitSafeMode,
      topGap: 6.0,
      bottomGap: 10.0,
      reduceMotionOverride: ctrl.reduceMotionOverride,
    ),
    FolioTopBanner(
      visible: hasCrash,
      icon: BistreUiIcon.info,
      accentColor: theme.statusErr,
      message: l10n.t(L10nKey.shellCrashBanner),
      actionLabel: l10n.t(L10nKey.shellCrashCopy),
      onAction: () => unawaited(ctrl.copyCrashReport()),
      dismissLabel: l10n.t(L10nKey.shellDismiss),
      onDismiss: ctrl.dismissCrashReport,
      topGap: 6.0,
      bottomGap: 10.0,
      reduceMotionOverride: ctrl.reduceMotionOverride,
    ),
    _buildUpdateTopBanner(
      l10n,
      ctrl,
      suppressed: hasCrash || inSafeMode || hasConnectivityBanner,
    ),
  ]);
}
