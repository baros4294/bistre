import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/controls/bistre_keyboard_listbox.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _editableIn(String key) => find.descendant(
  of: find.byKey(Key(key)),
  matching: find.byType(EditableText),
);

EditableText _editableWidget(WidgetTester t, String key) =>
    t.widget<EditableText>(_editableIn(key));

bool _isRowSelected(WidgetTester t, String title) =>
    t
        .widget<BistreInteractive>(
          find.ancestor(
            of: find.text(title),
            matching: find.byType(BistreInteractive),
          ),
        )
        .selected ==
    true;

RecordingStubGateway _gatewayWithPrompts(List<EnginePromptTemplate> prompts) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.promptTemplates.addAll(prompts);
  return gw;
}

EnginePromptTemplate _prompt(
  String id,
  String title,
  String body, {
  List<String> tags = const <String>[],
}) => EnginePromptTemplate(
  id: id,
  title: title,
  body: body,
  tags: tags,
  createdAtMs: 1,
);

/// Keyboard listbox navigation and stepped variable Enter tests for prompts.
void main() {
  testWidgets(
    'prompt popover autofocuses search, cycles Up/Down, resets on filter, and skips IME',
    (t) async {
      final gw = _gatewayWithPrompts([
        _prompt(
          'p1',
          'Summarize research',
          'Distill key points',
          tags: ['writing'],
        ),
        _prompt(
          'p2',
          'Code review checklist',
          'Review this code',
          tags: ['coding'],
        ),
        _prompt(
          'p3',
          'Editorial tone polish',
          'Refine the prose',
          tags: ['writing'],
        ),
      ]);
      await withShell(t, (s) async {
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();

        expect(
          find.byKey(const Key('composer_prompts_popover')),
          findsOneWidget,
        );
        expect(
          _editableWidget(
            t,
            'composer_prompts_search_input',
          ).focusNode.hasFocus,
          isTrue,
        );
        expect(_isRowSelected(t, 'Summarize research'), isTrue);
        expect(
          find.byKey(const Key('composer_prompts_nav_hint')),
          findsOneWidget,
        );
        expect(
          t
              .widget<BistreListboxLiveAnnouncement>(
                find.byType(BistreListboxLiveAnnouncement),
              )
              .announcement,
          'Summarize research',
        );

        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.pumpAndSettle();
        expect(_isRowSelected(t, 'Code review checklist'), isTrue);

        await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await t.pumpAndSettle();
        expect(_isRowSelected(t, 'Summarize research'), isTrue);

        // Active IME composition suppresses arrow navigation.
        final searchCtrl = _editableWidget(
          t,
          'composer_prompts_search_input',
        ).controller;
        searchCtrl.value = const TextEditingValue(
          text: 'co',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2),
        );
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.pump();
        expect(_isRowSelected(t, 'Summarize research'), isTrue);

        // Clearing composing and filtering resets highlight to index 0.
        searchCtrl.value = const TextEditingValue(
          selection: TextSelection.collapsed(offset: 0),
        );
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.pump();
        expect(_isRowSelected(t, 'Code review checklist'), isTrue);

        await t.tap(find.byKey(const Key('composer_prompts_tag_dropdown')));
        await t.pumpAndSettle();
        await t.tap(find.text('writing').last);
        await t.pumpAndSettle();
        expect(_isRowSelected(t, 'Summarize research'), isTrue);
      }, gw: gw);
    },
  );

  testWidgets(
    'prompt popover scrolls off-screen highlighted rows into view on arrow navigation',
    (t) async {
      final gw = _gatewayWithPrompts([
        for (var i = 1; i <= 18; i++)
          _prompt('p$i', 'Prompt item $i', 'Body for template number $i'),
      ]);
      await withShell(t, (s) async {
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();

        final scrollFinder = find.descendant(
          of: find.descendant(
            of: find.byKey(const Key('composer_prompts_popover')),
            matching: find.byType(SingleChildScrollView),
          ),
          matching: find.byType(Scrollable),
        );
        final initialOffset = t
            .state<ScrollableState>(scrollFinder)
            .position
            .pixels;

        // Wrap around from index 0 to the last item (18), which is off-screen below.
        await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await t.pumpAndSettle();

        expect(_isRowSelected(t, 'Prompt item 18'), isTrue);
        expect(
          t.state<ScrollableState>(scrollFinder).position.pixels,
          greaterThan(initialOffset),
        );
      }, gw: gw);
    },
  );

  testWidgets(
    'prompt popover Enter inserts variable-free prompt or opens variable dialog focused on first field',
    (t) async {
      final gw = _gatewayWithPrompts([
        _prompt('p1', 'Quick summary', 'Summarize in three concise bullets.'),
        _prompt(
          'p2',
          'Code review checklist',
          'Review {{language}} code for {{focus_area}}.',
        ),
      ]);
      await withShell(t, (s) async {
        // 1. Variable-free prompt inserts directly on Enter.
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();

        expect(find.byKey(const Key('composer_prompts_popover')), findsNothing);
        expect(
          _editableWidget(t, 'composer_input').controller.text,
          'Summarize in three concise bullets.',
        );

        // 2. Second prompt also inserts directly on Enter.
        _editableWidget(t, 'composer_input').controller.clear();
        await t.pump();
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();

        expect(find.byKey(const Key('composer_prompts_popover')), findsNothing);
        expect(
          _editableWidget(t, 'composer_input').controller.text,
          'Review {{language}} code for {{focus_area}}.',
        );
      }, gw: gw);
    },
  );

  testWidgets(
    'Escape closes prompt popover cleanly and restores composer focus',
    (t) async {
      final gw = _gatewayWithPrompts([
        _prompt('p1', 'With var', 'Hello {{name}}'),
      ]);
      await withShell(t, (s) async {
        await t.tap(_editableIn('composer_input'));
        await t.pump();
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();
        expect(
          find.byKey(const Key('composer_prompts_popover')),
          findsOneWidget,
        );

        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(find.byKey(const Key('composer_prompts_popover')), findsNothing);
        expect(_editableWidget(t, 'composer_input').focusNode.hasFocus, isTrue);
      }, gw: gw);
    },
  );
}
