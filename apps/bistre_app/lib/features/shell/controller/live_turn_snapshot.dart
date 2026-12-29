part of 'live_turn_notifier.dart';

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

class _LiveChannel {
  final ChunkedPendingQueue pending = ChunkedPendingQueue();
  final ChunkedTextAccumulator published = ChunkedTextAccumulator();
  int version = 0, wordCount = 0;
  bool inWord = false;
  double carry = 0;

  bool get hasPending => pending.isNotEmpty;

  void resetPublished() {
    published.reset();
    version = 0;
    wordCount = 0;
    inWord = false;
  }

  void clearPending() {
    pending.clear();
    carry = 0;
  }

  bool publish(String segment) {
    if (segment.isEmpty) return false;
    published.append(segment);
    version++;
    final next = _advanceWordCount(wordCount, inWord, segment);
    wordCount = next.$1;
    inWord = next.$2;
    return true;
  }

  bool flushPending() => hasPending && publish(pending.takeAll());

  bool revealPaced(double seconds) {
    final (paced, nextCarry) = LiveTurnNotifier._pacedLen(
      pending.length,
      carry,
      seconds,
    );
    carry = nextCarry;
    return publish(
      pending.takeExact(
        safeUtf16Length(paced, pending.length, pending.codeUnitAt),
      ),
    );
  }
}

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
  bool get hasText => textLength > 0;
  bool get hasThinking => thinkingLength > 0;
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
