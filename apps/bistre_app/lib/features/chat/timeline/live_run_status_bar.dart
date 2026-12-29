import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'activity_timeline_helpers.dart';
import 'tool_timeline_view.dart';

/// Leaf-isolated inline live run status mounted beside the assistant title inside
/// `_StreamingPassageCard`. Shows continuous elapsed time from `runStartedAtMs`, active
/// phase (`Thinking`, `Running <tool>`, `Writing`, `Waiting for approval`), and live word
/// count, updated cleanly on vsync (once per whole second, zero parent rebuilds).
class InlineLiveRunStatus extends StatefulWidget {
  const InlineLiveRunStatus({
    super.key,
    required this.controller,
    this.compactMetaOnly = false,
  });

  final FolioController controller;

  /// When embedded inside `UnifiedThinkingToolDrawer`'s trigger row, omits the leading dot and
  /// redundant `"Thinking"` prefix so the drawer trigger shows `Thinking · 44 words · 7s` once.
  final bool compactMetaOnly;

  @override
  State<InlineLiveRunStatus> createState() => _InlineLiveRunStatusState();
}

class _InlineLiveRunStatusState extends State<InlineLiveRunStatus> {
  static const Duration _kWordCountInterval = Duration(milliseconds: 120);
  static const Duration _kPhaseAnnounceDebounce = Duration(milliseconds: 400);

  Timer? _secondTimer;
  bool _wasStreaming = false;
  Duration? _lastWordFrameStamp;
  int _shownWords = -1;
  Widget? _cachedBody;
  Object? _cachedBodyKey, _fastKey;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant InlineLiveRunStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
  }

  void _syncTimer() {
    final active = widget.controller.isStreaming;
    if (active && _secondTimer == null) {
      // Wake once per second (instead of 60-120 Hz) solely for the whole-second counter.
      _secondTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!active && _secondTimer != null) {
      _secondTimer!.cancel();
      _secondTimer = null;
    }
  }

  @override
  void dispose() {
    _secondTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final l10n = BistreLocalizations.of(context);
    if (!ctrl.isStreaming) {
      if (!_wasStreaming) return const SizedBox.shrink();
      return SizedBox.square(
        dimension: 1,
        child: BistreLiveStatus(
          announcement: l10n.t(L10nKey.studioRunStatusCompleted),
          child: const SizedBox.shrink(),
        ),
      );
    }
    _wasStreaming = true;
    final theme = BistreTheme.of(context);

    return SelectionContainer.disabled(
      child: RepaintBoundary(
        child: ValueListenableBuilder(
          valueListenable: ctrl.liveTurn,
          builder: (context, turn, _) {
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            final startedMs =
                turn?.runStartedAtMs ?? turn?.thinkingStartedAtMs ?? nowMs;
            final elapsedMs = (nowMs - startedMs).clamp(0, 864000000);
            final elapsedSec = elapsedMs ~/ 1000;

            ToolActivityEntry? awaiting;
            ToolActivityEntry? runningTool;
            for (final t in ctrl.toolApprovalController.toolActivities) {
              if (awaiting == null && t.status == 'awaiting_approval') {
                awaiting = t;
              } else if (t.status == 'running') {
                runningTool = t;
              }
            }

            final String message;
            final Color dotColor;
            final String phaseAnnouncement;
            var immediateAnnounce = false;
            if (awaiting != null) {
              _fastKey = null;
              message = l10n.t(L10nKey.chatStatusWaitingApproval, {
                'elapsed': l10n.formatDuration(elapsedMs),
              });
              dotColor = theme.accentWax;
              phaseAnnouncement = l10n.t(
                L10nKey.studioRunStatusWaitingApproval,
              );
              immediateAnnounce = true;
            } else if (runningTool != null) {
              _fastKey = null;
              final toolLabel = humanToolName(
                runningTool.toolName,
                l10n,
                args: memoizedDecodeToolArgs(
                  runningTool.id,
                  runningTool.argumentsJson,
                ),
              );
              message = l10n.t(L10nKey.chatStatusRunningTool, {
                'tool': toolLabel,
                'elapsed': l10n.formatDuration(elapsedMs),
              });
              dotColor = theme.accentBrass;
              phaseAnnouncement = l10n.t(L10nKey.chatStatusRunningTool, {
                'tool': toolLabel,
                'elapsed': '',
              });
            } else {
              final textWords = turn?.resolvedTextWordCount ?? 0;
              final hasAnswer = textWords > 0;
              final words = hasAnswer
                  ? textWords
                  : (turn?.resolvedThinkingWordCount ?? 0);
              final frameStamp =
                  SchedulerBinding.instance.currentFrameTimeStamp;
              final due =
                  words < 10 ||
                  _lastWordFrameStamp == null ||
                  frameStamp < _lastWordFrameStamp! ||
                  frameStamp - _lastWordFrameStamp! >= _kWordCountInterval;
              final fastKey = (
                elapsedSec,
                hasAnswer,
                l10n.currentCatalog,
                theme,
                widget.compactMetaOnly,
              );
              if (!due &&
                  _cachedBody != null &&
                  _fastKey == fastKey &&
                  words >= _shownWords) {
                return _cachedBody!;
              }
              final elapsedStr = l10n.formatDuration(elapsedMs);
              phaseAnnouncement = l10n.t(
                hasAnswer
                    ? L10nKey.chatStatusWritingLive
                    : L10nKey.chatStatusThinkingLive,
                const {'meta': ''},
              );
              _shownWords = words;
              _fastKey = fastKey;
              _lastWordFrameStamp = frameStamp;
              final parts = <String>[
                if (words > 0)
                  l10n.t(L10nKey.chatStatusWordCount, {'count': words}),
                elapsedStr,
              ];
              final meta = l10n.joinMeta(parts);
              message = widget.compactMetaOnly && !hasAnswer
                  ? meta
                  : l10n.t(
                      hasAnswer
                          ? L10nKey.chatStatusWritingLive
                          : L10nKey.chatStatusThinkingLive,
                      {'meta': meta},
                    );
              dotColor = theme.accentBrass;
            }

            final Color resolvedInk;
            final FontWeight labelWeight;
            if (awaiting != null) {
              resolvedInk = Color(
                BistreContrast.ensureContrast(
                  theme.accentWax.toARGB32(),
                  <int>[theme.bgCanvas.toARGB32()],
                  towardArgb: theme.inkPrimary.toARGB32(),
                  minRatio: theme.reducedEffects ? 7.0 : 4.5,
                  minApcaLc: theme.reducedEffects ? 75.0 : 60.0,
                ),
              );
              labelWeight = FontWeight.w600;
            } else if (runningTool != null) {
              resolvedInk = Color(
                BistreContrast.ensureContrast(
                  theme.accentBrass.toARGB32(),
                  <int>[theme.bgCanvas.toARGB32()],
                  towardArgb: theme.inkPrimary.toARGB32(),
                  minRatio: theme.reducedEffects ? 7.0 : 4.5,
                  minApcaLc: theme.reducedEffects ? 75.0 : 60.0,
                ),
              );
              labelWeight = FontWeight.w500;
            } else {
              resolvedInk = Color(
                BistreContrast.ensureContrast(
                  theme.inkSecondary.toARGB32(),
                  <int>[theme.bgCanvas.toARGB32()],
                  towardArgb: theme.inkPrimary.toARGB32(),
                  minRatio: theme.reducedEffects ? 7.0 : 4.5,
                  minApcaLc: theme.reducedEffects ? 75.0 : 60.0,
                ),
              );
              labelWeight = FontWeight.w500;
            }
            final bodyKey = (
              message,
              dotColor,
              resolvedInk,
              labelWeight,
              theme,
              widget.compactMetaOnly,
              phaseAnnouncement,
              immediateAnnounce,
            );
            if (_cachedBody != null && _cachedBodyKey == bodyKey) {
              return _cachedBody!;
            }
            _cachedBodyKey = bodyKey;
            final label = InkText.caption(
              message,
              color: resolvedInk,
              fontWeight: labelWeight,
              singleLine: true,
              tabularFigures: true,
            );
            final inner = widget.compactMetaOnly
                ? label
                : bistreRow([
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: resolvedInk.withValues(
                          alpha: theme.reducedEffects ? 1.0 : 0.82,
                        ),
                        borderRadius: const BorderRadius.all(
                          Radius.circular(1),
                        ),
                      ),
                      child: const SizedBox(width: 2, height: 10),
                    ),
                    label.flexible,
                  ], spacing: 7);
            return _cachedBody = BistreLiveStatus(
              announcement: phaseAnnouncement,
              debounce: immediateAnnounce
                  ? Duration.zero
                  : _kPhaseAnnounceDebounce,
              excludeSemantics: false,
              child: FolioSwitchTransition(
                transitionKey: phaseAnnouncement,
                duration: BistreMotion.micro,
                beginOpacity: 0.35,
                child: inner,
              ),
            );
          },
        ),
      ),
    );
  }
}
