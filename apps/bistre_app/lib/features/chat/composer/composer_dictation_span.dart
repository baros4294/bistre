part of 'folio_composer.dart';

/// Text controller that renders an active unfinalized dictation partial span
/// with subtle soot-and-sepia composing styling without touching OS IME ranges.
class ComposerTextEditingController extends TextEditingController {
  TextRange _dictationPartialRange = TextRange.empty;

  /// Character range of the currently live unfinalized dictation partial span.
  TextRange get dictationPartialRange => _dictationPartialRange;

  void setDictationPartialRange(TextRange range) {
    if (_dictationPartialRange == range) return;
    _dictationPartialRange = range;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final range = _dictationPartialRange;
    final raw = text;
    if (!range.isValid ||
        range.isCollapsed ||
        isImeComposing(value) ||
        range.start < 0 ||
        range.end > raw.length) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final theme = BistreTheme.of(context);
    final partialStyle = (style ?? const TextStyle()).copyWith(
      color: theme.reducedEffects ? theme.inkSecondary : theme.inkMuted,
      fontStyle: FontStyle.italic,
      decoration: TextDecoration.underline,
      decorationStyle: TextDecorationStyle.dotted,
      decorationColor: theme.reducedEffects
          ? theme.borderControl
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.65 : 0.55),
    );
    return TextSpan(
      style: style,
      children: <InlineSpan>[
        if (range.start > 0) TextSpan(text: raw.substring(0, range.start)),
        TextSpan(
          text: raw.substring(range.start, range.end),
          style: partialStyle,
        ),
        if (range.end < raw.length) TextSpan(text: raw.substring(range.end)),
      ],
    );
  }
}

/// Tracks and mutates an uncommitted live dictation partial span inside a
/// [ComposerTextEditingController] without corrupting surrounding draft text.
class ComposerDictationSpan {
  ComposerDictationSpan({
    required FolioController controller,
    required ComposerTextEditingController textController,
    required bool Function() isMounted,
    required void Function(String) onFallbackAppend,
    required void Function(String) onTextChanged,
  }) : _controller = controller,
       _textController = textController,
       _isMounted = isMounted,
       _onFallbackAppend = onFallbackAppend,
       _onTextChanged = onTextChanged;

  final FolioController _controller;
  final ComposerTextEditingController _textController;
  final bool Function() _isMounted;
  final void Function(String) _onFallbackAppend;
  final void Function(String) _onTextChanged;

  int _sessionId = 0;
  int _start = -1;
  int _length = 0;
  String _leadingSep = '';
  String _trailingSep = '';
  bool _applying = false;

  bool get isApplying => _applying;
  bool get hasSpan => _start >= 0;

  void clear() {
    _start = -1;
    _length = 0;
    _leadingSep = '';
    _trailingSep = '';
    _textController.setDictationPartialRange(TextRange.empty);
  }

  static bool _isBoundarySpace(String s, int index) {
    final code = s.codeUnitAt(index);
    return code == 0x20 || code == 0x0A || code == 0x0D || code == 0x09;
  }

  void applyPartial(String rawPartial) {
    final partial = rawPartial.trim();
    if (partial.isEmpty ||
        !_isMounted() ||
        isImeComposing(_textController.value)) {
      return;
    }
    final cur = _textController.text;
    var start = _start;
    var end = start + _length;
    if (start < 0 || end > cur.length) {
      final sel = _textController.selection;
      start = sel.isValid ? sel.end.clamp(0, cur.length) : cur.length;
      end = start;
      _leadingSep = start > 0 && !_isBoundarySpace(cur, start - 1) ? ' ' : '';
      _trailingSep = end < cur.length && !_isBoundarySpace(cur, end) ? ' ' : '';
    }
    final inserted = '$_leadingSep$partial$_trailingSep';
    final next = cur.replaceRange(start, end, inserted);
    final wordStart = start + _leadingSep.length;
    final wordEnd = wordStart + partial.length;
    _start = start;
    _length = inserted.length;
    _applying = true;
    try {
      _textController
        ..setDictationPartialRange(TextRange(start: wordStart, end: wordEnd))
        ..value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: wordEnd),
        );
    } finally {
      _applying = false;
    }
  }

  void commit(String rawText) {
    final clean = rawText.trim();
    if (clean.isEmpty ||
        !_isMounted() ||
        isImeComposing(_textController.value)) {
      revert();
      return;
    }
    if (!hasSpan) {
      _onFallbackAppend(clean);
      return;
    }
    final cur = _textController.text;
    final start = _start;
    final end = start + _length;
    final leading = _leadingSep;
    final trailing = _trailingSep;
    _start = -1;
    _length = 0;
    _leadingSep = '';
    _trailingSep = '';
    if (start < 0 || end > cur.length) {
      _textController.setDictationPartialRange(TextRange.empty);
      _onFallbackAppend(clean);
      return;
    }
    final inserted = '$leading$clean$trailing';
    final next = cur.replaceRange(start, end, inserted);
    final caret = start + leading.length + clean.length;
    _textController
      ..setDictationPartialRange(TextRange.empty)
      ..value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: caret),
      );
    _onTextChanged(next);
  }

  void revert() {
    if (!hasSpan) return;
    final cur = _textController.text;
    final start = _start;
    final end = start + _length;
    _start = -1;
    _length = 0;
    _leadingSep = '';
    _trailingSep = '';
    if (!_isMounted() || start < 0 || end > cur.length) {
      _textController.setDictationPartialRange(TextRange.empty);
      return;
    }
    final restored = cur.replaceRange(start, end, '');
    _applying = true;
    try {
      _textController
        ..setDictationPartialRange(TextRange.empty)
        ..value = TextEditingValue(
          text: restored,
          selection: TextSelection.collapsed(offset: start),
        );
    } finally {
      _applying = false;
    }
    _onTextChanged(restored);
  }

  Future<void> dictate() async {
    if (_controller.voiceController.dictatingActive) {
      await _controller.voiceController.stopDictation();
      return;
    }
    final threadId = _controller.activeThread?.id;
    final epoch = _controller.draftEpoch;
    final sessionId = ++_sessionId;
    var insertedAny = false;
    bool canApply() =>
        sessionId == _sessionId &&
        canApplyAsyncComposerInsert(
          _controller,
          _textController,
          _isMounted,
          threadId,
          epoch,
          requireEmpty: false,
        );
    final text = await _controller.voiceController.dictateVoiceOnce(
      onPartial: (partial) {
        if (canApply()) applyPartial(partial);
      },
      onCommitChunk: (delta) {
        if (!canApply()) {
          if (sessionId == _sessionId) revert();
          return;
        }
        insertedAny = true;
        commit(delta);
      },
      onCancel: () {
        if (sessionId == _sessionId) revert();
      },
    );
    if (!insertedAny && text != null && canApply()) {
      insertedAny = true;
      commit(text);
    }
    if (!insertedAny && sessionId == _sessionId) revert();
  }
}
