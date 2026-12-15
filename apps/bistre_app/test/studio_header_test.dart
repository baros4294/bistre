import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  testWidgets('the Studio button is always in the desktop header', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    final semantics = tester.ensureSemantics();
    await tester.pump();
    final studio = find.bySemanticsLabel(shell.t(L10nKey.studioTitle));
    expect(studio, findsOneWidget, reason: 'reachable with no run active');
    expect(
      find.bySemanticsLabel(RegExp('Chat notes|Ghi chú')),
      findsNothing,
      reason: 'Chat notes were removed',
    );
    await tester.tap(studio);
    await tester.pumpAndSettle();
    expect(shell.controller.studioPaneOpen, isTrue);
    semantics.dispose();
  });

  testWidgets('Studio renders collapsible Sources section with empty state', (
    tester,
  ) async {
    final shell = await ShellHarness.pump(tester);
    shell.controller.toggleStudioPane();
    await tester.pumpAndSettle();
    final sourcesHeader = find.text(shell.t(L10nKey.studioTabSources));
    expect(sourcesHeader, findsOneWidget);
    await tester.tap(sourcesHeader);
    await tester.pumpAndSettle();
    expect(find.text(shell.t(L10nKey.studioSourcesEmpty)), findsOneWidget);
  });
}
