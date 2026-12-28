import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../../chat/feed/streaming_frame_scheduler.dart';

export '../../chat/feed/streaming_frame_scheduler.dart' show LiveTextRope;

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
    String text = '',
    String thinking = '',
    this.textWordCount,
    this.thinkingWordCount,
    this.thinkingStartedAtMs,
    this.runStartedAtMs,
    this.textVersion = 0,
    this.thinkingVersion = 0,
    this.textRope,
    this.thinkingRope,
  }) : _text = text,
       _thinking = thinking;

  final String threadId, nodeId, _text, _thinking;
  final int textVersion, thinkingVersion;
  final LiveTextRope? textRope, thinkingRope;

  String get text => textRope?.text ?? _text;
  String get thinking => thinkingRope?.text ?? _thinking;
  bool get hasText => (textRope?.isNotEmpty ?? false) || _text.isNotEmpty;
  bool get hasThinking =>
      (thinkingRope?.isNotEmpty ?? false) || _thinking.isNotEmpty;
  int get textLength => textRope?.length ?? _text.length;
  int get thinkingLength => thinkingRope?.length ?? _thinking.length;

  /// Precomputed whitespace-delimited word counts maintained incrementally by [LiveTurnNotifier]
  /// so streaming UI status bars never rescan the full buffer every 16 ms frame.
  final int? textWordCount, thinkingWordCount, thinkingStartedAtMs;

  /// Wall-clock start of the outer run (preserved across multi-step tool hops).
  final int? runStartedAtMs;

  int get resolvedTextWordCount => textWordCount ?? countLiveTurnWords(text);

  int get resolvedThinkingWordCount =>
      thinkingWordCount ?? countLiveTurnWords(thinking);

  LiveTurn copyWith({
    String? text,
    String? thinking,
    LiveTextRope? textRope,
    LiveTextRope? thinkingRope,
    int? textVersion,
    int? thinkingVersion,
    int? textWordCount,
    int? thinkingWordCount,
    int? thinkingStartedAtMs,
    int? runStartedAtMs,
  }) => LiveTurn(
    threadId: threadId,
    nodeId: nodeId,
    text: text ?? (textRope != null ? '' : _text),
    thinking: thinking ?? (thinkingRope != null ? '' : _thinking),
    textRope: text != null ? null : (textRope ?? this.textRope),
    thinkingRope: thinking != null ? null : (thinkingRope ?? this.thinkingRope),
    textVersion: textVersion ?? this.textVersion,
    thinkingVersion: thinkingVersion ?? this.thinkingVersion,
    textWordCount:
        textWordCount ??
        (text == null && textRope == null ? this.textWordCount : null),
    thinkingWordCount:
        thinkingWordCount ??
        (thinking == null && thinkingRope == null
            ? this.thinkingWordCount
            : null),
    thinkingStartedAtMs: thinkingStartedAtMs ?? this.thinkingStartedAtMs,
    runStartedAtMs: runStartedAtMs ?? this.runStartedAtMs,
  );
}

/// Leaf-only streaming state (`docs/DESIGN.md` §8).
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

  final ChunkedPendingQueue _pendingTextBuf = ChunkedPendingQueue();
  final ChunkedPendingQueue _pendingThinkingBuf = ChunkedPendingQueue();
  final ChunkedTextAccumulator _publishedText = ChunkedTextAccumulator();
  final ChunkedTextAccumulator _publishedThinking = ChunkedTextAccumulator();
  int _textVersion = 0, _thinkingVersion = 0, _textWordCount = 0;
  int _thinkingWordCount = 0;
  bool _textInWord = false, _thinkingInWord = false;
  int? _frameCallbackId;
  Duration? _lastFrame;
  Duration? _lastPublishFrame;
  double _carryText = 0, _carryThinking = 0;

  static bool _never() => false;

  void _resetPublished() {
    _publishedText.reset();
    _publishedThinking.reset();
    _textVersion = 0;
    _thinkingVersion = 0;
    _textWordCount = 0;
    _textInWord = false;
    _thinkingWordCount = 0;
    _thinkingInWord = false;
  }

  void _publishTextSegment(String segment) {
    if (segment.isEmpty) return;
    _publishedText.append(segment);
    _textVersion++;
    final (words, inWord) = _advanceWordCount(
      _textWordCount,
      _textInWord,
      segment,
    );
    _textWordCount = words;
    _textInWord = inWord;
  }

  void _publishThinkingSegment(String segment) {
    if (segment.isEmpty) return;
    _publishedThinking.append(segment);
    _thinkingVersion++;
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

  void _publishSnapshot(
    LiveTurn turn, {
    required bool hadText,
    required bool hadThinking,
    bool? markThinking,
    int? thinkingStartedAtMs,
  }) {
    value = turn.copyWith(
      textRope: hadText ? _publishedText.snapshot() : turn.textRope,
      thinkingRope: hadThinking
          ? _publishedThinking.snapshot()
          : turn.thinkingRope,
      textVersion: _textVersion,
      thinkingVersion: _thinkingVersion,
      textWordCount: _textWordCount,
      thinkingWordCount: _thinkingWordCount,
      thinkingStartedAtMs:
          thinkingStartedAtMs ??
          turn.thinkingStartedAtMs ??
          ((markThinking ?? hadThinking)
              ? DateTime.now().millisecondsSinceEpoch
              : null),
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
    _publishSnapshot(
      turn,
      hadText: true,
      hadThinking: true,
      markThinking: thinking.isNotEmpty,
      thinkingStartedAtMs: thinkingStartedAtMs,
    );
  }

  /// Appends a text delta when it belongs to the active live turn (`threadId` and optional `nodeId`).
  void appendText(String threadId, String delta, {String? nodeId}) {
    final turn = value;
    if (turn == null || turn.threadId != threadId || delta.isEmpty) return;
    if (nodeId != null &&
        nodeId.isNotEmpty &&
        turn.nodeId.isNotEmpty &&
        turn.nodeId != nodeId) {
      return;
    }
    _pendingTextBuf.write(delta);
    _schedule();
  }

  /// Appends a thinking delta when it belongs to the active live turn (`threadId` and optional `nodeId`).
  void appendThinking(String threadId, String delta, {String? nodeId}) {
    final turn = value;
    if (turn == null || turn.threadId != threadId || delta.isEmpty) return;
    if (nodeId != null &&
        nodeId.isNotEmpty &&
        turn.nodeId.isNotEmpty &&
        turn.nodeId != nodeId) {
      return;
    }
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
    if (!coalescePerVsync &&
        !shouldPace() &&
        _effectiveMinInterval == Duration.zero) {
      // Unpaced synchronous mode (pure unit tests without SchedulerBinding).
      flush();
      return;
    }
    // Paced, vsync-coalesced, reduce-motion, scroll-throttled, and low-memory modes
    // lock strictly to Flutter's VSync frame callback (zero intra-frame redundant rebuilds).
    _frameCallbackId ??= SchedulerBinding.instance.scheduleFrameCallback(
      _onVsyncFrame,
    );
  }

  void _flushPendingBuffers(LiveTurn turn) {
    final hadText = _pendingTextBuf.isNotEmpty;
    final hadThinking = _pendingThinkingBuf.isNotEmpty;
    if (hadText) _publishTextSegment(_pendingTextBuf.takeAll());
    if (hadThinking) _publishThinkingSegment(_pendingThinkingBuf.takeAll());
    _publishSnapshot(turn, hadText: hadText, hadThinking: hadThinking);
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

  void _commitRevealed(
    Duration timestamp,
    LiveTurn turn,
    String textSeg,
    String thinkSeg,
  ) {
    _lastPublishFrame = timestamp;
    if (textSeg.isNotEmpty) _publishTextSegment(textSeg);
    if (thinkSeg.isNotEmpty) _publishThinkingSegment(thinkSeg);
    _publishSnapshot(
      turn,
      hadText: textSeg.isNotEmpty,
      hadThinking: thinkSeg.isNotEmpty,
    );
  }

  void _revealFrame(Duration timestamp, LiveTurn turn) {
    final last = _lastFrame;
    final seconds = last == null
        ? 1 / 60
        : ((timestamp - last).inMicroseconds / 1e6).clamp(0.0, 0.1);
    _lastFrame = timestamp;
    final (paced, textCarry) = _pacedLen(
      _pendingTextBuf.length,
      _carryText,
      seconds,
    );
    final (pacedThinking, thinkCarry) = _pacedLen(
      _pendingThinkingBuf.length,
      _carryThinking,
      seconds,
    );
    _carryText = textCarry;
    _carryThinking = thinkCarry;
    final textSeg = _takeSafe(_pendingTextBuf, paced);
    final thinkSeg = _takeSafe(_pendingThinkingBuf, pacedThinking);
    if (textSeg.isNotEmpty || thinkSeg.isNotEmpty) {
      _commitRevealed(timestamp, turn, textSeg, thinkSeg);
    }
    if (_pendingTextBuf.isEmpty && _pendingThinkingBuf.isEmpty) {
      _lastFrame = null;
      return;
    }
    _frameCallbackId = SchedulerBinding.instance.scheduleFrameCallback(
      _onVsyncFrame,
    );
  }

  static String _takeSafe(ChunkedPendingQueue q, int paced) =>
      q.takeExact(safeUtf16Length(paced, q.length, q.codeUnitAt));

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
