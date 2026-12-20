import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/live_turn_notifier.dart';
import 'activity_timeline_helpers.dart';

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
  Timer? _phaseDebounce;
  bool _wasStreaming = false;
  String? _pendingPhaseKey;
  String? _announcedPhaseKey;
  String _liveAnnouncement = '';
  String? _cachedToolId;
  String? _cachedToolArgsJson;
  Map<String, Object?> _cachedToolArgs = const <String, Object?>{};
  Duration? _lastWordFrameStamp;
  int _shownWords = -1;
  bool _shownHasAnswer = false;
  String _shownElapsed = '';
  String _cachedMessage = '';
  Color? _cachedDotColor;
  Widget? _cachedBody;
  Object? _cachedBodyKey;
  BistreLocaleCatalog? _cachedCatalog;
  BistreThemeData? _cachedTheme;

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

  Map<String, Object?> _memoizedToolArgs(String toolId, String rawJson) {
    if (_cachedToolId == toolId && _cachedToolArgsJson == rawJson) {
      return _cachedToolArgs;
    }
    _cachedToolId = toolId;
    _cachedToolArgsJson = rawJson;
    return _cachedToolArgs = decodeToolArgsMap(rawJson);
  }

  void _syncPhaseAnnouncement(
    String phaseKey,
    String announcement, {
    bool immediate = false,
  }) {
    if (phaseKey == _announcedPhaseKey || phaseKey == _pendingPhaseKey) return;
    _phaseDebounce?.cancel();
    if (immediate) {
      _pendingPhaseKey = null;
      _announcedPhaseKey = phaseKey;
      _liveAnnouncement = announcement;
      return;
    }
    _pendingPhaseKey = phaseKey;
    _phaseDebounce = Timer(_kPhaseAnnounceDebounce, () {
      _phaseDebounce = null;
      if (!mounted || _pendingPhaseKey != phaseKey) return;
      _pendingPhaseKey = null;
      setState(() {
        _announcedPhaseKey = phaseKey;
        _liveAnnouncement = announcement;
      });
    });
  }

  @override
  void dispose() {
    _secondTimer?.cancel();
    _phaseDebounce?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final l10n = BistreLocalizations.of(context);
    if (!ctrl.isStreaming) {
      if (_wasStreaming) {
        _wasStreaming = false;
        _syncPhaseAnnouncement(
          'completed',
          l10n.t(L10nKey.studioRunStatusCompleted),
          immediate: true,
        );
      }
      if (_liveAnnouncement.isEmpty) return const SizedBox.shrink();
      return SizedBox.square(
        dimension: 1,
        child: Semantics(
          liveRegion: true,
          label: _liveAnnouncement,
          child: const SizedBox.shrink(),
        ),
      );
    }
    _wasStreaming = true;
    final theme = BistreTheme.of(context);

    return SelectionContainer.disabled(
      child: RepaintBoundary(
        child: ValueListenableBuilder<LiveTurn?>(
          valueListenable: ctrl.liveTurn,
          builder: (context, turn, _) {
            final startedMs =
                turn?.runStartedAtMs ??
                turn?.thinkingStartedAtMs ??
                DateTime.now().millisecondsSinceEpoch;
            final elapsedMs =
                (DateTime.now().millisecondsSinceEpoch - startedMs).clamp(
                  0,
                  864000000,
                );
            final elapsedStr = l10n.formatDuration(elapsedMs);

            final activeTools = ctrl.toolActivities;
            final awaiting = activeTools
                .where((t) => t.status == 'awaiting_approval')
                .firstOrNull;
            final runningTool = activeTools
                .where((t) => t.status == 'running')
                .lastOrNull;

            final String message;
            final Color dotColor;
            if (awaiting != null) {
              message = l10n.t(
                L10nKey.chatStatusWaitingApproval,
                <String, Object?>{'elapsed': elapsedStr},
              );
              dotColor = theme.accentWax;
              _syncPhaseAnnouncement(
                'approval:${awaiting.id}',
                l10n.t(L10nKey.studioRunStatusWaitingApproval),
                immediate: true,
              );
            } else if (runningTool != null) {
              final toolLabel = humanToolName(
                runningTool.toolName,
                l10n,
                args: _memoizedToolArgs(
                  runningTool.id,
                  runningTool.argumentsJson,
                ),
              );
              message = l10n.t(L10nKey.chatStatusRunningTool, <String, Object?>{
                'tool': toolLabel,
                'elapsed': elapsedStr,
              });
              dotColor = theme.accentBrass;
              _syncPhaseAnnouncement(
                'tool:${runningTool.id}',
                l10n.t(L10nKey.chatStatusRunningTool, <String, Object?>{
                  'tool': toolLabel,
                  'elapsed': '',
                }),
              );
            } else {
              final textWords = turn?.resolvedTextWordCount ?? 0;
              final hasAnswer = textWords > 0;
              _syncPhaseAnnouncement(
                hasAnswer ? 'writing' : 'thinking',
                l10n.t(
                  hasAnswer
                      ? L10nKey.chatStatusWritingLive
                      : L10nKey.chatStatusThinkingLive,
                  const <String, Object?>{'meta': ''},
                ),
              );
              final words = hasAnswer
                  ? textWords
                  : (turn?.resolvedThinkingWordCount ?? 0);
              final frameStamp =
                  SchedulerBinding.instance.currentFrameTimeStamp;
              final phaseChanged =
                  hasAnswer != _shownHasAnswer ||
                  elapsedStr != _shownElapsed ||
                  _cachedCatalog != l10n.currentCatalog ||
                  _cachedTheme != theme ||
                  _cachedMessage.isEmpty;
              final due =
                  words < 10 ||
                  _lastWordFrameStamp == null ||
                  frameStamp < _lastWordFrameStamp! ||
                  frameStamp - _lastWordFrameStamp! >= _kWordCountInterval;
              if (!phaseChanged && !due && words >= _shownWords) {
                message = _cachedMessage;
                dotColor = _cachedDotColor ?? theme.accentBrass;
              } else {
                _shownWords = words;
                _shownHasAnswer = hasAnswer;
                _shownElapsed = elapsedStr;
                _cachedCatalog = l10n.currentCatalog;
                _cachedTheme = theme;
                _lastWordFrameStamp = frameStamp;
                final parts = <String>[
                  if (words > 0)
                    l10n.t(L10nKey.chatStatusWordCount, <String, Object?>{
                      'count': words,
                    }),
                  elapsedStr,
                ];
                final meta = l10n.joinMeta(parts);
                if (widget.compactMetaOnly && !hasAnswer) {
                  message = meta;
                } else {
                  message = l10n.t(
                    hasAnswer
                        ? L10nKey.chatStatusWritingLive
                        : L10nKey.chatStatusThinkingLive,
                    <String, Object?>{'meta': meta},
                  );
                }
                dotColor = theme.accentBrass;
                _cachedMessage = message;
                _cachedDotColor = dotColor;
              }
            }

            final bodyKey = (
              message,
              dotColor,
              theme,
              widget.compactMetaOnly,
              _liveAnnouncement,
            );
            if (_cachedBody != null && _cachedBodyKey == bodyKey) {
              return _cachedBody!;
            }
            _cachedBodyKey = bodyKey;
            final inner = widget.compactMetaOnly
                ? InkText(
                    message,
                    role: InkTextRole.captionMeta,
                    color: theme.inkMuted,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox.square(
                        dimension: 6,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: dotColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: InkText(
                          message,
                          role: InkTextRole.captionMeta,
                          color: theme.inkMuted,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  );
            return _cachedBody = _liveAnnouncement.isEmpty
                ? inner
                : Semantics(
                    container: true,
                    liveRegion: true,
                    label: _liveAnnouncement,
                    child: inner,
                  );
          },
        ),
      ),
    );
  }
}
