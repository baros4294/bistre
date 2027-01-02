import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../../chat/feed/streaming_frame_scheduler.dart';

export '../../chat/feed/streaming_frame_scheduler.dart' show LiveTextRope;

part 'live_turn_snapshot.dart';

/// Leaf-only streaming state (`docs/DESIGN.md` §8).
///
/// The Rust bridge coalesces deltas every 16 ms; each batch updates ONLY this notifier, which is
/// read by the single streaming message widget. The shell, header, sidebar, and the rest of the
/// feed listen to `FolioController` and therefore rebuild zero times per delta.
class LiveTurnNotifier extends ValueNotifier<LiveTurn?> {
  LiveTurnNotifier({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now,
      super(null);

  final DateTime Function() _clock;

  /// Minimum time between leaf redraws (`33 ms` = 30 fps in low-memory mode, else none).
  Duration minInterval = Duration.zero;

  /// Scroll-aware adaptive throttle (`300 ms`) applied while the reader is actively
  /// scrolling so non-urgent streaming text rebuilds never compete with scroll frames.
  static const Duration scrollThrottleInterval = Duration(milliseconds: 300);

  bool _userScrolling = false;
  bool _disposed = false;

  /// Notifies the streaming publisher when the user is actively scrolling the feed.
  void setUserScrolling(bool active) {
    if (_disposed || _userScrolling == active) return;
    _userScrolling = active;
    if (!active) {
      _cancelThrottleTimer();
      if (_textCh.hasPending || _thinkingCh.hasPending) {
        _lastPublishFrame = null;
        _schedule();
      }
    }
  }

  Duration get _effectiveMinInterval =>
      _userScrolling && scrollThrottleInterval > minInterval
      ? scrollThrottleInterval
      : minInterval;

  /// When true, unpaced streamed chunks coalesce per vsync frame via
  /// `SchedulerBinding.instance.scheduleFrameCallback` instead of flushing
  /// synchronously on every intra-frame chunk.
  bool coalescePerVsync = false;

  /// Whether text reveals at a reading pace (DESIGN §6); asked on every delta so a settings
  /// change applies at once. Unpaced turns publish each batch as it arrives (or per vsync
  /// when [coalescePerVsync] is enabled).
  bool Function() shouldPace = _never;

  /// Reading pace while little text is waiting.
  static const double paceCharsPerSecond = 92;

  /// Above this many waiting characters the reveal catches up elastically.
  static const int elasticThreshold = 28;

  /// Time constant of the catch-up: the excess over [elasticThreshold] shrinks by ~63% per
  /// 80 ms, so a fast stream trails by a fraction of a second, never more.
  static const double catchUpSeconds = 0.08;

  final _LiveChannel _textCh = _LiveChannel();
  final _LiveChannel _thinkingCh = _LiveChannel();
  int? _frameCallbackId;
  Timer? _throttleTimer;
  Duration? _lastFrame;
  Duration? _lastPublishFrame;

  static bool _never() => false;

  void _resetPublished() {
    _textCh.resetPublished();
    _thinkingCh.resetPublished();
  }

  /// Starts a fresh live turn for `threadId` / `nodeId`. Pass [runStartedAtMs] to preserve
  /// the outer run's elapsed clock when starting step 2+ after a tool call.
  void start(String threadId, String nodeId, {int? runStartedAtMs}) {
    if (_disposed) return;
    _dropPending();
    _resetPublished();
    value = LiveTurn(
      threadId: threadId,
      nodeId: nodeId,
      textWordCount: 0,
      thinkingWordCount: 0,
      runStartedAtMs: runStartedAtMs ?? _clock().millisecondsSinceEpoch,
    );
  }

  void _publishSnapshot(
    LiveTurn turn, {
    required bool hadText,
    required bool hadThinking,
    bool? markThinking,
    int? thinkingStartedAtMs,
  }) {
    if (_disposed) return;
    value = turn.copyWith(
      textRope: hadText ? _textCh.published.snapshot() : turn.textRope,
      thinkingRope: hadThinking
          ? _thinkingCh.published.snapshot()
          : turn.thinkingRope,
      textVersion: _textCh.version,
      thinkingVersion: _thinkingCh.version,
      textWordCount: _textCh.wordCount,
      thinkingWordCount: _thinkingCh.wordCount,
      thinkingStartedAtMs:
          thinkingStartedAtMs ??
          turn.thinkingStartedAtMs ??
          ((markThinking ?? hadThinking)
              ? _clock().millisecondsSinceEpoch
              : null),
    );
  }

  /// Shows text a turn already has (a chat opened mid-reply), at once and unpaced.
  void seed({
    required String text,
    required String thinking,
    int? thinkingStartedAtMs,
  }) {
    if (_disposed) return;
    final turn = value;
    if (turn == null || (text.isEmpty && thinking.isEmpty)) return;
    _resetPublished();
    _textCh.publish(text);
    _thinkingCh.publish(thinking);
    _publishSnapshot(
      turn,
      hadText: true,
      hadThinking: true,
      markThinking: thinking.isNotEmpty,
      thinkingStartedAtMs: thinkingStartedAtMs,
    );
  }

  void _appendDelta(
    String threadId,
    String delta,
    _LiveChannel channel, {
    String? nodeId,
  }) {
    if (_disposed) return;
    final turn = value;
    if (turn == null || turn.threadId != threadId || delta.isEmpty) return;
    if (nodeId != null &&
        nodeId.isNotEmpty &&
        turn.nodeId.isNotEmpty &&
        turn.nodeId != nodeId) {
      return;
    }
    channel.pending.write(delta);
    _schedule();
  }

  /// Appends a text delta when it belongs to the active live turn (`threadId` and optional `nodeId`).
  void appendText(String threadId, String delta, {String? nodeId}) =>
      _appendDelta(threadId, delta, _textCh, nodeId: nodeId);

  /// Appends a thinking delta when it belongs to the active live turn (`threadId` and optional `nodeId`).
  void appendThinking(String threadId, String delta, {String? nodeId}) =>
      _appendDelta(threadId, delta, _thinkingCh, nodeId: nodeId);

  bool get _pacingActive =>
      shouldPace() &&
      !SchedulerBinding
          .instance
          .platformDispatcher
          .accessibilityFeatures
          .disableAnimations;

  void _cancelThrottleTimer() {
    _throttleTimer?.cancel();
    _throttleTimer = null;
  }

  void _scheduleThrottleTimer(Duration delay) {
    if (_disposed || _throttleTimer != null) return;
    _throttleTimer = Timer(delay, () {
      _throttleTimer = null;
      if (_disposed) return;
      if (value == null || (!_textCh.hasPending && !_thinkingCh.hasPending)) {
        return;
      }
      _scheduleFrame();
    });
  }

  void _scheduleFrame() => _frameCallbackId ??= SchedulerBinding.instance
      .scheduleFrameCallback(_onVsyncFrame);

  void _schedule() {
    if (_disposed) return;
    if (!coalescePerVsync &&
        !shouldPace() &&
        _effectiveMinInterval == Duration.zero) {
      flush();
      return;
    }
    if (_throttleTimer != null) return;
    _scheduleFrame();
  }

  void _flushPendingBuffers(LiveTurn turn) => _publishSnapshot(
    turn,
    hadText: _textCh.flushPending(),
    hadThinking: _thinkingCh.flushPending(),
  );

  /// Publishes buffered deltas now.
  void flush() {
    if (_disposed) return;
    _stopFrameCallback();
    final turn = value;
    if (turn == null || (!_textCh.hasPending && !_thinkingCh.hasPending)) {
      return;
    }
    _flushPendingBuffers(turn);
  }

  void _onVsyncFrame(Duration timestamp) {
    _frameCallbackId = null;
    if (_disposed) return;
    final turn = value;
    if (turn == null || (!_textCh.hasPending && !_thinkingCh.hasPending)) {
      _lastFrame = null;
      return;
    }
    final interval = _effectiveMinInterval;
    if (interval > Duration.zero && _lastPublishFrame != null) {
      final elapsed = timestamp - _lastPublishFrame!;
      if (elapsed < interval) {
        final remaining = elapsed < Duration.zero
            ? interval
            : interval - elapsed;
        _scheduleThrottleTimer(remaining);
        return;
      }
    }
    if (_pacingActive) {
      _revealFrame(timestamp, turn);
      return;
    }
    _lastFrame = null;
    _lastPublishFrame = timestamp;
    _flushPendingBuffers(turn);
  }

  void _revealFrame(Duration timestamp, LiveTurn turn) {
    final last = _lastFrame;
    final seconds = last == null
        ? 1 / 60
        : ((timestamp - last).inMicroseconds / 1e6).clamp(0.0, 0.1);
    _lastFrame = timestamp;
    final hadText = _textCh.revealPaced(seconds);
    final hadThinking = _thinkingCh.revealPaced(seconds);
    if (hadText || hadThinking) {
      _lastPublishFrame = timestamp;
      _publishSnapshot(turn, hadText: hadText, hadThinking: hadThinking);
    }
    if (!_textCh.hasPending && !_thinkingCh.hasPending) {
      _lastFrame = null;
      return;
    }
    _scheduleFrame();
  }

  /// How many waiting UTF-16 units to reveal this frame, and the fractional carry: a steady
  /// [paceCharsPerSecond], plus an elastic share of anything beyond [elasticThreshold].
  static (int, double) _pacedLen(int pendingLen, double carry, double seconds) {
    if (pendingLen == 0) return (0, 0);
    final excess = pendingLen > elasticThreshold
        ? pendingLen - elasticThreshold
        : 0;
    final exact =
        carry +
        paceCharsPerSecond * seconds +
        excess * (seconds / catchUpSeconds).clamp(0.0, 1.0);
    final whole = exact.floor();
    if (whole >= pendingLen) return (pendingLen, 0);
    return (whole, exact - whole);
  }

  void _stopFrameCallback() {
    _cancelThrottleTimer();
    final id = _frameCallbackId;
    if (id != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    }
    _frameCallbackId = null;
    _lastFrame = null;
    _lastPublishFrame = null;
    _textCh.carry = 0;
    _thinkingCh.carry = 0;
  }

  void _dropPending() {
    _stopFrameCallback();
    _textCh.clearPending();
    _thinkingCh.clearPending();
  }

  /// Ends the live turn (the committed node replaces it in the feed).
  void clear() {
    _dropPending();
    _resetPublished();
    if (!_disposed && value != null) value = null;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _dropPending();
    super.dispose();
  }
}
