import 'package:test/test.dart';

import 'lint_test_harness.dart';

void main() {
  test('bans hardcoded UI strings in confirm dialogs, semanticsLabel', () {
    final res = analyzeLintSource('''
Future<void> checkStrings(dynamic ctx, dynamic l10n, String name, int done, int total, String profile, String summary, String? opt) async {
  await showBistreConfirmDialog(
    ctx,
    title: l10n.t(L10nKey.title),
    message: 'Remove this API key from \$name?',
    confirmLabel: l10n.t(L10nKey.ok),
    cancelLabel: l10n.t(L10nKey.cancel),
  );
  await showBistreConfirmDialog(
    ctx,
    title: l10n.t(L10nKey.title),
    message: l10n.t(L10nKey.msg, {'name': name}),
    confirmLabel: l10n.t(L10nKey.ok),
    cancelLabel: l10n.t(L10nKey.cancel),
  );
  BistreInteractive(semanticsLabel: 'Work tasks: \$done of \$total done');
  BistreIconButton(semanticsLabel: opt ?? 'Close settings panel');
  BistreIconButton(semanticsLabel: '');
  BistreIconButton(semanticsLabel: 'settings');
  BistreIconButton(semanticsLabel: '\$profile · \$summary');
  BistreIconButton(semanticsLabel: l10n.t(L10nKey.close));
  BistreIconButton(semanticsLabel: l10n?.t(L10nKey.copy) ?? 'Copy CSV');
}
''');
    expect(res.byRule('bistre_forbid_hardcoded_ui_strings'), hasLength(3));
  });

  test('bans gradients, heavy BoxShadow glows, nested boxes, emoji with specific diagnostics', () {
    final bad = analyzeLintSource('''
Widget buildSlop(dynamic theme) {
  return Column(
    children: [
      DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(colors: [theme.bgCanvas, theme.bgSurface]),
        ),
      ),
      RadialGradient(colors: []),
      SweepGradient(colors: []),
      BoxShadow(color: theme.accentBrass, blurRadius: 24),
      BoxShadow(color: theme.accentBrass, blurRadius: 8, spreadRadius: 6),
      BoxShadow(color: Color(0xFF00FFAA), blurRadius: 8),
      DecoratedBox(
        decoration: BoxDecoration(border: Border.all(color: theme.borderHairline)),
        child: Padding(
          padding: EdgeInsetsDirectional.all(8),
          child: DecoratedBox(
            decoration: BoxDecoration(border: Border.all(color: theme.borderHairline)),
            child: SizedBox(),
          ),
        ),
      ),
      FolioSurface(
        child: FolioSurface(child: SizedBox()),
      ),
      Text('Launch \\u{1F680}'),
      Text('Sparkle \\u{2728} \$theme'),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_chrome.dart');
    final hits = bad.byRule('bistre_forbid_ai_slop_chrome');
    expect(hits, hasLength(11));
    expect(
      hits.map((v) => v.code.message),
      containsAll(<Matcher>[
        startsWith('Gratuitous UI gradient:'),
        startsWith('Heavy or raw BoxShadow glow:'),
        startsWith('Nested bordered box-in-box:'),
        startsWith('Decorative emoji in UI copy:'),
      ]),
    );

    final good = analyzeLintSource('''
Widget buildClean(dynamic theme) {
  return Column(
    children: [
      BoxShadow(color: theme.accentBrass.withValues(alpha: 0.16), blurRadius: 8, spreadRadius: 1.5),
      FolioSurface(
        child: FolioSurface(bordered: false, child: SizedBox()),
      ),
      Text('Verified status: 100%'),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/clean_chrome.dart');
    expect(good.byRule('bistre_forbid_ai_slop_chrome'), isEmpty);

    final allowedShader = analyzeLintSource('''
final g = LinearGradient(colors: []);
''', filePath: '/repo/apps/bistre_app/lib/design/motion/scroll_edge_fade.dart');
    expect(allowedShader.byRule('bistre_forbid_ai_slop_chrome'), isEmpty);

    final allowedTokenShadow = analyzeLintSource(
      '''
final s = BoxShadow(color: Color(0xFF19120D), blurRadius: 28, spreadRadius: 6);
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/theme/bistre_decorations.dart',
    );
    expect(allowedTokenShadow.byRule('bistre_forbid_ai_slop_chrome'), isEmpty);
  });

  test(
    'bans aggressive red literals including false-substring identifiers',
    () {
      final bad = analyzeLintSource('''
Widget buildBadButton() {
  final primaryBg = const Color(0xFFEF4444);
  final badgeColor = Color.fromARGB(255, 220, 38, 38);
  final accent = Color.fromRGBO(255, 59, 48, 1.0);
  final fromRed = Color.from(alpha: 1.0, red: 0.94, green: 0.27, blue: 0.27);
  final preferredColor = const Color(0xFFEF4444);
  final deferredFill = const Color(0xFFDC2626);
  final overrideTint = const Color(0xFFEF4444);
  final terracotta = const Color(0xFFEF4444);
  return SizedBox(key: ValueKey([
    primaryBg,
    badgeColor,
    accent,
    fromRed,
    preferredColor,
    deferredFill,
    overrideTint,
    terracotta,
  ]));
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_red.dart');
      expect(bad.byRule('bistre_forbid_non_critical_red'), hasLength(8));

      final good = analyzeLintSource('''
class ThemeTokens {
  static const statusErr = Color(0xFFDC2626);
  static const dangerFill = Color(0xFFEF4444);
  static const destructiveAction = Color(0xFFDC2626);
  static const criticalBanner = Color(0xFFFF0000);
  static const errorSurface = Color(0xFFDC2626);
  static const accentWax = Color(0xFF8E291A);
  static const deepWax = Color(0xFF7D2D1B);
  static const warmAmber = Color(0xFFE5965A);
  static const warmFrom = Color.from(alpha: 1.0, red: 0.56, green: 0.16, blue: 0.10);
  static const transparent = Color(0x00000000);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_colors.dart');
      expect(good.byRule('bistre_forbid_non_critical_red'), isEmpty);

      final allowedSpectrum = analyzeLintSource('''
class BistreHsv {
  static List<Color> hueSpectrumColors() => const <Color>[
    Color(0xFFFF0000),
    Color(0xFFFFFF00),
  ];
}
''', filePath: '/repo/apps/bistre_app/lib/design/theme/bistre_theme.dart');
      expect(allowedSpectrum.byRule('bistre_forbid_non_critical_red'), isEmpty);
    },
  );

  test('blocks standalone colorized left-border blockquote bars', () {
    final bad = analyzeLintSource('''
Widget buildBad(dynamic theme, bool hc) {
  return ClipRRect(
    borderRadius: BorderRadius.circular(10),
    child: Column(children: [
      DecoratedBox(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: c, width: 2.5)),
        ),
        child: Text('standalone quote inside outer column'),
      ),
      DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.zero,
          border: BorderDirectional(start: BorderSide(color: c, width: hc ? 3 : 2)),
        ),
        child: Text('zero-radius callout'),
      ),
      ClipRRect(
        borderRadius: BorderRadius.zero,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: theme.accentBrass)),
          ),
          child: Text('zero-radius clip accent quote'),
        ),
      ),
      DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(color: theme.statusWarn.withValues(alpha: 0.65), width: 1.5),
          ),
        ),
        child: Text('start-only status callout'),
      ),
    ]),
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_quote.dart');
    final hits = bad.byRule('bistre_forbid_ai_slop_chrome');
    expect(hits, hasLength(4));
    expect(
      hits.every(
        (v) =>
            v.code.message.startsWith('Standalone colorized left-border bar:'),
      ),
      isTrue,
    );

    final good = analyzeLintSource('''
Widget buildGood(dynamic theme) {
  return Column(children: [
    DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.borderHairline),
      ),
      child: Text('rounded callout'),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        border: Border(left: BorderSide(color: theme.accentBrass, width: 3)),
      ),
      child: Text('colorized blockquote with same-box rounded corners'),
    ),
    ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: BorderDirectional(
            start: BorderSide(color: theme.statusWarn, width: 3),
          ),
        ),
        child: Text('colorized blockquote wrapped in ClipRRect'),
      ),
    ),
    Container(
      decoration: BoxDecoration(
        borderRadius: BistreRadius.card,
        color: theme.bgSurface,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: theme.accentWax, width: 2.5)),
        ),
        child: Text('colorized blockquote wrapped in rounded Container'),
      ),
    ),
    DecoratedBox(
      decoration: BoxDecoration(
        border: BorderDirectional(start: BorderSide(color: theme.borderHairline, width: 1.5)),
      ),
      child: Text('neutral hairline divider'),
    ),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_quote.dart');
    expect(good.byRule('bistre_forbid_ai_slop_chrome'), isEmpty);
  });
}
