import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Compact single-row sculpted editorial strip for OS dictation and Live Voice sessions.
/// Pairs a 60/120 Hz GPU-composited waveform level meter (frozen under reduced motion),
/// live transcript/status text, tabular elapsed timer, and tactile quiet controls.
class FloatingVoicePill extends StatelessWidget {
  const FloatingVoicePill({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) =>
      ctrl.voiceController.dictatingActive ||
      ctrl.voiceController.dictationPaused ||
      ctrl.voiceController.liveVoiceActive ||
      ctrl.voiceController.liveVoiceConnecting ||
      ctrl.voiceController.liveVoiceError != null;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller.voiceControlsState,
    builder: (context, _, _) => _buildBody(context),
  );

  Widget _buildBody(BuildContext context) {
    final ctrl = controller;
    if (!shows(ctrl)) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final mediaWidth = MediaQuery.sizeOf(context).width;
    final scaledBody = MediaQuery.textScalerOf(context).scale(14);
    final hasError = ctrl.voiceController.liveVoiceError != null;
    final isLive =
        ctrl.voiceController.liveVoiceActive ||
        ctrl.voiceController.liveVoiceConnecting ||
        hasError;
    final isActivelyListening =
        !hasError && !ctrl.voiceController.dictationPaused;
    final showTimer = !hasError && mediaWidth >= 360 && scaledBody <= 20;
    final showHandsFreeSeal =
        isLive &&
        ctrl.voiceController.liveVoiceHandsFree &&
        mediaWidth >= 480 &&
        scaledBody <= 20;

    final fallbackStatusText = hasError
        ? l10n.tRawKey(ctrl.voiceController.liveVoiceError!)
        : l10n.t(
            isLive && ctrl.voiceController.liveVoiceState == 'connecting'
                ? L10nKey.composerLiveVoiceConnecting
                : !isLive && ctrl.voiceController.dictationPaused
                ? L10nKey.voicePillPaused
                : L10nKey.voicePillListening,
          );
    final accent = hasError
        ? theme.statusErr
        : isActivelyListening
        ? theme.accentWax
        : theme.inkMuted;
    final surfaceFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            accent.withValues(alpha: theme.isDark ? 0.11 : 0.055),
            theme.bgElevated,
          );
    final surfaceBorder = theme.reducedEffects
        ? theme.borderControl
        : hasError
        ? theme.statusErr.withValues(alpha: theme.isDark ? 0.48 : 0.38)
        : isActivelyListening
        ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.36 : 0.28)
        : theme.borderHairline;

    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.14),
      beginScale: 0.97,
      fade: true,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      child: bistrePanel(
        surfaceFill,
        key: const Key('floating_voice_strip'),
        radius: BistreRadius.surface,
        border: surfaceBorder,
        padding: BistreSpacing.steb(10, 5, 6, 5),
        child: bistreRow([
          _VoiceWaveformMeter(
            active: isActivelyListening,
            hasError: hasError,
            color: accent,
            reduceMotionOverride: ctrl.reduceMotionOverride,
          ),
          const SizedBox(width: BistreSpacing.s8),
          Flexible(
            flex: 2,
            child: ValueListenableBuilder<int>(
              valueListenable: ctrl.voiceController.liveVoiceTranscriptNotifier,
              builder: (_, _, _) => BistreLiveStatus.text(
                !hasError &&
                        isLive &&
                        ctrl.voiceController.liveVoiceTranscript.isNotEmpty
                    ? l10n.t(L10nKey.composerLiveVoiceLine, {
                        'speaker': l10n.t(
                          ctrl.voiceController.liveVoiceTranscriptIsUser
                              ? L10nKey.shellRoleUser
                              : L10nKey.shellRoleAssistant,
                        ),
                        'text': l10n.isolate(
                          ctrl.voiceController.liveVoiceTranscript,
                        ),
                      })
                    : fallbackStatusText,
                color: hasError ? theme.statusErr : theme.inkPrimary,
                singleLine: true,
                debounce: hasError
                    ? Duration.zero
                    : BistreLiveStatus.defaultDebounce,
              ),
            ),
          ),
          if (showTimer) ...[
            const SizedBox(width: BistreSpacing.s8),
            _VoiceElapsedTimer(
              running: isActivelyListening,
              color: theme.inkMuted,
            ),
          ],
          if (showHandsFreeSeal) ...[
            const SizedBox(width: BistreSpacing.s8),
            Container(
              width: 1,
              height: 14,
              color: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
            ),
            const SizedBox(width: BistreSpacing.s8),
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgSurface,
                borderRadius: BistreRadius.tiny,
              ),
              child: BistreSpacing.xy(6, 2).pad(
                InkText.caption(
                  l10n.t(L10nKey.voicePillHandsFreeMode),
                  color: theme.accentBrass,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ),
              ),
            ),
          ],
          const SizedBox(width: BistreSpacing.s8),
          Container(width: 1, height: 18, color: theme.borderHairline),
          const SizedBox(width: BistreSpacing.s4),
          if (!isLive) ...[
            Flexible(
              flex: 3,
              child: _pillTextAction(
                theme,
                l10n.t(
                  ctrl.voiceController.dictationPaused
                      ? L10nKey.voicePillResumeMic
                      : L10nKey.voicePillPauseMic,
                ),
                () => unawaited(
                  ctrl.voiceController.dictationPaused
                      ? ctrl.voiceController.resumeDictation()
                      : ctrl.voiceController.pauseDictation(),
                ),
              ),
            ),
            const SizedBox(width: 2),
            _pillIconBtn(
              theme,
              BistreUiIcon.audioLines,
              theme.accentWax,
              l10n.t(L10nKey.voicePillStartLive),
              () => unawaited(
                ctrl.voiceController.escalateDictationToLiveVoice(),
              ),
            ),
            const SizedBox(width: 2),
            _pillIconBtn(
              theme,
              ctrl.voiceController.dictationPaused
                  ? BistreUiIcon.close
                  : BistreUiIcon.stop,
              theme.inkPrimary,
              l10n.t(L10nKey.voicePillStop),
              () => unawaited(ctrl.voiceController.stopDictation()),
              circled: true,
            ),
          ] else ...[
            if (hasError) ...[
              _pillTextAction(
                theme,
                l10n.t(L10nKey.commonRetry),
                () => unawaited(ctrl.voiceController.toggleLiveVoiceSession()),
              ).flexible,
              const SizedBox(width: 2),
              _pillIconBtn(
                theme,
                BistreUiIcon.settings,
                theme.inkSecondary,
                l10n.t(L10nKey.sidebarSettings),
                () {
                  unawaited(ctrl.voiceController.stopLiveVoice());
                  ctrl.openSettings(SettingsTab.providers);
                },
              ),
              const SizedBox(width: 2),
            ] else if (ctrl.voiceController.liveVoiceHandsFree) ...[
              _pillIconBtn(
                theme,
                BistreUiIcon.mic,
                theme.accentWax,
                l10n.t(L10nKey.voicePillContinue),
                () => unawaited(ctrl.voiceController.runHandsFreeVoiceTurn()),
              ),
              const SizedBox(width: 2),
            ],
            _pillIconBtn(
              theme,
              BistreUiIcon.stop,
              theme.statusErr,
              l10n.t(L10nKey.voicePillEndLive),
              () => unawaited(ctrl.voiceController.stopLiveVoice()),
              circled: true,
              destructiveTint: true,
            ),
          ],
        ]),
      ).constrain(maxWidth: (mediaWidth - 32).clamp(220.0, 500.0)),
    );
  }

  Widget _pillIconBtn(
    BistreThemeData theme,
    BistreUiIcon icon,
    Color color,
    String label,
    VoidCallback onPressed, {
    bool circled = false,
    bool destructiveTint = false,
  }) {
    final btn = BistreIconButton(
      icon: icon,
      size: circled ? 13 : 15,
      dimension: 32,
      color: color,
      semanticsLabel: label,
      onPressed: onPressed,
    );
    if (!circled) return btn;
    final fill = destructiveTint && !theme.reducedEffects
        ? BistreHsv.blendOver(
            theme.statusErr.withValues(alpha: theme.isDark ? 0.20 : 0.11),
            theme.bgSurface,
          )
        : theme.bgSurface;
    final border = theme.reducedEffects ? theme.borderControl : null;
    return bistrePanel(
      fill,
      radius: BistreRadius.chip,
      border: border,
      child: btn,
    );
  }
}

/// Decorative 5-bar GPU-composited audio level waveform meter driven by a VSYNC
/// [AnimationController] (zero `saveLayer`, `size.isFinite` guarded). Freezes to
/// a balanced rest silhouette when paused, errored, or under reduced motion.
class _VoiceWaveformMeter extends StatefulWidget {
  const _VoiceWaveformMeter({
    required this.active,
    required this.hasError,
    required this.color,
    required this.reduceMotionOverride,
  });

  final bool active, hasError, reduceMotionOverride;
  final Color color;

  @override
  State<_VoiceWaveformMeter> createState() => _VoiceWaveformMeterState();
}

class _VoiceWaveformMeterState extends State<_VoiceWaveformMeter>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 960),
  );

  void _sync() {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (!widget.active || reduce) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 0.25;
    } else if (!_controller.isAnimating) {
      _controller.repeat().ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _VoiceWaveformMeter oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: CustomPaint(
          key: const Key('voice_waveform_meter'),
          size: const Size(20, 14),
          painter: _VoiceWaveformPainter(
            animation: _controller,
            color: widget.color,
            active: widget.active && !reduce,
            hasError: widget.hasError,
          ),
        ),
      ),
    );
  }
}

class _VoiceWaveformPainter extends CustomPainter {
  _VoiceWaveformPainter({
    required this.animation,
    required this.color,
    required this.active,
    required this.hasError,
  }) : super(repaint: animation);

  static const _restHeights = <double>[0.36, 0.72, 0.96, 0.64, 0.40];
  static const _phaseOffsets = <double>[0.0, 1.25, 2.5, 3.75, 5.0];

  final Animation<double> animation;
  final Color color;
  final bool active, hasError;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    const count = 5;
    final barW = (size.width / (count * 2 - 1)).clamp(1.8, 3.0);
    final gap = count > 1 ? (size.width - barW * count) / (count - 1) : 0.0;
    final phase = animation.value * math.pi * 2.0;
    final paint = Paint()..style = PaintingStyle.fill;
    for (var i = 0; i < count; i++) {
      final frac = hasError
          ? 0.24
          : active
          ? (0.28 +
                    0.72 *
                        (0.5 +
                            0.5 *
                                math.sin(phase + _phaseOffsets[i]) *
                                (0.72 + 0.28 * math.cos(phase * 0.5 + i))))
                .clamp(0.24, 1.0)
          : _restHeights[i];
      final h = math.max(barW, size.height * frac);
      final left = i * (barW + gap);
      final top = (size.height - h) * 0.5;
      paint.color = color.withValues(
        alpha: color.a * (active ? (0.55 + 0.45 * frac) : 0.85),
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(left, top, barW, h),
          Radius.circular(barW * 0.5),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_VoiceWaveformPainter old) =>
      old.color != color ||
      old.active != active ||
      old.hasError != hasError ||
      old.animation != animation;
}

/// Tabular elapsed timer (`m:ss`) that ticks at 1 Hz only while a voice session
/// is actively listening (zero idle polling when paused or stopped).
class _VoiceElapsedTimer extends StatefulWidget {
  const _VoiceElapsedTimer({required this.running, required this.color});

  final bool running;
  final Color color;

  @override
  State<_VoiceElapsedTimer> createState() => _VoiceElapsedTimerState();
}

class _VoiceElapsedTimerState extends State<_VoiceElapsedTimer> {
  Timer? _ticker;
  int _seconds = 0;

  @override
  void initState() {
    super.initState();
    if (widget.running) _start();
  }

  @override
  void didUpdateWidget(covariant _VoiceElapsedTimer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.running == oldWidget.running) return;
    if (widget.running) {
      _start();
    } else {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  void _start() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _seconds++);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mins = _seconds ~/ 60;
    final secs = (_seconds % 60).toString().padLeft(2, '0');
    return ExcludeSemantics(
      child: InkText.caption(
        '$mins:$secs',
        key: const Key('voice_elapsed_timer'),
        color: widget.color,
        singleLine: true,
        tabularFigures: true,
      ),
    );
  }
}

/// Borderless single-line text action inside [FloatingVoicePill] with hover tint, keyboard
/// focus ring, and an expanded accessible tap target.
Widget _pillTextAction(
  BistreThemeData theme,
  String label,
  VoidCallback onPressed,
) => TapTargetExpander(
  minSize: minTapTarget,
  child: HoverHint(
    message: label,
    child: BistreInteractive(
      semanticsLabel: label,
      onTap: onPressed,
      builder: (_, hovered, _) => bistrePanel(
        hovered ? theme.hoverTint : null,
        radius: BistreRadius.control,
        child: BistreSpacing.xy(9, 5)
            .pad(
              Center(
                widthFactor: 1,
                heightFactor: 1,
                child: InkText.caption(
                  label,
                  color: theme.inkSecondary,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ),
              ),
            )
            .constrain(minHeight: 30),
      ),
    ),
  ),
);

/// Compact circular icon-only down-arrow pill (`Jump to latest`) with vsync spring enter
/// and exit so it never obscures the feed or overlaps the floating voice pill.
class JumpToLatestPill extends StatelessWidget {
  const JumpToLatestPill({
    super.key,
    required this.visible,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool visible, reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatActionJumpLatest);
    return FolioFadeSlide(
      beginOffset: const Offset(0, 0.2),
      beginScale: 0.92,
      fade: true,
      reduceMotionOverride: reduceMotionOverride,
      child: FolioSurface(
        tone: FolioTone.elevated,
        borderRadius: BistreRadius.pill,
        padding: EdgeInsetsDirectional.zero,
        boxShadow: theme.floatingShadow,
        child: BistreIconButton(
          icon: BistreUiIcon.chevronDown,
          size: 16,
          dimension: 36,
          color: theme.inkPrimary,
          semanticsLabel: label,
          onPressed: onPressed,
        ),
      ),
    );
  }
}
