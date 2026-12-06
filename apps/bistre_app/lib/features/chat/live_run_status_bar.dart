import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../design/bistre_theme.dart';
import '../../design/ink_primitives.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/folio_controller.dart';
import '../shell/live_turn_notifier.dart';

/// Leaf-isolated live status strip above the composer while a run is active.
/// Shows continuous elapsed time from `runStartedAtMs` (never resetting on step 2), active
/// phase (`Thinking`, `Running <tool>`, `Writing`, `Waiting for approval`), model name, and
/// live word count, updated cleanly on vsync (no `Timer.periodic`).
class LiveRunStatusBar extends StatefulWidget {
  const LiveRunStatusBar({super.key, required this.controller});

  final FolioController controller;

  @override
  State<LiveRunStatusBar> createState() => _LiveRunStatusBarState();
}

class _LiveRunStatusBarState extends State<LiveRunStatusBar>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  int _lastWholeSecond = -1;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant LiveRunStatusBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  void _syncTicker() {
    final active = widget.controller.isStreaming;
    if (active && _ticker == null) {
      _ticker = createTicker((_) {
        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (nowSec != _lastWholeSecond) {
          _lastWholeSecond = nowSec;
          if (mounted) setState(() {});
        }
      })..start();
    } else if (!active && _ticker != null) {
      _ticker!.stop();
      _ticker!.dispose();
      _ticker = null;
      _lastWholeSecond = -1;
    }
  }

  @override
  void dispose() {
    _ticker?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    if (!ctrl.isStreaming) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);

    return RepaintBoundary(
      child: ValueListenableBuilder<LiveTurn?>(
        valueListenable: ctrl.liveTurn,
        builder: (context, turn, _) {
          final startedMs =
              turn?.runStartedAtMs ??
              turn?.thinkingStartedAtMs ??
              DateTime.now().millisecondsSinceEpoch;
          final elapsedSec =
              ((DateTime.now().millisecondsSinceEpoch - startedMs) / 1000)
                  .clamp(0, 86400)
                  .floor();
          final elapsedStr = l10n.t(L10nKey.usageUnitSeconds, <String, Object?>{
            'value': '$elapsedSec',
          });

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
          } else if (runningTool != null) {
            message = l10n.t(L10nKey.chatStatusRunningTool, <String, Object?>{
              'tool': runningTool.toolName,
              'elapsed': elapsedStr,
            });
            dotColor = theme.accentBrass;
          } else {
            final hasAnswer = (turn?.text ?? '').trim().isNotEmpty;
            final sourceText = hasAnswer ? turn!.text : (turn?.thinking ?? '');
            final words = _wordCount(sourceText);
            final parts = <String>[
              if (ctrl.activeModelId.isNotEmpty) ctrl.activeModelId,
              if (words > 0)
                l10n.t(L10nKey.chatStatusWordCount, <String, Object?>{
                  'count': words,
                }),
              elapsedStr,
            ];
            final meta = l10n.joinMeta(parts);
            message = l10n.t(
              hasAnswer
                  ? L10nKey.chatStatusWritingLive
                  : L10nKey.chatStatusThinkingLive,
              <String, Object?>{'meta': meta},
            );
            dotColor = theme.accentBrass;
          }

          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(20, 2, 20, 4),
                child: Row(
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
                    const SizedBox(width: 8),
                    Expanded(
                      child: InkText(
                        message,
                        role: InkTextRole.captionMeta,
                        color: theme.inkMuted,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  static int _wordCount(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return 0;
    return trimmed.split(RegExp(r'\s+')).length;
  }
}
