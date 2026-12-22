/// Internal or literary words that must never appear in UI copy, in any locale (AGENTS.md §4).
const List<String> bannedUiWords = <String>[
  'Inscribe',
  'Folio',
  'Passage',
  'Author',
  'Parchment',
  'Candlelight',
  'Guided Craft',
  'Unchained',
  'Wax Seal',
  'Quill',
];

/// English technical terms with a plain replacement (`docs/DESIGN.md` §9).
const Map<String, String> plainWordGlossary = <String, String>{
  'base url': 'Server URL',
  'endpoint': 'Server URL',
  'compaction': 'Shorten the conversation',
  'compact context': 'Shorten the conversation',
  'context window': 'Conversation limit',
  'steer': 'Send now',
  'reasoning effort': 'Thinking',
  'auto-retrying': 'Trying again',
  'protocol': 'API format',
  'wire dialect': 'API format',
  'reasoning': 'Thinking',
  'sqlite': 'Local storage',
  'schema': 'Storage format',
  'daemon': 'Background service',
  'stdio': 'Local command',
  'streamable http': 'Web server (HTTP)',
  'run_command': 'Command permission',
  'glob': 'Find files',
  'grep': 'Search files',
  'prefill': 'Starting reply text',
  'subagent': 'Helper',
  'subagents': 'Helpers',
  'fork': 'Branch',
  'mount': 'Choose folder',
  'backoff': 'Trying again',
  'cache read': 'Reused',
  'cache write': 'Saved for reuse',
  'utility requests': 'Background requests',
  'compact': 'Shorten the conversation',
};

final RegExp _reIcuPlaceholderToken = RegExp(
  r'\{[a-zA-Z_][a-zA-Z0-9_]*\s*(?:,|\})',
);

/// Validates [message] against [bannedUiWords] and [plainWordGlossary] across all locales,
/// stripping internal ICU placeholder names like `{schema}` before matching visible copy.
void validatePlainWords(
  String locale,
  String key,
  String message,
  List<String> errors,
) {
  final visible = message.replaceAll(_reIcuPlaceholderToken, ' ');
  for (final word in bannedUiWords) {
    if (RegExp('\\b${RegExp.escape(word)}\\b').hasMatch(visible)) {
      errors.add('[$locale][$key] uses the banned UI word "$word"');
    }
  }
  final lower = visible.toLowerCase();
  plainWordGlossary.forEach((term, plain) {
    if (RegExp('\\b${RegExp.escape(term)}\\b').hasMatch(lower)) {
      errors.add('[$locale][$key] uses "$term"; say "$plain" (DESIGN.md §9)');
    }
  });
}

final RegExp _reIcuPluralHead = RegExp(
  r'\{([a-zA-Z_][a-zA-Z0-9_]*)\s*,\s*plural\s*,',
);

bool _isArabicLocale(String locale) {
  final lower = locale.toLowerCase();
  return lower == 'ar' || lower.startsWith('ar-') || lower.startsWith('ar_');
}

Set<String> _extractPluralSelectors(String body) {
  final selectors = <String>{};
  var i = 0;
  while (i < body.length) {
    while (i < body.length && body[i].trim().isEmpty) {
      i++;
    }
    if (i >= body.length || body[i] == '}') break;
    final selStart = i;
    while (i < body.length &&
        body[i].trim().isNotEmpty &&
        body[i] != '{' &&
        body[i] != '}') {
      i++;
    }
    final sel = body.substring(selStart, i);
    while (i < body.length && body[i].trim().isEmpty) {
      i++;
    }
    if (i < body.length && body[i] == '{') {
      selectors.add(sel);
      i++;
      var depth = 1;
      while (i < body.length && depth > 0) {
        if (body[i] == '{') {
          depth++;
        } else if (body[i] == '}') {
          depth--;
        }
        i++;
      }
    } else if (sel.startsWith('offset:')) {
      continue;
    } else {
      break;
    }
  }
  return selectors;
}

/// Verifies every Arabic (`ar`) ICU plural expression covers all six CLDR categories
/// (`zero`/`=0`, `one`/`=1`, `two`/`=2`, `few`, `many`, and `other`).
void validateArabicPlurals(
  String locale,
  String key,
  String message,
  List<String> errors,
) {
  if (!_isArabicLocale(locale)) return;
  const required = <String, List<String>>{
    'zero': <String>['zero', '=0'],
    'one': <String>['one', '=1'],
    'two': <String>['two', '=2'],
    'few': <String>['few'],
    'many': <String>['many'],
    'other': <String>['other'],
  };
  for (final match in _reIcuPluralHead.allMatches(message)) {
    final variable = match.group(1) ?? '';
    final selectors = _extractPluralSelectors(message.substring(match.end));
    final missing = <String>[
      for (final entry in required.entries)
        if (!entry.value.any(selectors.contains)) entry.key,
    ];
    if (missing.isNotEmpty) {
      errors.add(
        '[$locale][$key] Arabic plural for "{$variable}" missing CLDR categories: ${missing.join(', ')}',
      );
    }
  }
}
