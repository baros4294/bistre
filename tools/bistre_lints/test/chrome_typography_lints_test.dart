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
}
