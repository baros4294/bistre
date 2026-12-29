import 'package:test/test.dart';

import 'lint_test_harness.dart';

void main() {
  test('requires technical: true or textDirection on technical Settings inputs while allowing prose fields', () {
    final collector = analyzeLintSource('''
Widget buildSettings(dynamic l10n, dynamic c, dynamic f) {
  return Column(
    children: [
      SettingsInputActionBar(placeholder: l10n.t(L10nKey.skillsLinkPlaceholder), actionLabel: '', controller: c, focusNode: f, onSubmit: () {}),
      SettingsLabeledInput(label: l10n.t(L10nKey.automationsScheduleLabel), placeholder: '', controller: c, focusNode: f, onSubmitted: () {}),
      SettingsInputRow(label: l10n.t(L10nKey.providerFieldBaseUrl), placeholder: l10n.t(L10nKey.placeholderServerUrl), controller: c, focusNode: f, technical: false),
      SettingsInputRow(label: l10n.t(L10nKey.providerFieldApiKey), placeholder: '', controller: c, focusNode: f, technical: true),
      SettingsInputActionBar(placeholder: l10n.t(L10nKey.providerImportPlaceholder), actionLabel: '', controller: c, focusNode: f, textDirection: TextDirection.ltr, onSubmit: () {}),
      SettingsInputRow(label: l10n.t(L10nKey.providerFieldName), placeholder: l10n.t(L10nKey.providerFieldNamePlaceholder), controller: c, focusNode: f),
      SettingsLabeledInput(label: l10n.t(L10nKey.automationsPromptLabel), placeholder: '', controller: c, focusNode: f, onSubmitted: () {}),
    ],
  );
}
''');
    expect(collector.technicalInputs, hasLength(3));
  });

  test('forbids multi-word hardcoded string literals in showBistreConfirmDialog message and semanticsLabel', () {
    final collector = analyzeLintSource('''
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
    expect(collector.hardcodedUiStrings, hasLength(3));
  });

  test('forbids gratuitous gradients, heavy/raw BoxShadow glows, nested bordered boxes, and decorative emoji while allowing approved shaders and tokens', () {
    final bad = analyzeLintSource('''
Widget buildSlop(dynamic theme) {
  return Column(
    children: [
      // 1. BoxDecoration gradient (2 hits: BoxDecoration + LinearGradient)
      DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(colors: [theme.bgCanvas, theme.bgSurface]),
        ),
      ),
      // 2. RadialGradient & SweepGradient (2 hits)
      RadialGradient(colors: []),
      SweepGradient(colors: []),
      // 3. Heavy blurRadius > 16 (1 hit)
      BoxShadow(color: theme.accentBrass, blurRadius: 24),
      // 4. Excessive spreadRadius > 4 (1 hit)
      BoxShadow(color: theme.accentBrass, blurRadius: 8, spreadRadius: 6),
      // 5. Raw hardcoded Color in BoxShadow (1 hit)
      BoxShadow(color: Color(0xFF00FFAA), blurRadius: 8),
      // 6. Direct nested bordered DecoratedBox (1 hit)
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
      // 7. Direct nested bordered FolioSurface (1 hit)
      FolioSurface(
        child: FolioSurface(child: SizedBox()),
      ),
      // 8. Decorative emoji in UI strings (2 hits)
      Text('Launch \\u{1F680}'),
      Text('Sparkle \\u{2728} \$theme'),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_chrome.dart');
    expect(bad.aiSlopChrome, hasLength(11));

    final good = analyzeLintSource('''
Widget buildClean(dynamic theme) {
  return Column(
    children: [
      // Allowed: subtle theme-token BoxShadow within blur <= 16, spread <= 4
      BoxShadow(color: theme.accentBrass.withValues(alpha: 0.16), blurRadius: 8, spreadRadius: 1.5),
      // Allowed: outer bordered FolioSurface with borderless inner FolioSurface
      FolioSurface(
        child: FolioSurface(bordered: false, child: SizedBox()),
      ),
      // Allowed: plain ASCII/punctuation text
      Text('Verified status: 100%'),
    ],
  );
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/clean_chrome.dart');
    expect(good.aiSlopChrome, isEmpty);

    final allowedShader = analyzeLintSource('''
final g = LinearGradient(colors: []);
''', filePath: '/repo/apps/bistre_app/lib/design/motion/scroll_edge_fade.dart');
    expect(allowedShader.aiSlopChrome, isEmpty);

    final allowedTokenShadow = analyzeLintSource(
      '''
final s = BoxShadow(color: Color(0xFF19120D), blurRadius: 28, spreadRadius: 6);
''',
      filePath:
          '/repo/apps/bistre_app/lib/design/theme/bistre_decorations.dart',
    );
    expect(allowedTokenShadow.aiSlopChrome, isEmpty);
  });

  test('forbids aggressive red Color literals and Colors.red outside critical/destructive semantic tokens', () {
    final bad = analyzeLintSource('''
Widget buildBadButton() {
  final primaryBg = const Color(0xFFEF4444);
  final badgeColor = Color.fromARGB(255, 220, 38, 38);
  final accent = Color.fromRGBO(255, 59, 48, 1.0);
  final fromRed = Color.from(alpha: 1.0, red: 0.94, green: 0.27, blue: 0.27);
  final dot = Colors.red;
  final chip = Colors.redAccent;
  return SizedBox(key: ValueKey([primaryBg, badgeColor, accent, fromRed, dot, chip]));
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_red.dart');
    expect(bad.nonCriticalReds, hasLength(6));

    final good = analyzeLintSource('''
class ThemeTokens {
  static const statusErr = Color(0xFFDC2626);
  static const dangerFill = Color(0xFFEF4444);
  static const destructiveAction = Colors.red;
  static const criticalBanner = Color(0xFFFF0000);
  static const accentWax = Color(0xFF8E291A);
  static const deepWax = Color(0xFF7D2D1B);
  static const warmAmber = Color(0xFFE5965A);
  static const warmFrom = Color.from(alpha: 1.0, red: 0.56, green: 0.16, blue: 0.10);
  static const transparent = Color(0x00000000);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/good_colors.dart');
    expect(good.nonCriticalReds, isEmpty);

    final allowedSpectrum = analyzeLintSource('''
class BistreHsv {
  static List<Color> hueSpectrumColors() => const <Color>[
    Color(0xFFFF0000),
    Color(0xFFFFFF00),
  ];
}
''', filePath: '/repo/apps/bistre_app/lib/design/theme/bistre_theme.dart');
    expect(allowedSpectrum.nonCriticalReds, isEmpty);
  });

  test('bistre_forbid_ai_slop_chrome rejects standalone >1.5dp or colorized left/start blockquote borders while allowing rounded-rectangle paired colorized blockquotes and neutral hairlines', () {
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
    expect(bad.aiSlopChrome, hasLength(4));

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
    expect(good.aiSlopChrome, isEmpty);
  });

  test('Guard 6: bans Chip/ActionChip/ChoiceChip, IntrinsicHeight/Width in ListView/SliverList, and non-tabular numeric telemetry Text', () {
    final badChips = analyzeLintSource('''
Widget buildChips() {
  return Column(children: [
    Chip(label: Text('A')),
    ActionChip(label: Text('B'), onPressed: () {}),
    ChoiceChip(label: Text('C'), selected: true),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/settings/bad_chips.dart');
    expect(badChips.horizontalExtensibleChips, hasLength(3));

    final badListIntrinsic = analyzeLintSource('''
Widget buildLists() {
  return Column(children: [
    ListView(children: [IntrinsicHeight(child: Row())]),
    SliverList(delegate: SliverChildBuilderDelegate((_, __) => IntrinsicWidth(child: Row()))),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/bad_list.dart');
    expect(badListIntrinsic.perfSlopWidgets, hasLength(2));

    final badTelemetry = analyzeLintSource('''
Widget buildTelemetry(int tokens, int latencyMs, double pct) {
  return Column(children: [
    Text('\$tokens tok'),
    Text('\$latencyMs ms', style: TextStyle(fontSize: 12)),
    Text('\$pct%', style: TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
    Text('Plain prose label'),
  ]);
}
''', filePath: '/repo/apps/bistre_app/lib/features/chat/telemetry.dart');
    expect(badTelemetry.tabularTelemetry, hasLength(2));
  });
}
