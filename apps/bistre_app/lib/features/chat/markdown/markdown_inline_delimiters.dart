import 'markdown_inline_parser.dart';
import 'markdown_inline_scan_memo.dart' show MdInlineWorkCounter;

export 'markdown_inline_scan_memo.dart';

/// Doubly-linked token node enabling O(1) emphasis/strikethrough splicing.
sealed class _MdInlineToken {
  _MdInlineToken? prev;
  _MdInlineToken? next;
}

final class _MdNodeToken extends _MdInlineToken {
  _MdNodeToken(this.node);
  final MdInline node;
}

final class _MdDelimToken extends _MdInlineToken {
  _MdDelimToken({
    required this.charCode,
    required this.origLen,
    required this.remaining,
    required this.canOpen,
    required this.canClose,
    required this.pos,
  });

  final int charCode, origLen;
  int remaining;
  final bool canOpen, canClose;
  final int pos;
  _MdDelimToken? prevDelim;
  _MdDelimToken? nextDelim;
}

/// Doubly-linked token and delimiter chain built in O(N) during inline tokenization.
final class MdInlineTokenChain {
  _MdInlineToken? head;
  _MdInlineToken? tail;
  _MdDelimToken? firstDelim;
  _MdDelimToken? lastDelim;
  int _nextDelimPos = 0;

  void addNode(MdInline node) => _append(_MdNodeToken(node));

  void addDelim({
    required int charCode,
    required int origLen,
    required bool canOpen,
    required bool canClose,
  }) {
    final tok = _MdDelimToken(
      charCode: charCode,
      origLen: origLen,
      remaining: origLen,
      canOpen: canOpen,
      canClose: canClose,
      pos: _nextDelimPos++,
    );
    _append(tok);
    if (lastDelim == null) {
      firstDelim = lastDelim = tok;
    } else {
      lastDelim!.nextDelim = tok;
      tok.prevDelim = lastDelim;
      lastDelim = tok;
    }
  }

  void _append(_MdInlineToken tok) {
    if (tail == null) {
      head = tail = tok;
    } else {
      tail!.next = tok;
      tok.prev = tail;
      tail = tok;
    }
  }

  void unlinkToken(_MdInlineToken tok) {
    final p = tok.prev, n = tok.next;
    p != null ? p.next = n : head = n;
    n != null ? n.prev = p : tail = p;
    tok.prev = tok.next = null;
  }

  void unlinkDelim(_MdDelimToken tok) {
    final p = tok.prevDelim, n = tok.nextDelim;
    p != null ? p.nextDelim = n : firstDelim = n;
    n != null ? n.prevDelim = p : lastDelim = p;
    tok.prevDelim = tok.nextDelim = null;
  }
}

/// Linear CommonMark §6.2 delimiter resolver using an 18-slot `openersBottom` table.
List<MdInline> resolveInlineDelimiters(
  MdInlineTokenChain chain,
  MdInlineWorkCounter work,
) {
  final openersBottom = List<int>.filled(18, -1);
  var closer = chain.firstDelim;
  while (closer != null) {
    work.steps++;
    if (!closer.canClose || closer.remaining == 0) {
      closer = closer.nextDelim;
      continue;
    }
    final key = _bottomKey(closer);
    final opener = _findMatchingOpener(closer, openersBottom[key], work);
    if (opener == null) {
      openersBottom[key] = closer.prevDelim?.pos ?? -1;
      final next = closer.nextDelim;
      if (!closer.canOpen) chain.unlinkDelim(closer);
      closer = next;
      continue;
    }
    _applyDelimiterPair(chain, opener, closer, work);
    if (closer.remaining == 0) {
      final next = closer.nextDelim;
      chain.unlinkDelim(closer);
      chain.unlinkToken(closer);
      closer = next;
    }
  }
  return _collectChainNodes(chain.head, work);
}

int _bottomKey(_MdDelimToken closer) {
  final charSlot = closer.charCode == 0x2A
      ? 0
      : (closer.charCode == 0x5F ? 1 : 2);
  return charSlot * 6 + (closer.origLen % 3) * 2 + (closer.canOpen ? 1 : 0);
}

_MdDelimToken? _findMatchingOpener(
  _MdDelimToken closer,
  int bottomPos,
  MdInlineWorkCounter work,
) {
  var cand = closer.prevDelim;
  while (cand != null && cand.pos > bottomPos) {
    work.steps++;
    if (_canPairDelimiters(cand, closer)) return cand;
    cand = cand.prevDelim;
  }
  return null;
}

bool _canPairDelimiters(_MdDelimToken cand, _MdDelimToken closer) {
  if (cand.charCode != closer.charCode ||
      !cand.canOpen ||
      cand.remaining == 0) {
    return false;
  }
  if ((cand.canClose || closer.canOpen) &&
      closer.origLen % 3 != 0 &&
      (cand.origLen + closer.origLen) % 3 == 0) {
    return false;
  }
  if (cand.charCode == 0x7E && (cand.remaining < 2 || closer.remaining < 2)) {
    return false;
  }
  return true;
}

void _applyDelimiterPair(
  MdInlineTokenChain chain,
  _MdDelimToken opener,
  _MdDelimToken closer,
  MdInlineWorkCounter work,
) {
  final useTwo = opener.remaining >= 2 && closer.remaining >= 2;
  final consumed = useTwo ? 2 : 1;
  opener.remaining -= consumed;
  closer.remaining -= consumed;

  final inner = _detachInnerNodes(opener, closer, work);
  opener.nextDelim = closer;
  closer.prevDelim = opener;

  final rep = _MdNodeToken(
    _wrapDelimNodes(opener.charCode, useTwo, mergeAdjacentMdText(inner)),
  );
  opener.next = rep;
  rep
    ..prev = opener
    ..next = closer;
  closer.prev = rep;

  if (opener.remaining == 0) {
    chain
      ..unlinkDelim(opener)
      ..unlinkToken(opener);
  }
}

List<MdInline> _detachInnerNodes(
  _MdDelimToken opener,
  _MdDelimToken closer,
  MdInlineWorkCounter work,
) {
  final inner = <MdInline>[];
  var cur = opener.next;
  while (cur != null && !identical(cur, closer)) {
    work.steps++;
    final nextTok = cur.next;
    if (cur is _MdNodeToken) {
      inner.add(cur.node);
    } else if (cur is _MdDelimToken) {
      if (cur.remaining > 0) {
        inner.add(MdText(String.fromCharCode(cur.charCode) * cur.remaining));
      }
      cur.prevDelim = cur.nextDelim = null;
    }
    cur.prev = cur.next = null;
    cur = nextTok;
  }
  return inner;
}

MdInline _wrapDelimNodes(int charCode, bool useTwo, List<MdInline> merged) =>
    switch ((charCode == 0x7E, useTwo, merged)) {
      (true, _, [final MdStrikethrough s]) => s,
      (true, _, _) => MdStrikethrough(merged),
      (_, true, [final MdStrong s]) => s,
      (_, true, _) => MdStrong(merged),
      (_, _, [final MdEmphasis e]) => e,
      _ => MdEmphasis(merged),
    };

List<MdInline> _collectChainNodes(
  _MdInlineToken? head,
  MdInlineWorkCounter work,
) {
  final result = <MdInline>[];
  for (var cur = head; cur != null; cur = cur.next) {
    work.steps++;
    if (cur is _MdNodeToken) {
      result.add(cur.node);
    } else if (cur is _MdDelimToken && cur.remaining > 0) {
      result.add(MdText(String.fromCharCode(cur.charCode) * cur.remaining));
    }
  }
  return mergeAdjacentMdText(result);
}

/// Coalesces consecutive [MdText] nodes in a single linear pass.
List<MdInline> mergeAdjacentMdText(List<MdInline> nodes) {
  if (nodes.length <= 1) return nodes;
  final out = <MdInline>[];
  StringBuffer? pending;
  for (final n in nodes) {
    if (n is MdText) {
      (pending ??= StringBuffer()).write(n.text);
    } else {
      if (pending != null) {
        out.add(MdText(pending.toString()));
        pending = null;
      }
      out.add(n);
    }
  }
  if (pending != null) out.add(MdText(pending.toString()));
  return out;
}
