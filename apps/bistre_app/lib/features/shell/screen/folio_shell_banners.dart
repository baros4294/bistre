import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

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

/// Resolved OTA banner message, action, and progress bar state.
typedef _OtaBannerSpec = ({
  BistreUiIcon icon,
  String message,
  String? actionLabel,
  VoidCallback? onAction,
  bool actionEnabled,
  double? barProgress,
});

bool _isOtaStaging(FolioController ctrl, UpdateDownloadProgress? progress) =>
    ctrl.stagingUpdate ||
    (progress != null && (progress.isDownloading || progress.isVerifying));

_OtaBannerSpec? _resolveOtaBannerSpec(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UpdateDownloadProgress? progress, {
  bool includeActiveProgress = true,
}) {
  final check = ctrl.updateCheck, pending = ctrl.pendingUpdateVersion;
  if (includeActiveProgress && ctrl.installingUpdate) {
    return (
      icon: BistreUiIcon.download,
      message: l10n.t(L10nKey.settingsOtaInstalling),
      actionLabel: null,
      onAction: null,
      actionEnabled: true,
      barProgress: -1,
    );
  }
  if (includeActiveProgress && _isOtaStaging(ctrl, progress)) {
    final s =
        progress ??
        UpdateDownloadProgress(
          version: check?.latestVersion ?? '',
          downloadedBytes: 0,
          totalBytes: check?.downloadSizeBytes ?? 0,
          phase: 'downloading',
        );
    return (
      icon: BistreUiIcon.download,
      message: updateProgressLabel(l10n, s),
      actionLabel: null,
      onAction: null,
      actionEnabled: true,
      barProgress: s.isVerifying ? -1 : (s.fraction ?? -1),
    );
  }
  if (pending != null) {
    return (
      icon: BistreUiIcon.check,
      message: l10n.t(L10nKey.settingsOtaStagedReady, {'version': pending}),
      actionLabel: l10n.t(L10nKey.settingsOtaInstall),
      onAction: () => unawaited(ctrl.otaStorageController.installUpdate()),
      actionEnabled: !ctrl.hasAnyActiveRun,
      barProgress: null,
    );
  }
  if (check != null && check.updateAvailable) {
    return (
      icon: BistreUiIcon.download,
      message: l10n.t(L10nKey.settingsUpdatesAvailable, {
        'version': check.latestVersion,
      }),
      actionLabel: l10n.t(L10nKey.settingsUpdatesStage),
      onAction: () =>
          unawaited(ctrl.otaStorageController.stageAvailableUpdate()),
      actionEnabled: true,
      barProgress: null,
    );
  }
  return null;
}

/// Returns the deferred non-urgent OTA update action when hidden from the top banner.
DeferredOtaAction? deferredOtaBannerAction(
  BuildContext context,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final isOnboarding =
      !ctrl.hasConfiguredProvider && ctrl.visibleBranchNodes.isEmpty;
  if (isOnboarding ||
      ctrl.session.safeMode ||
      ctrl.session.pendingCrashReport != null ||
      !shouldDeferNonUrgentOtaBanner(context) ||
      !ctrl.showUpdateBanner ||
      ctrl.installingUpdate ||
      _isOtaStaging(ctrl, ctrl.updateDownloadProgress.value)) {
    return null;
  }
  final spec = _resolveOtaBannerSpec(
    l10n,
    ctrl,
    ctrl.updateDownloadProgress.value,
    includeActiveProgress: false,
  );
  if (spec == null) return null;
  return (
    icon: spec.icon,
    label: spec.icon == BistreUiIcon.check ? spec.actionLabel! : spec.message,
    onPressed: spec.actionEnabled ? spec.onAction : null,
  );
}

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

/// Detached floating rounded-rectangle OTA update pill centered horizontally
/// at the top-center over the chat canvas so update notices feel sculptural
/// and never crowd the top header or push down the reading column.
Widget buildFloatingUpdatePillOverlay(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
) => ValueListenableBuilder<UpdateDownloadProgress?>(
  valueListenable: ctrl.updateDownloadProgress,
  builder: (context, progress, _) {
    final s = ctrl.session;
    final isOnboarding =
        !ctrl.hasConfiguredProvider && ctrl.visibleBranchNodes.isEmpty;
    final suppressed =
        isOnboarding ||
        s.pendingCrashReport != null ||
        s.safeMode ||
        s.connectivityPhase != ConnectivityPhase.connected;
    final isStaging = _isOtaStaging(ctrl, progress);
    final deferNonUrgent = shouldDeferNonUrgentOtaBanner(context);
    final spec = _resolveOtaBannerSpec(l10n, ctrl, progress);
    final visible =
        !suppressed &&
        spec != null &&
        ctrl.showUpdateBanner &&
        (!deferNonUrgent || ctrl.installingUpdate || isStaging);
    if (!visible) return const SizedBox.shrink();
    final compact = isCompactViewport(context);
    final pillBorder = theme.reducedEffects
        ? theme.borderControl
        : BistreHsv.blendOver(
            theme.accentWax.withValues(alpha: theme.isDark ? 0.36 : 0.24),
            folioBorderColor(theme),
          );
    final dotHalo = theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.28 : 0.20),
            theme.bgElevated,
          );
    final pill = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: compact ? 372 : 480),
      child: folioLiftedFrame(
        theme,
        key: const Key('shell.floating_update_pill'),
        radius: BistreRadius.r14,
        borderColor: pillBorder,
        shadows: folioFloatingShadows(theme, focused: true),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            (compact
                    ? BistreSpacing.steb(10, 6, 6, 6)
                    : BistreSpacing.steb(14, 7, 8, 7))
                .pad(
                  bistreRow([
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: dotHalo,
                        shape: BoxShape.circle,
                      ),
                      child: SizedBox.square(
                        dimension: compact ? 16 : 18,
                        child: isStaging || ctrl.installingUpdate
                            ? StreamingPulseDot(
                                color: theme.accentBrass,
                                size: 6.5,
                                reduceMotionOverride:
                                    ctrl.settings.reduceMotionOverride,
                              ).centered
                            : Center(
                                child: SizedBox.square(
                                  dimension: 7.5,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: theme.reducedEffects
                                          ? theme.accentBrass
                                          : null,
                                      gradient: satinBronzeOrbGradient(
                                        theme,
                                        baseColor: theme.accentBrass,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                      ),
                    ),
                    InkText.caption(
                      spec.message,
                      color: theme.inkPrimary,
                      fontWeight: FontWeight.w500,
                      singleLine: true,
                      tabularFigures: true,
                    ).flexible,
                    if (spec.actionLabel case final label?)
                      EngravedButton(
                        label: label,
                        primary: true,
                        compact: true,
                        padding: EdgeInsetsDirectional.symmetric(
                          horizontal: compact ? 10 : 13,
                          vertical: 5,
                        ),
                        onPressed: spec.actionEnabled ? spec.onAction : null,
                      ),
                    if (!ctrl.stagingUpdate && !ctrl.installingUpdate)
                      bistreCloseButton(
                        l10n.t(L10nKey.shellDismiss),
                        ctrl.otaStorageController.dismissUpdateBanner,
                        size: 13,
                        dimension: 26,
                      ),
                  ], spacing: compact ? 7 : 9),
                ),
            if (spec.barProgress case final p?)
              FolioProgressBar(
                progress: p < 0 ? p : p.clamp(0.0, 1.0),
                color: theme.accentBrass,
                reduceMotionOverride: ctrl.settings.reduceMotionOverride,
              ),
          ],
        ),
      ),
    );
    return Align(
      alignment: Alignment.topCenter,
      child: Semantics(
        liveRegion: true,
        child: FolioBannerMotion(
          visible: true,
          beginOffset: const Offset(0, -0.18),
          reduceMotionOverride: ctrl.settings.reduceMotionOverride,
          child: Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              compact ? 10 : 16,
              8,
              compact ? 10 : 16,
              12,
            ),
            child: pill,
          ),
        ),
      ),
    );
  },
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

/// Lazily mounts a shell top banner only once [visible] becomes true so
/// [FolioTopBanner]'s single internal `DisclosureReveal` owns open/close motion
/// with zero double-nesting and zero idle widget/ticker cost.
class _LazyShellBannerSlot extends StatefulWidget {
  const _LazyShellBannerSlot({
    super.key,
    required this.visible,
    required this.builder,
  });

  final bool visible;
  final Widget Function(BuildContext context, bool visible) builder;

  @override
  State<_LazyShellBannerSlot> createState() => _LazyShellBannerSlotState();
}

class _LazyShellBannerSlotState extends State<_LazyShellBannerSlot> {
  late bool _mountedBanner = widget.visible;

  @override
  void didUpdateWidget(covariant _LazyShellBannerSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible && !_mountedBanner) _mountedBanner = true;
  }

  @override
  Widget build(BuildContext context) => _mountedBanner
      ? widget.builder(context, widget.visible)
      : const SizedBox.shrink();
}

/// Top shell banner stack: connectivity, safe-mode, and crash report banners.
Widget buildFolioShellBanners(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
) {
  final hasCrash = ctrl.session.pendingCrashReport != null;
  final inSafeMode = ctrl.session.safeMode;
  final connPhase = ctrl.session.connectivityPhase;
  final hasConnectivityBanner = connPhase != ConnectivityPhase.connected;
  final reduceMotion = ctrl.reduceMotionOverride;
  return bistreColumn([
    _LazyShellBannerSlot(
      key: const ValueKey<String>('shell.banner_slot.connectivity'),
      visible: hasConnectivityBanner,
      builder: (_, _) => FolioConnectivityBanner(
        key: const Key('shell.connectivity_banner'),
        phase: connPhase,
        retryAt: ctrl.session.reconnectRetryAt,
        changedAt: ctrl.session.connectivityChangedAt,
        attempt: ctrl.session.reconnectAttempt,
        reduceMotionOverride: reduceMotion,
        onReconnect: () =>
            unawaited(ctrl.engineEventController.reconnectEventStream()),
      ),
    ),
    _LazyShellBannerSlot(
      key: const ValueKey<String>('shell.banner_slot.safe_mode'),
      visible: inSafeMode,
      builder: (_, visible) => FolioTopBanner(
        key: const Key('shell.safe_mode_banner'),
        visible: visible,
        icon: BistreUiIcon.shield,
        accentColor: theme.statusWarn,
        message: l10n.t(L10nKey.shellSafeModeBanner),
        actionLabel: l10n.t(L10nKey.shellSafeModeExit),
        actionPrimary: true,
        onAction: ctrl.lifecycleController.exitSafeMode,
        topGap: 6.0,
        bottomGap: 8.0,
        reduceMotionOverride: reduceMotion,
      ),
    ),
    _LazyShellBannerSlot(
      key: const ValueKey<String>('shell.banner_slot.crash'),
      visible: hasCrash,
      builder: (_, visible) => FolioTopBanner(
        visible: visible,
        icon: BistreUiIcon.info,
        accentColor: theme.statusErr,
        message: l10n.t(L10nKey.shellCrashBanner),
        actionLabel: l10n.t(L10nKey.shellCrashCopy),
        onAction: () => unawaited(ctrl.diagnosticsController.copyCrashReport()),
        dismissLabel: l10n.t(L10nKey.shellDismiss),
        onDismiss: ctrl.diagnosticsController.dismissCrashReport,
        topGap: 6.0,
        bottomGap: 8.0,
        reduceMotionOverride: reduceMotion,
      ),
    ),
  ]);
}
