import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../../chat/feed/plain_preview.dart';
import '../../chat/feed/streaming_frame_scheduler.dart';

bool _isWhitespaceUnit(int unit) =>
    unit == 0x20 ||
    (unit >= 0x09 && unit <= 0x0D) ||
    unit == 0x00A0 ||
    unit == 0x1680 ||
    (unit >= 0x2000 && unit <= 0x200A) ||
    unit == 0x2028 ||
    unit == 0x2029 ||
    unit == 0x202F ||
    unit == 0x205F ||
    unit == 0x3000 ||
    unit == 0xFEFF;

(int, bool) _advanceWordCount(int count, bool inWord, String segment) {
  var words = count;
  var inside = inWord;
  for (var i = 0; i < segment.length; i++) {
    final ws = _isWhitespaceUnit(segment.codeUnitAt(i));
    if (!ws && !inside) words++;
    inside = !ws;
  }
  return (words, inside);
}

/// Counts whitespace-delimited words in [text] in a single allocation-free pass.
int countLiveTurnWords(String text) => _advanceWordCount(0, false, text).$1;

/// Immutable snapshot of the reply currently streaming into one thread.
@immutable
class LiveTurn {
  const LiveTurn({
    required this.threadId,
    required this.nodeId,
    this.text = '',
    this.thinking = '',
    this.textWordCount,
    this.thinkingWordCount,
    this.thinkingStartedAtMs,
    this.runStartedAtMs,
  });

  final String threadId;
  final String nodeId;
  final String text;
  final String thinking;

  /// Precomputed whitespace-delimited word counts maintained incrementally by [LiveTurnNotifier]
  /// so streaming UI status bars never rescan the full buffer every 16 ms frame.
  final int? textWordCount;
  final int? thinkingWordCount;
  final int? thinkingStartedAtMs;

  /// Wall-clock start of the outer run (preserved across multi-step tool hops).
  final int? runStartedAtMs;

  int get resolvedTextWordCount => textWordCount ?? countLiveTurnWords(text);

  int get resolvedThinkingWordCount =>
      thinkingWordCount ?? countLiveTurnWords(thinking);

  LiveTurn copyWith({
    String? text,
    String? thinking,
    int? textWordCount,
    int? thinkingWordCount,
    int? thinkingStartedAtMs,
    int? runStartedAtMs,
  }) => LiveTurn(
    threadId: threadId,
    nodeId: nodeId,
    text: text ?? this.text,
    thinking: thinking ?? this.thinking,
    textWordCount: textWordCount ?? (text == null ? this.textWordCount : null),
    thinkingWordCount:
        thinkingWordCount ?? (thinking == null ? this.thinkingWordCount : null),
    thinkingStartedAtMs: thinkingStartedAtMs ?? this.thinkingStartedAtMs,
    runStartedAtMs: runStartedAtMs ?? this.runStartedAtMs,
  );
}

/// Leaf-only streaming state (`docs/design.md` §8).
///
/// The Rust bridge coalesces deltas every 16 ms; each batch updates ONLY this notifier, which is
/// read by the single streaming message widget. The shell, header, sidebar, and the rest of the
/// feed listen to `FolioController` and therefore rebuild zero times per delta.
class LiveTurnNotifier extends ValueNotifier<LiveTurn?> {
  LiveTurnNotifier() : super(null);

  /// Minimum time between leaf redraws (`33 ms` = 30 fps in low-memory mode, else none).
  Duration minInterval = Duration.zero;

  /// Scroll-aware adaptive throttle (`300 ms`) applied while the reader is actively
  /// scrolling so non-urgent streaming text rebuilds never compete with scroll frames.
  static const Duration scrollThrottleInterval = Duration(milliseconds: 300);

  bool _userScrolling = false;

  /// Notifies the streaming publisher when the user is actively scrolling the feed.
  void setUserScrolling(bool active) {
    if (_userScrolling == active) return;
    _userScrolling = active;
    if (!active &&
        (_pendingTextBuf.isNotEmpty || _pendingThinkingBuf.isNotEmpty)) {
      _lastPublishFrame = null;
      _schedule();
    }
  }

  Duration get _effectiveMinInterval =>
      _userScrolling && scrollThrottleInterval > minInterval
      ? scrollThrottleInterval
      : minInterval;

  /// Whether text reveals at a reading pace (DESIGN §6); asked on every delta so a settings
  /// change applies at once. Unpaced turns publish each batch as it arrives.
  bool Function() shouldPace = _never;

  /// Reading pace while little text is waiting.
  static const double paceCharsPerSecond = 92;

  /// Above this many waiting characters the reveal catches up elastically.
  static const int elasticThreshold = 28;

  /// Time constant of the catch-up: the excess over [elasticThreshold] shrinks by ~63% per
  /// 80 ms, so a fast stream trails by a fraction of a second, never more.
  static const double catchUpSeconds = 0.08;

  final StringBuffer _pendingTextBuf = StringBuffer();
  final StringBuffer _pendingThinkingBuf = StringBuffer();
  final StringBuffer _publishedTextBuf = StringBuffer();
  final StringBuffer _publishedThinkingBuf = StringBuffer();
  int _textWordCount = 0;
  bool _textInWord = false;
  int _thinkingWordCount = 0;
  bool _thinkingInWord = false;
  int? _frameCallbackId;
  Duration? _lastFrame;
  Duration? _lastPublishFrame;
  double _carryText = 0;
  double _carryThinking = 0;

  static bool _never() => false;

  void _resetPublished() {
    _publishedTextBuf.clear();
    _publishedThinkingBuf.clear();
    _textWordCount = 0;
    _textInWord = false;
    _thinkingWordCount = 0;
    _thinkingInWord = false;
  }

  void _publishTextSegment(String segment) {
    _publishedTextBuf.write(segment);
    final (words, inWord) = _advanceWordCount(
      _textWordCount,
      _textInWord,
      segment,
    );
    _textWordCount = words;
    _textInWord = inWord;
  }

  void _publishThinkingSegment(String segment) {
    _publishedThinkingBuf.write(segment);
    final (words, inWord) = _advanceWordCount(
      _thinkingWordCount,
      _thinkingInWord,
      segment,
    );
    _thinkingWordCount = words;
    _thinkingInWord = inWord;
  }

  /// Starts a fresh live turn for `threadId` / `nodeId`. Pass [runStartedAtMs] to preserve
  /// the outer run's elapsed clock when starting step 2+ after a tool call.
  void start(String threadId, String nodeId, {int? runStartedAtMs}) {
    _dropPending();
    _resetPublished();
    value = LiveTurn(
      threadId: threadId,
      nodeId: nodeId,
      textWordCount: 0,
      thinkingWordCount: 0,
      runStartedAtMs: runStartedAtMs ?? DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Shows text a turn already has (a chat opened mid-reply), at once and unpaced.
  void seed({
    required String text,
    required String thinking,
    int? thinkingStartedAtMs,
  }) {
    final turn = value;
    if (turn == null || (text.isEmpty && thinking.isEmpty)) return;
    _resetPublished();
    _publishTextSegment(text);
    _publishThinkingSegment(thinking);
    value = turn.copyWith(
      text: text,
      thinking: thinking,
      textWordCount: _textWordCount,
      thinkingWordCount: _thinkingWordCount,
      thinkingStartedAtMs:
          thinkingStartedAtMs ??
          turn.thinkingStartedAtMs ??
          (thinking.isNotEmpty ? DateTime.now().millisecondsSinceEpoch : null),
    );
  }

  /// Appends a text delta when it belongs to the active live turn (`threadId` and optional `nodeId`).
  void appendText(String threadId, String delta, {String? nodeId}) {
    final turn = value;
    if (turn == null || turn.threadId != threadId || delta.isEmpty) return;
    if (nodeId != null && nodeId.isNotEmpty && turn.nodeId != nodeId) return;
    _pendingTextBuf.write(delta);
    _schedule();
  }

  /// Appends a thinking delta when it belongs to the active live turn (`threadId` and optional `nodeId`).
  void appendThinking(String threadId, String delta, {String? nodeId}) {
    final turn = value;
    if (turn == null || turn.threadId != threadId || delta.isEmpty) return;
    if (nodeId != null && nodeId.isNotEmpty && turn.nodeId != nodeId) return;
    _pendingThinkingBuf.write(delta);
    _schedule();
  }

  bool get _pacingActive =>
      shouldPace() &&
      !SchedulerBinding
          .instance
          .platformDispatcher
          .accessibilityFeatures
          .disableAnimations;

  void _schedule() {
    if (!_pacingActive && _effectiveMinInterval == Duration.zero) {
      // Unpaced mode (Reduce motion / instant): Rust FFI already coalesces deltas per 16 ms
      // frame, so publish immediately when no reading pace or throttle is active.
      flush();
      return;
    }
    // Paced, scroll-throttled, and low-memory modes lock strictly to Flutter's VSync frame
    // callback (zero raw `Timer` beat-frequency drift against display refresh).
    _frameCallbackId ??= SchedulerBinding.instance.scheduleFrameCallback(
      _onVsyncFrame,
    );
  }

  void _flushPendingBuffers(LiveTurn turn) {
    final hadThinking = _pendingThinkingBuf.isNotEmpty;
    if (_pendingTextBuf.isNotEmpty) {
      _publishTextSegment(_pendingTextBuf.toString());
      _pendingTextBuf.clear();
    }
    if (hadThinking) {
      _publishThinkingSegment(_pendingThinkingBuf.toString());
      _pendingThinkingBuf.clear();
    }
    value = turn.copyWith(
      text: _publishedTextBuf.toString(),
      thinking: _publishedThinkingBuf.toString(),
      textWordCount: _textWordCount,
      thinkingWordCount: _thinkingWordCount,
      thinkingStartedAtMs:
          turn.thinkingStartedAtMs ??
          (hadThinking ? DateTime.now().millisecondsSinceEpoch : null),
    );
  }

  /// Publishes buffered deltas now.
  void flush() {
    _stopFrameCallback();
    final turn = value;
    if (turn == null ||
        (_pendingTextBuf.isEmpty && _pendingThinkingBuf.isEmpty)) {
      return;
    }
    _flushPendingBuffers(turn);
  }

  void _onVsyncFrame(Duration timestamp) {
    _frameCallbackId = null;
    final turn = value;
    if (turn == null ||
        (_pendingTextBuf.isEmpty && _pendingThinkingBuf.isEmpty)) {
      _lastFrame = null;
      return;
    }
    final interval = _effectiveMinInterval;
    if (interval > Duration.zero && _lastPublishFrame != null) {
      if (timestamp - _lastPublishFrame! < interval) {
        _frameCallbackId = SchedulerBinding.instance.scheduleFrameCallback(
          _onVsyncFrame,
        );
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
    final pendingText = _pendingTextBuf.toString();
    final pendingThinking = _pendingThinkingBuf.toString();
    final (paced, textCarry) = _paced(pendingText, _carryText, seconds);
    final (pacedThinking, thinkCarry) = _paced(
      pendingThinking,
      _carryThinking,
      seconds,
    );
    final textCount = wholeUnits(pendingText, paced);
    final thinkCount = wholeUnits(pendingThinking, pacedThinking);
    _carryText = textCarry;
    _carryThinking = thinkCarry;
    if (textCount > 0 || thinkCount > 0) {
      _lastPublishFrame = timestamp;
      if (textCount > 0) {
        _publishTextSegment(pendingText.substring(0, textCount));
        _pendingTextBuf.clear();
        if (textCount < pendingText.length) {
          _pendingTextBuf.write(pendingText.substring(textCount));
        }
      }
      if (thinkCount > 0) {
        _publishThinkingSegment(pendingThinking.substring(0, thinkCount));
        _pendingThinkingBuf.clear();
        if (thinkCount < pendingThinking.length) {
          _pendingThinkingBuf.write(pendingThinking.substring(thinkCount));
        }
      }
      value = turn.copyWith(
        text: _publishedTextBuf.toString(),
        thinking: _publishedThinkingBuf.toString(),
        textWordCount: _textWordCount,
        thinkingWordCount: _thinkingWordCount,
        thinkingStartedAtMs:
            turn.thinkingStartedAtMs ??
            (thinkCount > 0 ? DateTime.now().millisecondsSinceEpoch : null),
      );
    }
    if (_pendingTextBuf.isEmpty && _pendingThinkingBuf.isEmpty) {
      _lastFrame = null;
      return;
    }
    _frameCallbackId = SchedulerBinding.instance.scheduleFrameCallback(
      _onVsyncFrame,
    );
  }

  /// How many waiting UTF-16 units to reveal this frame, and the fractional carry: a steady
  /// [paceCharsPerSecond], plus an elastic share of anything beyond [elasticThreshold].
  static (int, double) _paced(String pending, double carry, double seconds) {
    if (pending.isEmpty) return (0, 0);
    final excess = pending.length > elasticThreshold
        ? pending.length - elasticThreshold
        : 0;
    final exact =
        carry +
        paceCharsPerSecond * seconds +
        excess * (seconds / catchUpSeconds).clamp(0.0, 1.0);
    final count = StreamingFrameScheduler.safeUtf16SliceEnd(
      pending,
      exact.floor(),
    );
    return (count, count >= pending.length ? 0 : exact - exact.floor());
  }

  void _stopFrameCallback() {
    final id = _frameCallbackId;
    if (id != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    }
    _frameCallbackId = null;
    _lastFrame = null;
    _lastPublishFrame = null;
    _carryText = 0;
    _carryThinking = 0;
  }

  void _dropPending() {
    _stopFrameCallback();
    _pendingTextBuf.clear();
    _pendingThinkingBuf.clear();
  }

  /// Ends the live turn (the committed node replaces it in the feed).
  void clear() {
    _dropPending();
    _resetPublished();
    if (value != null) value = null;
  }

  @override
  void dispose() {
    _dropPending();
    super.dispose();
  }
}
