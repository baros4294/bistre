import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../chrome/inline_title_editor.dart';
import '../controller/folio_controller.dart';

/// Compact header tab counter badge shown on narrow screens (`TopEditorialBar`,
/// Compact tab switcher badge shown when `> 1` tab is open or any
/// background chat is streaming.
class CompactTabBadge extends StatefulWidget {
  const CompactTabBadge({
    super.key,
    required this.count,
    required this.backgroundStreaming,
    required this.reduceMotionOverride,
    required this.semanticsLabel,
    required this.onPressed,
  });

  final int count;
  final bool backgroundStreaming;
  final bool reduceMotionOverride;
  final String semanticsLabel;
  final VoidCallback onPressed;

  @override
  State<CompactTabBadge> createState() => _CompactTabBadgeState();
}

class _CompactTabBadgeState extends State<CompactTabBadge> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final active = widget.backgroundStreaming;
    return TapTargetExpander(
      minSize: minTapTarget,
      child: HoverHint(
        message: widget.semanticsLabel,
        child: PressFeedback(
          child: Semantics(
            button: true,
            label: widget.semanticsLabel,
            excludeSemantics: true,
            child: FocusableActionDetector(
              mouseCursor: SystemMouseCursors.click,
              onShowHoverHighlight: (v) => setState(() => _hovered = v),
              onShowFocusHighlight: (v) => setState(() => _focused = v),
              shortcuts: const <ShortcutActivator, Intent>{
                SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
              },
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    widget.onPressed();
                    return null;
                  },
                ),
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onPressed,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  child: EaseDecoration(
                    decoration: BoxDecoration(
                      color: active
                          ? theme.accentBrass.withValues(alpha: 0.16)
                          : (_hovered ? theme.hoverTint : theme.bgSurface),
                      borderRadius: BistreRadius.chip,
                      border: Border.all(
                        color: _focused || active
                            ? theme.accentBrass
                            : theme.borderHairline,
                        width: _focused ? 1.8 : 1,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 6,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (active) ...[
                            StreamingPulseDot(
                              color: theme.accentBrass,
                              size: 6,
                              reduceMotionOverride: widget.reduceMotionOverride,
                            ),
                            const SizedBox(width: 4),
                          ],
                          InkText(
                            widget.count.toString(),
                            role: InkTextRole.labelStrong,
                            color: active
                                ? theme.accentBrass
                                : theme.inkPrimary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class BootFailedPage extends StatelessWidget {
  const BootFailedPage({super.key, required this.onRetry, this.diagnosticKey});

  final VoidCallback onRetry;
  final String? diagnosticKey;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final detail =
        diagnosticKey != null &&
            diagnosticKey!.isNotEmpty &&
            diagnosticKey != L10nKey.bootFailed.key
        ? l10n.tRawKey(diagnosticKey!)
        : null;
    return ColoredBox(
      color: theme.bgCanvas,
      child: Center(
        child: Padding(
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(
                liveRegion: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkText(
                      l10n.t(L10nKey.bootFailed),
                      role: InkTextRole.titleMedium,
                      textAlign: TextAlign.center,
                    ),
                    if (detail != null) ...[
                      const SizedBox(height: BistreSpacing.s8),
                      InkText(
                        detail,
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: BistreSpacing.s16),
              EngravedButton(
                label: l10n.t(L10nKey.bootTryAgain),
                primary: true,
                onPressed: onRetry,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A focusable, labelled header control (title rename, model picker): keyboard Enter/Space
/// activates it, and a 2 px focus ring appears only for keyboard focus.
class HeaderPressable extends StatefulWidget {
  const HeaderPressable({
    super.key,
    required this.child,
    required this.semanticsLabel,
    required this.onPressed,
    this.cursor = SystemMouseCursors.click,
  });

  final Widget child;
  final String semanticsLabel;
  final VoidCallback? onPressed;
  final MouseCursor cursor;

  @override
  State<HeaderPressable> createState() => _HeaderPressableState();
}

class _HeaderPressableState extends State<HeaderPressable> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final onPressed = widget.onPressed;
    return HoverHint(
      message: onPressed != null ? widget.semanticsLabel : '',
      child: Semantics(
        button: onPressed != null,
        label: widget.semanticsLabel,
        child: FocusableActionDetector(
          enabled: onPressed != null,
          mouseCursor: onPressed != null ? widget.cursor : MouseCursor.defer,
          onShowFocusHighlight: (v) => setState(() => _focused = v),
          actions: <Type, Action<Intent>>{
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                onPressed?.call();
                return null;
              },
            ),
          },
          child: PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onPressed,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BistreRadius.chip,
                  border: _focused
                      ? Border.all(color: theme.accentBrass, width: 2)
                      : null,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 24),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    widthFactor: 1,
                    heightFactor: 1,
                    child: widget.child,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Top OTA banner covering all lifecycle phases: available, downloading (with live progress bar),
/// verifying, ready to install (one-click Install button), and installing.
class UpdateTopBanner extends StatelessWidget {
  const UpdateTopBanner({
    super.key,
    required this.controller,
    this.suppressed = false,
  });

  final FolioController controller;
  final bool suppressed;

  static String progressLabel(
    BistreLocalizationController l10n,
    UpdateDownloadProgress p,
  ) {
    if (p.isVerifying) {
      return l10n.t(L10nKey.settingsOtaVerifying, <String, Object?>{
        'version': p.version,
      });
    }
    final dl = UpdateDownloadProgress.formatBytes(p.downloadedBytes);
    if (p.totalBytes > 0) {
      final pct = ((p.downloadedBytes * 100) ~/ p.totalBytes).clamp(0, 100);
      return l10n.t(L10nKey.settingsOtaDownloadingProgress, <String, Object?>{
        'version': p.version,
        'percent': '$pct',
        'downloaded': dl,
        'total': UpdateDownloadProgress.formatBytes(p.totalBytes),
      });
    }
    return l10n.t(L10nKey.settingsOtaDownloadingBytes, <String, Object?>{
      'version': p.version,
      'downloaded': dl,
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    final reduceMotion = ctrl.settings.reduceMotionOverride;

    return ValueListenableBuilder<UpdateDownloadProgress?>(
      valueListenable: ctrl.updateDownloadProgress,
      builder: (context, progress, _) {
        final check = ctrl.updateCheck;
        final pending = ctrl.pendingUpdateVersion;
        final visible = !suppressed && ctrl.showUpdateBanner;

        String message = '';
        String? actionLabel;
        VoidCallback? onAction;
        bool actionEnabled = true;
        double? barProgress;
        BistreUiIcon icon = BistreUiIcon.download;

        if (ctrl.installingUpdate) {
          message = l10n.t(L10nKey.settingsOtaInstalling);
          barProgress = -1;
        } else if (ctrl.stagingUpdate ||
            (progress != null &&
                (progress.isDownloading || progress.isVerifying))) {
          final sample =
              progress ??
              UpdateDownloadProgress(
                version: check?.latestVersion ?? '',
                downloadedBytes: 0,
                totalBytes: check?.downloadSizeBytes ?? 0,
                phase: 'downloading',
              );
          message = progressLabel(l10n, sample);
          barProgress = sample.isVerifying ? -1 : (sample.fraction ?? -1);
        } else if (pending != null) {
          icon = BistreUiIcon.check;
          message = l10n.t(L10nKey.settingsOtaStagedReady, <String, Object?>{
            'version': pending,
          });
          actionLabel = l10n.t(L10nKey.settingsOtaInstall);
          actionEnabled = !ctrl.hasAnyActiveRun;
          onAction = () => unawaited(ctrl.installUpdate());
        } else if (check != null && check.updateAvailable) {
          message = l10n.t(L10nKey.settingsUpdatesAvailable, <String, Object?>{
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
          reduceMotionOverride: reduceMotion,
        );
      },
    );
  }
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
    final hasMessages = controller.visibleBranchNodes.isNotEmpty;
    final phone = isPhoneWidth(context);
    return Row(
      children: [
        InlineTitleEditor(
          // One editor per chat (and per Settings visit): switching ends
          // an edit without saving it into the next chat.
          key: ValueKey<String>('${thread?.id}|${controller.settingsOpen}'),
          title: thread?.title ?? '',
          placeholder: l10n.t(L10nKey.threadRenamePlaceholder),
          onRename: (next) {
            if (thread != null) {
              unawaited(controller.renameThread(thread.id, next));
            }
          },
          displayBuilder: (context, startEditing) => Flexible(
            child: TapTargetExpander(
              minSize: minTapTarget,
              child: HeaderPressable(
                semanticsLabel: l10n.t(L10nKey.threadRenamePlaceholder),
                cursor: SystemMouseCursors.text,
                onPressed: thread != null ? startEditing : null,
                child: OwnDirection(
                  text: thread?.title ?? '',
                  child: InkText(
                    thread?.title ?? l10n.t(L10nKey.shellThreadDefaultTitle),
                    role: InkTextRole.titleMedium,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
          ),
        ),
        if (!phone && thread != null && hasMessages) ...[
          const SizedBox(width: 2),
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
        ],
        if (!phone && thread != null && (thread.isPinned || hasMessages)) ...[
          const SizedBox(width: 2),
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
      ],
    );
  }
}
