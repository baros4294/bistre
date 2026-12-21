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
};

final RegExp _reIcuPlaceholderToken = RegExp(
  r'\{[a-zA-Z_][a-zA-Z0-9_]*\s*(?:,|\})',
);

/// Validates [message] against [bannedUiWords] (all locales) and [plainWordGlossary] (`en`),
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
  if (locale != 'en') return;
  final lower = visible.toLowerCase();
  plainWordGlossary.forEach((term, plain) {
    if (RegExp('\\b${RegExp.escape(term)}\\b').hasMatch(lower)) {
      errors.add('[$locale][$key] uses "$term"; say "$plain" (DESIGN.md §9)');
    }
  });
}
