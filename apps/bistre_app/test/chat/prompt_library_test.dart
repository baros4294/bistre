import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/features/chat/composer/prompt_template_variables.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

Finder _composerEditable() => find.descendant(
  of: find.byKey(const Key('composer_input')),
  matching: find.byType(EditableText),
);

TextEditingController _composerController(WidgetTester t) =>
    t.widget<EditableText>(_composerEditable()).controller;

void main() {
  test('extractPromptVariables and renderPromptTemplate handle defaults', () {
    const body =
        'Explain {{topic}} to {{audience|general readers}} about {{ topic }}.';
    final vars = extractPromptVariables(body);
    expect(vars.map((v) => v.name).toList(), <String>['topic', 'audience']);
    expect(vars[0].defaultValue, isEmpty);
    expect(vars[1].defaultValue, 'general readers');

    expect(
      renderPromptTemplate(body, const <String, String>{'topic': 'SQLite'}),
      'Explain SQLite to general readers about SQLite.',
    );
    expect(
      renderPromptTemplate(body, const <String, String>{
        'topic': 'WAL',
        'audience': 'engineers',
      }),
      'Explain WAL to engineers about WAL.',
    );
    expect(extractPromptVariables('Plain prompt without vars'), isEmpty);

    const sample = EnginePromptTemplate(
      id: 'p1',
      title: 'Architecture Review',
      body: 'Audit lock contention and tail latency',
      tags: <String>['rust', 'perf'],
    );
    expect(promptMatchesQuery(sample, ''), isTrue);
    expect(promptMatchesQuery(sample, 'arch'), isTrue);
    expect(promptMatchesQuery(sample, 'rust'), isTrue);
    expect(promptMatchesQuery(sample, 'latency'), isTrue);
    expect(promptMatchesQuery(sample, 'python'), isFalse);
  });

  testWidgets('/ slash menu filters prompts and keeps /plan ranked first', (
    t,
  ) async {
    await withShell(t, (s) async {
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Plan Review',
          body: 'Review this architecture plan carefully.',
          tags: <String>['planning'],
        ),
        showSavedToast: false,
      );
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Bug Triage',
          body: 'Find root cause for intermittent timeout.',
          tags: <String>['debug'],
        ),
        showSavedToast: false,
      );

      await t.tap(_composerEditable());
      await t.enterText(_composerEditable(), '/plan');
      await t.pumpAndSettle();

      final menu = t.widget<ComposerTriggerMenu>(
        find.byType(ComposerTriggerMenu),
      );
      expect(menu.items.first.token, '/plan');
      expect(menu.items.any((i) => i.label == 'Plan Review'), isTrue);

      // Filter by tag ('debug') and body ('timeout').
      await t.enterText(_composerEditable(), '/debug');
      await t.pumpAndSettle();
      expect(find.text('Bug Triage'), findsOneWidget);

      await t.enterText(_composerEditable(), '/timeout');
      await t.pumpAndSettle();
      await t.tap(find.text('Bug Triage'));
      await t.pumpAndSettle();

      expect(
        _composerController(t).text,
        'Find root cause for intermittent timeout.',
      );
      final triage = s.controller.userPromptTemplates.firstWhere(
        (p) => p.title == 'Bug Triage',
      );
      expect(triage.usageCount, 1);
      // Draft save runs after the composer debounce timer.
      await t.pump(const Duration(milliseconds: 500));
      expect(s.gateway.calls.any((c) => c.method == 'saveDraft'), isTrue);
    });
  });

  testWidgets('variable fill dialog previews, substitutes, and honors IME', (
    t,
  ) async {
    await withShell(t, (s) async {
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Explain Topic',
          body: 'Explain {{topic}} for {{audience|beginners}} clearly.',
          tags: <String>['learn'],
        ),
        showSavedToast: false,
      );

      await t.tap(_composerEditable());
      await t.enterText(_composerEditable(), '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();

      expect(
        find.byKey(const Key('prompt_variable_fill_dialog')),
        findsOneWidget,
      );
      expect(find.text('Explain  for beginners clearly.'), findsOneWidget);

      final topicField = find.descendant(
        of: find.byKey(const Key('prompt_var_input_topic')),
        matching: find.byType(EditableText),
      );
      await t.enterText(topicField, 'B-trees');
      await t.pump();
      expect(
        find.text('Explain B-trees for beginners clearly.'),
        findsOneWidget,
      );

      // Active IME composition in composer must block insertion cleanly.
      final composerCtrl = _composerController(t);
      composerCtrl.value = const TextEditingValue(
        text: '/explain',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 0, end: 8),
      );
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();
      expect(composerCtrl.text, '/explain');

      // Clear composing and insert cleanly.
      composerCtrl.value = const TextEditingValue(
        text: '/ex',
        selection: TextSelection.collapsed(offset: 3),
      );
      await t.enterText(_composerEditable(), '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();
      await t.enterText(topicField, 'B-trees');
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();

      expect(
        _composerController(t).text,
        'Explain B-trees for beginners clearly.',
      );
    });
  });

  testWidgets(
    'quick-picker browses, filters, saves draft, and manages prompts',
    (t) async {
      await withShell(t, (s) async {
        await t.tap(_composerEditable());
        await t.enterText(
          _composerEditable(),
          'Summarize {{doc}} in 3 bullets',
        );
        await t.pump();

        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();
        expect(
          find.byKey(const Key('composer_prompts_popover')),
          findsOneWidget,
        );

        // Save current draft as a new prompt.
        await t.tap(find.byKey(const Key('composer_prompts_save_draft_btn')));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('prompt_editor_dialog')), findsOneWidget);

        final titleInput = find.descendant(
          of: find.byKey(const Key('prompt_editor_title_input')),
          matching: find.byType(EditableText),
        );
        final tagsInput = find.descendant(
          of: find.byKey(const Key('prompt_editor_tags_input')),
          matching: find.byType(EditableText),
        );
        await t.enterText(titleInput, 'Three Bullets');
        await t.enterText(tagsInput, 'summary, quick');
        await t.tap(find.byKey(const Key('prompt_editor_save_btn')));
        await t.pumpAndSettle();

        expect(
          s.controller.userPromptTemplates.any(
            (p) => p.title == 'Three Bullets',
          ),
          isTrue,
        );

        // Re-open picker, filter by tag chip, and verify filtering.
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();
        await t.tap(find.text('summary'));
        await t.pumpAndSettle();
        expect(find.text('Three Bullets'), findsOneWidget);

        // Export & import JSON round-trip.
        final exported = await s.controller.exportPromptTemplatesJson();
        expect(exported, isNotNull);
        expect(exported, contains('Three Bullets'));
        final imported = await s.controller.importPromptTemplatesJson(
          exported!,
        );
        expect(imported, greaterThanOrEqualTo(1));
      });
    },
  );

  testWidgets(
    'system prompt presets round-trip through SQLite prompt library',
    (t) async {
      await withShell(t, (s) async {
        await s.controller.savePromptPreset(
          'Strict Reviewer\nBe concise and direct.',
        );
        await t.pumpAndSettle();
        final savedPreset = s.controller.promptPresets.firstWhere(
          (p) => p.name == 'Strict Reviewer',
        );
        expect(savedPreset.text, 'Strict Reviewer\nBe concise and direct.');
        expect(
          s.controller.allPromptTemplates.any(
            (p) => p.isSystemScope && p.title == 'Strict Reviewer',
          ),
          isTrue,
        );
        // System presets must not leak into user `/` slash prompts.
        expect(
          s.controller.userPromptTemplates.any(
            (p) => p.title == 'Strict Reviewer',
          ),
          isFalse,
        );

        await s.controller.deletePromptPreset(savedPreset);
        await t.pumpAndSettle();
        expect(
          s.controller.promptPresets.any((p) => p.name == 'Strict Reviewer'),
          isFalse,
        );
        expect(
          find.byKey(const Key('composer_prompts_button')),
          findsOneWidget,
        );
        expect(s.t(L10nKey.composerPromptsButton), isNotEmpty);
        expect(LogicalKeyboardKey.enter.keyId, isNonZero);
      });
    },
  );
}
