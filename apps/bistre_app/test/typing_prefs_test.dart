import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

/// Settings > Appearance: Enter-sends works at once, and legacy text-size prefs load cleanly.
Finder _composer() => find.byType(EditableText).last;

void main() {
  testWidgets('with Enter-sends off, Enter adds a line and Ctrl+Enter sends', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    final ctrl = shell.controller;
    await ctrl.updateSettings(
      ctrl.settings.copyWith(sendOnEnter: false),
      quiet: true,
    );
    await tester.pumpAndSettle();
    await tester.tap(_composer());
    await tester.enterText(_composer(), 'first line');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 300));
    expect(shell.gateway.callsTo('sendAndStreamReply'), isEmpty);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 300));
    expect(shell.gateway.callsTo('sendAndStreamReply'), hasLength(1));
    await tester.pump(const Duration(seconds: 9));
  });

  testWidgets(
    'legacy textSizePercent and codeTextPercent keys are ignored and redundant preset rows are absent',
    (tester) async {
      final parsed = UiDisplayPrefs.fromJson(const <String, Object?>{
        'textSizePercent': 130,
        'codeTextPercent': 115,
        'followWhileStreaming': false,
      });
      expect(parsed.followWhileStreaming, isFalse);

      final shell = await ShellHarness.pump(tester);
      shell.controller.openSettings(SettingsTab.appearance);
      await tester.pumpAndSettle();
      expect(find.text('90%'), findsNothing);
      expect(find.text('115%'), findsNothing);
      expect(find.text('130%'), findsNothing);
      final fontSize = find.text(shell.t(L10nKey.settingsAppearanceFontSize));
      await scrollSettingsTo(tester, fontSize);
      expect(fontSize, findsOneWidget);
      final enterSends = find.text(
        shell.t(L10nKey.settingsAppearanceEnterSends),
      );
      await scrollSettingsTo(tester, enterSends);
      expect(enterSends, findsOneWidget);
    },
  );
}
