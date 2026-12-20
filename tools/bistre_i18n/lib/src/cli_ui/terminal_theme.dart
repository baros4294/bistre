import 'dart:io';

/// Terminal color capability level after applying `NO_COLOR`, `TERM`, and TTY checks.
enum ColorMode { truecolor, ansi16, none }

/// Terminal glyph set (`unicode` box/check marks vs pure `ascii` fallbacks).
enum GlyphMode { unicode, ascii }

/// Single named color token shared with `tools/cli_ui/tokens.json`.
class PaletteToken {
  const PaletteToken({
    required this.name,
    required this.hex,
    required this.r,
    required this.g,
    required this.b,
    required this.ansi16,
  });

  final String name;
  final String hex;
  final int r;
  final int g;
  final int b;
  final int ansi16;
}

/// Warm Editorial Bistre terminal palette mirrored 1:1 from `tools/cli_ui/tokens.json`.
class BistrePalette {
  const BistrePalette._();

  static const PaletteToken accent = PaletteToken(
    name: 'accent',
    hex: '#D4945A',
    r: 212,
    g: 148,
    b: 90,
    ansi16: 33,
  );
  static const PaletteToken accentSoft = PaletteToken(
    name: 'accentSoft',
    hex: '#E6C39A',
    r: 230,
    g: 195,
    b: 154,
    ansi16: 93,
  );
  static const PaletteToken success = PaletteToken(
    name: 'success',
    hex: '#7EB88A',
    r: 126,
    g: 184,
    b: 138,
    ansi16: 32,
  );
  static const PaletteToken error = PaletteToken(
    name: 'error',
    hex: '#D96B52',
    r: 217,
    g: 107,
    b: 82,
    ansi16: 31,
  );
  static const PaletteToken warning = PaletteToken(
    name: 'warning',
    hex: '#E0B054',
    r: 224,
    g: 176,
    b: 84,
    ansi16: 33,
  );
  static const PaletteToken muted = PaletteToken(
    name: 'muted',
    hex: '#8C857B',
    r: 140,
    g: 133,
    b: 123,
    ansi16: 90,
  );
  static const PaletteToken border = PaletteToken(
    name: 'border',
    hex: '#5C5349',
    r: 92,
    g: 83,
    b: 73,
    ansi16: 90,
  );
  static const PaletteToken text = PaletteToken(
    name: 'text',
    hex: '#EAE3D9',
    r: 234,
    g: 227,
    b: 217,
    ansi16: 37,
  );

  static const Map<String, PaletteToken> all = <String, PaletteToken>{
    'accent': accent,
    'accentSoft': accentSoft,
    'success': success,
    'error': error,
    'warning': warning,
    'muted': muted,
    'border': border,
    'text': text,
  };
}

/// Shared layout constants mirrored 1:1 from `tools/cli_ui/tokens.json`.
class BistreLayoutTokens {
  const BistreLayoutTokens._();

  static const int defaultWidth = 78;
  static const int minCardWidth = 52;
  static const int maxCardWidth = 96;
  static const int snippetContextLines = 1;
  static const int defaultMaxViolations = 25;
  static const int slowCheckThresholdMs = 3000;
  static const int barWidth = 16;
}

/// Complete glyph table for Unicode or ASCII rendering (Unicode encoded via `\uXXXX`).
class TerminalGlyphs {
  const TerminalGlyphs({
    required this.pass,
    required this.fail,
    required this.warn,
    required this.skip,
    required this.pointer,
    required this.topLeft,
    required this.topRight,
    required this.bottomLeft,
    required this.bottomRight,
    required this.horizontal,
    required this.vertical,
    required this.teeRight,
    required this.teeLeft,
    required this.barFill,
    required this.barEmpty,
    required this.caret,
    required this.spinner,
  });

  final String pass;
  final String fail;
  final String warn;
  final String skip;
  final String pointer;
  final String topLeft;
  final String topRight;
  final String bottomLeft;
  final String bottomRight;
  final String horizontal;
  final String vertical;
  final String teeRight;
  final String teeLeft;
  final String barFill;
  final String barEmpty;
  final String caret;
  final List<String> spinner;

  static const TerminalGlyphs unicode = TerminalGlyphs(
    pass: '\u2713',
    fail: '\u2717',
    warn: '\u25B2',
    skip: '\u25CB',
    pointer: '\u25B8',
    topLeft: '\u256D',
    topRight: '\u256E',
    bottomLeft: '\u2570',
    bottomRight: '\u256F',
    horizontal: '\u2500',
    vertical: '\u2502',
    teeRight: '\u251C',
    teeLeft: '\u2524',
    barFill: '\u2588',
    barEmpty: '\u2591',
    caret: '^',
    spinner: <String>['\u25D0', '\u25D3', '\u25D1', '\u25D2'],
  );

  static const TerminalGlyphs ascii = TerminalGlyphs(
    pass: '[ok]',
    fail: '[fail]',
    warn: '[warn]',
    skip: '[skip]',
    pointer: '>',
    topLeft: '+',
    topRight: '+',
    bottomLeft: '+',
    bottomRight: '+',
    horizontal: '-',
    vertical: '|',
    teeRight: '+',
    teeLeft: '+',
    barFill: '#',
    barEmpty: '-',
    caret: '^',
    spinner: <String>['-', r'\', '|', '/'],
  );

  Map<String, Object> toMap() => <String, Object>{
    'pass': pass,
    'fail': fail,
    'warn': warn,
    'skip': skip,
    'pointer': pointer,
    'topLeft': topLeft,
    'topRight': topRight,
    'bottomLeft': bottomLeft,
    'bottomRight': bottomRight,
    'horizontal': horizontal,
    'vertical': vertical,
    'teeRight': teeRight,
    'teeLeft': teeLeft,
    'barFill': barFill,
    'barEmpty': barEmpty,
    'caret': caret,
    'spinner': spinner,
  };
}

/// Auto-detected (and test-injectable) terminal rendering capabilities.
class TerminalCapabilities {
  const TerminalCapabilities({
    required this.colorMode,
    required this.glyphMode,
    required this.hyperlinks,
    required this.isTty,
    required this.verbose,
    required this.width,
  });

  final ColorMode colorMode;
  final GlyphMode glyphMode;
  final bool hyperlinks;
  final bool isTty;
  final bool verbose;
  final int width;

  static const Set<String> _truecolorTermPrograms = <String>{
    'wezterm',
    'iterm.app',
    'vscode',
    'ghostty',
    'kitty',
    'alacritty',
  };

  /// Detects capabilities from [env], [hasTerminal], and [terminalColumns].
  factory TerminalCapabilities.detect({
    Map<String, String>? env,
    bool? hasTerminal,
    int? terminalColumns,
    bool? forceVerbose,
    bool? isWindows,
  }) {
    final e = env ?? Platform.environment;
    final tty = hasTerminal ?? stdout.hasTerminal;
    final windows = isWindows ?? Platform.isWindows;
    final noColor = (e['NO_COLOR'] ?? '').isNotEmpty;
    final term = (e['TERM'] ?? '').trim().toLowerCase();
    final isDumb = term == 'dumb';
    final forceColor =
        !noColor &&
        !isDumb &&
        (_isTruthyFlag(e['FORCE_COLOR']) || _isTruthyFlag(e['CLICOLOR_FORCE']));

    final colorterm = (e['COLORTERM'] ?? '').trim().toLowerCase();
    final termProgram = (e['TERM_PROGRAM'] ?? '').trim().toLowerCase();
    final wtSession = (e['WT_SESSION'] ?? '').trim();
    final supportsTruecolor =
        colorterm.contains('truecolor') ||
        colorterm.contains('24bit') ||
        wtSession.isNotEmpty ||
        _truecolorTermPrograms.contains(termProgram);

    final ColorMode colorMode;
    if (noColor || isDumb) {
      colorMode = ColorMode.none;
    } else if (!tty && !forceColor) {
      colorMode = ColorMode.none;
    } else if (supportsTruecolor) {
      colorMode = ColorMode.truecolor;
    } else {
      colorMode = ColorMode.ansi16;
    }

    final asciiRequested = (e['BISTRE_ASCII'] ?? '').trim() == '1';
    final nonUtf8 = !windows && _isNonUtf8Locale(e);
    final glyphMode =
        (colorMode == ColorMode.none || isDumb || asciiRequested || nonUtf8)
        ? GlyphMode.ascii
        : GlyphMode.unicode;

    final ciVal = (e['CI'] ?? '').trim().toLowerCase();
    final isCi = ciVal == 'true' || ciVal == '1';
    final hyperlinks =
        tty && !noColor && !isCi && !isDumb && colorMode != ColorMode.none;

    final verbose = forceVerbose ?? ((e['BISTRE_VERBOSE'] ?? '').trim() == '1');
    final rawCols = terminalColumns ?? _detectColumns(tty);
    final clampedCols = rawCols.clamp(
      BistreLayoutTokens.minCardWidth,
      BistreLayoutTokens.maxCardWidth,
    );

    return TerminalCapabilities(
      colorMode: colorMode,
      glyphMode: glyphMode,
      hyperlinks: hyperlinks,
      isTty: tty,
      verbose: verbose,
      width: clampedCols,
    );
  }

  static bool _isTruthyFlag(String? value) {
    final trimmed = (value ?? '').trim();
    return trimmed.isNotEmpty && trimmed != '0';
  }

  static bool _isNonUtf8Locale(Map<String, String> env) {
    final locale = (env['LC_ALL'] ?? env['LC_CTYPE'] ?? env['LANG'] ?? '')
        .trim()
        .toLowerCase();
    if (locale.isEmpty) return false;
    return !locale.contains('utf');
  }

  static int _detectColumns(bool tty) {
    if (!tty) return BistreLayoutTokens.defaultWidth;
    try {
      final cols = stdout.terminalColumns;
      return cols > 0 ? cols : BistreLayoutTokens.defaultWidth;
    } on StdoutException {
      return BistreLayoutTokens.defaultWidth;
    }
  }
}

/// ANSI styling, visible-width accounting, OSC-8 hyperlinks, and duration formatting.
class TerminalStyle {
  TerminalStyle(this.caps)
    : glyphs = caps.glyphMode == GlyphMode.unicode
          ? TerminalGlyphs.unicode
          : TerminalGlyphs.ascii;

  final TerminalCapabilities caps;
  final TerminalGlyphs glyphs;

  static const String _esc = '\x1b';
  static const String _reset = '\x1b[0m';
  static final RegExp _osc8Re = RegExp(r'\x1b\]8;;[^\x1b\x07]*(?:\x1b\\|\x07)');
  static final RegExp _csiRe = RegExp(r'\x1b\[[0-9;]*[A-Za-z]');

  /// Wraps [text] with ANSI styling according to [caps.colorMode].
  String paint(
    String text,
    PaletteToken token, {
    bool bold = false,
    bool dim = false,
  }) {
    if (text.isEmpty || caps.colorMode == ColorMode.none) return text;
    final prefix = StringBuffer('$_esc[');
    if (bold) prefix.write('1;');
    if (dim) prefix.write('2;');
    if (caps.colorMode == ColorMode.truecolor) {
      prefix.write('38;2;${token.r};${token.g};${token.b}m');
    } else {
      prefix.write('${token.ansi16}m');
    }
    return '$prefix$text$_reset';
  }

  String bold(String text) => caps.colorMode == ColorMode.none || text.isEmpty
      ? text
      : '$_esc[1m$text$_reset';

  String dim(String text) => caps.colorMode == ColorMode.none || text.isEmpty
      ? text
      : '$_esc[2m$text$_reset';

  String pill(String label, PaletteToken token) =>
      paint('[$label]', token, bold: true);

  /// Formats an OSC-8 clickable `file:///` link when supported, or plain [displayLabel].
  String fileLink(String displayLabel, String absolutePath) {
    if (!caps.hyperlinks || absolutePath.isEmpty) return displayLabel;
    final normalized = absolutePath.replaceAll('\\', '/');
    final prefixed = normalized.startsWith('/') ? normalized : '/$normalized';
    final encoded = Uri.encodeFull(prefixed);
    return '$_esc]8;;file://$encoded$_esc\\$displayLabel$_esc]8;;$_esc\\';
  }

  /// Strips ANSI CSI and OSC-8 escape sequences for exact visible column width checks.
  static String stripAnsi(String input) =>
      input.replaceAll(_osc8Re, '').replaceAll(_csiRe, '');

  /// Counts visible terminal columns (runes after stripping ANSI/OSC-8 escapes).
  static int visibleLength(String input) => stripAnsi(input).runes.length;

  /// Pads [input] on the right using visible width rather than raw string length.
  String padRightVisible(String input, int targetWidth) {
    final pad = targetWidth - visibleLength(input);
    return pad <= 0 ? input : '$input${' ' * pad}';
  }

  /// Pads [input] on the left using visible width rather than raw string length.
  String padLeftVisible(String input, int targetWidth) {
    final pad = targetWidth - visibleLength(input);
    return pad <= 0 ? input : '${' ' * pad}$input';
  }

  /// Truncates plain text to at most [maxChars] columns with `...`.
  static String truncatePlain(String input, int maxChars) {
    if (maxChars <= 0) return '';
    if (input.length <= maxChars) return input;
    if (maxChars <= 3) return input.substring(0, maxChars);
    return '${input.substring(0, maxChars - 3)}...';
  }

  /// Formats milliseconds cleanly as `42ms`, `1.24s`, or `1m 14s`.
  static String formatDuration(int ms) {
    if (ms < 0) return '0ms';
    if (ms < 1000) return '${ms}ms';
    if (ms < 60000) return '${(ms / 1000.0).toStringAsFixed(2)}s';
    final totalSec = ms ~/ 1000;
    final mins = totalSec ~/ 60;
    final secs = totalSec % 60;
    return '${mins}m ${secs}s';
  }

  /// Renders a compact ratio gauge bar (`width` cells) in Unicode or ASCII.
  String renderGaugeBar(
    double ratio, {
    int width = BistreLayoutTokens.barWidth,
    PaletteToken? fillToken,
  }) {
    final clamped = ratio.isNaN ? 0.0 : ratio.clamp(0.0, 1.0);
    final filled = (clamped * width).round().clamp(0, width);
    final empty = width - filled;
    final fillStr = paint(
      glyphs.barFill * filled,
      fillToken ?? BistrePalette.accent,
    );
    final emptyStr = paint(glyphs.barEmpty * empty, BistrePalette.border);
    return '$fillStr$emptyStr';
  }
}
