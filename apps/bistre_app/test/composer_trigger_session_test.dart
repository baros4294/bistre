import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/action_stream.dart'
    show debugOnQueryActionStream;
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart'
    show ComposerTriggerMenu, replaceComposerMentionToken;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

EditableText _composerEditable(WidgetTester tester) =>
    tester.widget<EditableText>(
      find.descendant(
        of: find.byKey(const Key('composer_input')),
        matching: find.byType(EditableText),
      ),
    );

void _seedWorkspaceFiles(ShellHarness h, List<(String, bool)> entries) {
  final ts = h.controller.threadStore;
  ts.workspaceEntriesRoot = h.controller.workspaceRootPath.trim();
  ts.workspaceEntries = entries;
  ts.notify();
}

Future<void> _sendKey(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(key);
  await tester.sendKeyUpEvent(key);
  await tester.pump();
}

void main() {
  testWidgets(
    'mid-message Unicode mention replacement preserves trailing text',
    (tester) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      _seedWorkspaceFiles(h, const <(String, bool)>[
        ('báo_cáo.md', false),
        ('日本語/仕様書.md', false),
        ('🚀_notes.md', false),
      ]);

      await tester.tap(find.byKey(const Key('composer_input')));
      await tester.pump();

      final ctrl = _composerEditable(tester).controller;
      const before = 'review @file:báo_cáo before merge';
      const caret = 20; // right after 'review @file:báo_cáo'
      ctrl.value = const TextEditingValue(
        text: before,
        selection: TextSelection.collapsed(offset: caret),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      expect(find.byType(ComposerTriggerMenu), findsOneWidget);
      await _sendKey(tester, LogicalKeyboardKey.enter);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      expect(ctrl.text, 'review @file:báo_cáo.md  before merge');
      expect(
        ctrl.selection,
        const TextSelection.collapsed(offset: 7 + '@file:báo_cáo.md '.length),
      );

      // Direct UTF-16 surrogate-pair mid-message replacement check.
      const emojiText = 'hi 🚀 @file:🚀_notes trailing';
      const emojiCaret = 'hi 🚀 @file:🚀_notes'.length;
      final emojiReplaced = replaceComposerMentionToken(
        emojiText,
        '@file:🚀_notes.md ',
        cursorUtf16: emojiCaret,
      );
      expect(emojiReplaced.text, 'hi 🚀 @file:🚀_notes.md  trailing');
      expect(
        emojiReplaced.cursorOffset,
        'hi 🚀 '.length + '@file:🚀_notes.md '.length,
      );
    },
  );

  testWidgets(
    'trigger menu hover, arrow keys, Enter run zero extra FFI queries',
    (tester) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      _seedWorkspaceFiles(h, <(String, bool)>[
        for (var i = 0; i < 12; i++) ('report_$i.md', false),
      ]);

      var queryCalls = 0;
      debugOnQueryActionStream = () => queryCalls++;
      addTearDown(() => debugOnQueryActionStream = null);

      await tester.tap(find.byKey(const Key('composer_input')));
      await tester.pump();

      final ctrl = _composerEditable(tester).controller;
      ctrl.value = const TextEditingValue(
        text: '@file:report',
        selection: TextSelection.collapsed(offset: 12),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 250));

      expect(find.byType(ComposerTriggerMenu), findsOneWidget);
      expect(queryCalls, 1);

      // Hover over two different candidate rows.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();

      final menuRect = tester.getRect(
        find.byKey(const Key('composer_trigger_list')),
      );
      await mouse.moveTo(Offset(menuRect.center.dx, menuRect.top + 20));
      await tester.pump();
      await mouse.moveTo(Offset(menuRect.center.dx, menuRect.top + 60));
      await tester.pump();
      expect(queryCalls, 1);

      // Navigate with Down, Up, End, Home, Down.
      await _sendKey(tester, LogicalKeyboardKey.arrowDown);
      await _sendKey(tester, LogicalKeyboardKey.arrowUp);
      await _sendKey(tester, LogicalKeyboardKey.end);
      await _sendKey(tester, LogicalKeyboardKey.home);
      await _sendKey(tester, LogicalKeyboardKey.arrowDown);
      expect(queryCalls, 1);

      // Accept highlighted candidate with Enter.
      await _sendKey(tester, LogicalKeyboardKey.enter);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(queryCalls, 1);
      expect(ctrl.text, startsWith('@file:report_'));
      expect(ctrl.selection, TextSelection.collapsed(offset: ctrl.text.length));
    },
  );

  testWidgets(
    'caret movement into earlier mention opens or dismisses trigger menu',
    (tester) async {
      final h = await ShellHarness.pump(tester);
      addTearDown(h.dispose);
      _seedWorkspaceFiles(h, const <(String, bool)>[('báo_cáo.md', false)]);

      await tester.tap(find.byKey(const Key('composer_input')));
      await tester.pump();

      final ctrl = _composerEditable(tester).controller;
      const draft = 'see @file:báo_cáo then continue';
      ctrl.value = const TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ComposerTriggerMenu), findsNothing);

      // Move caret into the earlier '@file:báo_cáo' token (right after 'báo_cáo').
      const insideCaret = 17;
      ctrl.selection = const TextSelection.collapsed(offset: insideCaret);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ComposerTriggerMenu), findsOneWidget);

      // Step right past the space into 'then' to dismiss the menu.
      await _sendKey(tester, LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ComposerTriggerMenu), findsNothing);

      // Step left back into '@file:báo_cáo' to reopen the menu.
      await _sendKey(tester, LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle(const Duration(milliseconds: 250));
      expect(find.byType(ComposerTriggerMenu), findsOneWidget);
    },
  );

  testWidgets('trigger result cache invalidates when workspace entries load', (
    tester,
  ) async {
    final h = await ShellHarness.pump(tester);
    addTearDown(h.dispose);

    await tester.tap(find.byKey(const Key('composer_input')));
    await tester.pump();

    final ctrl = _composerEditable(tester).controller;
    ctrl.value = const TextEditingValue(
      text: '@file:fresh_report',
      selection: TextSelection.collapsed(offset: 18),
    );
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(find.byType(ComposerTriggerMenu), findsNothing);

    _seedWorkspaceFiles(h, const <(String, bool)>[('fresh_report.md', false)]);
    await tester.pumpAndSettle(const Duration(milliseconds: 250));
    expect(find.byType(ComposerTriggerMenu), findsOneWidget);
  });
}
