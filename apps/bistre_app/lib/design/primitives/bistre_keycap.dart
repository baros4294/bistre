import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../layout/fuzzy_search.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'ink_text.dart';
import 'ink_text_style.dart';

const Set<String> _kSingleKeyShortcuts = <String>{
  'esc',
  'escape',
  'enter',
  'return',
  'tab',
  'space',
  'del',
  'delete',
  'backspace',
  'home',
  'end',
  'pgup',
  'pgdn',
  '↑',
  '↓',
  '←',
  '→',
  '/',
  '?',
};

const Set<String> _kModifierTokens = <String>{
  'ctrl',
  'control',
  'cmd',
  'command',
  'meta',
  'alt',
  'option',
  'shift',
};

final RegExp _kFunctionKeyPattern = RegExp(r'^f([1-9]|1[0-2])$');
final RegExp _kTrailingParenPattern = RegExp(r'^(.*?)\s*\(([^()]+)\)\s*$');

List<String> _splitShortcutTokens(String raw) => raw
    .split('+')
    .map((t) => t.trim())
    .where((t) => t.isNotEmpty)
    .toList(growable: false);

/// Formats a `+`-separated keyboard shortcut chord with consistent
/// platform-aware modifier notation (`Cmd`/`Option` on macOS, `Ctrl`/`Alt`
/// elsewhere).
String formatShortcutCombo(String combo, {TargetPlatform? platform}) {
  final isMac = (platform ?? defaultTargetPlatform) == TargetPlatform.macOS;
  return _splitShortcutTokens(combo)
      .map((token) => _normalizeShortcutToken(token, isMac: isMac))
      .join('+');
}

String _normalizeShortcutToken(String token, {required bool isMac}) {
  final lower = token.toLowerCase();
  return switch (lower) {
    'ctrl' || 'control' => isMac ? 'Cmd' : 'Ctrl',
    'cmd' || 'command' || 'meta' => isMac ? 'Cmd' : 'Ctrl',
    'alt' || 'option' => isMac ? 'Option' : 'Alt',
    'shift' => 'Shift',
    'esc' || 'escape' => 'Esc',
    'enter' || 'return' => 'Enter',
    'tab' => 'Tab',
    'space' => 'Space',
    'home' => 'Home',
    'end' => 'End',
    _ when token.length == 1 => token.toUpperCase(),
    _ when _kFunctionKeyPattern.hasMatch(lower) => token.toUpperCase(),
    _ => token,
  };
}

bool _looksLikeShortcutChord(String raw) {
  final tokens = _splitShortcutTokens(raw);
  if (tokens.isEmpty) return false;
  if (tokens.length == 1) {
    final lower = tokens.first.toLowerCase();
    return _kSingleKeyShortcuts.contains(lower) ||
        _kFunctionKeyPattern.hasMatch(lower);
  }
  if (!_kModifierTokens.contains(tokens.first.toLowerCase())) return false;
  return tokens.every((t) => t.length <= 10 && !t.contains(' '));
}

/// Splits a tooltip formatted as `"Label (Ctrl+K)"` into its label and
/// shortcut chord when the parenthesized suffix is a valid keyboard shortcut.
({String label, String shortcut}) splitShortcutHint(String message) {
  final match = _kTrailingParenPattern.firstMatch(message.trim());
  if (match == null) return (label: message, shortcut: '');
  final label = (match.group(1) ?? '').trim();
  final candidate = (match.group(2) ?? '').trim();
  if (label.isEmpty || !_looksLikeShortcutChord(candidate)) {
    return (label: message, shortcut: '');
  }
  return (label: label, shortcut: candidate);
}

/// Single engraved keyboard keycap rendered in crisp tabular Inter typography
/// with a subtle architectural hairline bevel lip and optional GPU-composited live highlight.
class BistreKeycap extends StatefulWidget {
  const BistreKeycap({
    super.key,
    required this.label,
    this.highlighted = false,
    this.compact = true,
    this.reduceMotionOverride = false,
  });

  final String label;
  final bool highlighted;
  final bool compact;
  final bool reduceMotionOverride;

  @override
  State<BistreKeycap> createState() => _BistreKeycapState();
}

class _BistreKeycapState extends State<BistreKeycap>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
    value: widget.highlighted ? 1.0 : 0.0,
  );
  late final Animation<double> _scale = Tween<double>(
    begin: 1.0,
    end: 1.02,
  ).animate(CurvedAnimation(parent: _controller, curve: BistreMotion.easeOut));

  void _syncHighlight({required bool animate}) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduce || !animate) {
      _controller
        ..stop()
        ..value = widget.highlighted ? 1.0 : 0.0;
    } else if (widget.highlighted) {
      _controller.forward().ignore();
    } else {
      _controller.reverse().ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _syncHighlight(animate: false);
    }
  }

  @override
  void didUpdateWidget(covariant BistreKeycap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.highlighted != widget.highlighted ||
        oldWidget.reduceMotionOverride != widget.reduceMotionOverride) {
      _syncHighlight(animate: oldWidget.highlighted != widget.highlighted);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hi = widget.highlighted;
    final reduced = theme.reducedEffects;

    final Color fill;
    final Color border;
    final Color ink;
    if (reduced) {
      fill = hi ? theme.accentWax : theme.bgElevated;
      border = theme.borderControl;
      ink = hi ? theme.onAccentWax : theme.inkPrimary;
    } else if (hi) {
      fill = BistreHsv.blendOver(
        theme.accentBrass.withValues(alpha: theme.isDark ? 0.22 : 0.13),
        theme.bgElevated,
      );
      border = theme.accentBrass.withValues(alpha: theme.isDark ? 0.72 : 0.55);
      ink = BistreAccentOption.readableInk(theme.accentBrass, <Color>[
        fill,
      ], theme.inkPrimary);
    } else {
      fill = theme.isDark
          ? theme.recessedSurfaceOn(theme.bgElevated, darkDepth: 0.24)
          : theme.bgElevated;
      border = theme.borderHairline;
      ink = BistreAccentOption.readableInk(theme.inkSecondary, <Color>[
        fill,
      ], theme.inkPrimary);
    }

    final pad = widget.compact
        ? const EdgeInsetsDirectional.symmetric(horizontal: 6.0, vertical: 2.0)
        : const EdgeInsetsDirectional.symmetric(horizontal: 7.5, vertical: 2.5);

    final topFaceGradient = reduced
        ? null
        : LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: theme.isDark
                ? <Color>[
                    Color.lerp(fill, const Color(0xFF473B30), 0.36)!,
                    fill,
                    Color.lerp(fill, const Color(0xFF17130F), 0.28)!,
                  ]
                : <Color>[
                    Color.lerp(fill, const Color(0xFFFFFFFF), 0.80)!,
                    fill,
                    Color.lerp(fill, const Color(0xFFE4D8C5), 0.38)!,
                  ],
            stops: const <double>[0.0, 0.45, 1.0],
          );

    final cap = ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: widget.compact ? 21 : 25,
        minHeight: widget.compact ? 20 : 22,
      ),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: reduced ? fill : null,
          gradient: topFaceGradient,
          shape: RoundedSuperellipseBorder(
            borderRadius: BistreRadius.chip,
            side: BorderSide(color: border, width: reduced ? 1.5 : 1.0),
          ),
          shadows: keycapBevelShadows(theme, highlighted: hi),
        ),
        child: Padding(
          padding: pad,
          child: Center(
            widthFactor: 1.0,
            heightFactor: 1.0,
            child: InkText(
              widget.label,
              role: InkTextRole.kbdKey,
              color: ink,
              tabularFigures: true,
              textDirection: TextDirection.ltr,
              singleLine: true,
            ),
          ),
        ),
      ),
    );

    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      return cap;
    }
    return RepaintBoundary(
      child: ScaleTransition(scale: _scale, child: cap),
    );
  }
}

/// Renders a `+`-separated shortcut chord as engraved [BistreKeycap] glyphs.
/// Highlights the entire chord when [highlighted] is true, or individual keycaps
/// whose label matches tokens in [query] (diacritic- and alias-tolerant).
class BistreKeycapGroup extends StatelessWidget {
  const BistreKeycapGroup({
    super.key,
    required this.combo,
    this.highlighted = false,
    this.query = '',
    this.compact = true,
    this.wrap = false,
    this.reduceMotionOverride = false,
  });

  final String combo;
  final bool highlighted;
  final String query;
  final bool compact;
  final bool wrap;
  final bool reduceMotionOverride;

  static const Map<String, List<String>> _kAliases = <String, List<String>>{
    '↑': <String>['up', 'arrowup'],
    '↓': <String>['down', 'arrowdown'],
    'esc': <String>['escape'],
    'enter': <String>['return'],
    'ctrl': <String>['control', 'cmd', 'command'],
  };

  static bool tokenMatchesQuery(String token, String query) {
    final trimmed = normalizeFuzzyText(query.trim());
    if (trimmed.isEmpty) return false;
    final key = normalizeFuzzyText(token.trim());
    if (key.isEmpty) return false;
    final aliases = _kAliases[key] ?? const <String>[];
    for (final part in trimmed.split(RegExp(r'[\s+]+'))) {
      if (part.isEmpty) continue;
      if (key == part || (part.length >= 2 && key.contains(part))) {
        return true;
      }
      for (final alias in aliases) {
        if (alias == part || (part.length >= 2 && alias.contains(part))) {
          return true;
        }
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = _splitShortcutTokens(formatShortcutCombo(combo));
    if (tokens.isEmpty) return const SizedBox.shrink();
    final caps = <Widget>[
      for (final token in tokens)
        BistreKeycap(
          label: token,
          highlighted: highlighted || tokenMatchesQuery(token, query),
          compact: compact,
          reduceMotionOverride: reduceMotionOverride,
        ),
    ];
    return Directionality(
      textDirection: TextDirection.ltr,
      child: wrap
          ? Wrap(
              spacing: 4,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: caps,
            )
          : Row(mainAxisSize: MainAxisSize.min, spacing: 4, children: caps),
    );
  }
}
