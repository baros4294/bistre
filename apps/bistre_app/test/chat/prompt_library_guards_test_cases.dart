import 'dart:async';
import 'dart:io';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/file_transfer_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Finder _edByKey(String key) => find.descendant(
  of: find.byKey(Key(key)),
  matching: find.byType(EditableText),
);

String _fieldText(WidgetTester t, String key) =>
    t.widget<EditableText>(_edByKey(key)).controller.text;

void registerPromptLibraryGuardsTests() {
  testWidgets(
    'prompt JSON export shows storage error toast on write or SAF commit failure',
    (t) async {
      final dir = Directory.systemTemp.createTempSync('bistre_prompt_export_');
      final writable = '${dir.path}${Platform.pathSeparator}prompts.json';
      var saveTarget = dir.path;
      var commitOk = true;
      BistreFileTransferHost.requireSafCommitOverride = true;
      addTearDown(() {
        BistreFileTransferHost.requireSafCommitOverride = null;
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      mockHostChannel(t, (call) {
        return switch (call.method) {
          'saveLocalFile' => saveTarget,
          'commitSavedFile' => commitOk,
          'discardSavedFile' => true,
          _ => null,
        };
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.promptTemplates.add(
        const EnginePromptTemplate(
          id: 'p1',
          title: 'Checklist',
          body: 'Verify edge cases.',
        ),
      );

      final filesByPath = <String, File>{
        dir.path: File(dir.path),
        writable: File(writable),
      };

      await withShell(t, (s) async {
        final exportBtn = find.byKey(const Key('composer_prompts_export_btn'));
        Future<bool> triggerExport() async {
          final wrote = await runAndAwaitFileWrite(
            t,
            filesByPath: filesByPath,
            trigger: () => t.tap(exportBtn),
          );
          expect(t.widget<EngravedButton>(exportBtn).onPressed, isNotNull);
          return wrote;
        }

        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();

        // Destination is a directory so File.writeAsString throws (writeFailed).
        expect(await triggerExport(), isFalse);
        expect(s.controller.toastKey, L10nKey.diagStorageIoError);
        expect(s.controller.toast.value?.tone, ToastTone.error);

        // Destination is writable, but Android SAF commit fails (commitFailed).
        saveTarget = writable;
        commitOk = false;
        expect(await triggerExport(), isTrue);
        expect(s.controller.toastKey, L10nKey.diagStorageIoError);
        expect(s.controller.toast.value?.tone, ToastTone.error);

        // Successful write and SAF commit shows ok exported toast.
        commitOk = true;
        expect(await triggerExport(), isTrue);
        expect(s.controller.toastKey, L10nKey.toastPromptsExported);
        expect(s.controller.toast.value?.tone, ToastTone.ok);
      }, gw: gw);
    },
  );

  testWidgets(
    'PromptEditorDialog awaits save, guards dismiss, shows inline banner on error, and retries',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      var shouldFail = true;
      gw.on<EnginePromptTemplate>('savePromptTemplate', (call) {
        if (shouldFail) throw StateError('diag.storage.io_error');
        final draft = call.arg(0)! as EnginePromptTemplate;
        final saved = draft.copyWith(id: 'saved-1');
        gw.promptTemplates.add(saved);
        return saved;
      });
      await withShell(t, (s) async {
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('composer_prompts_new_btn')));
        await t.pumpAndSettle();

        await t.enterText(
          _edByKey('prompt_editor_title_input'),
          'Code Review Checklist',
        );
        await t.tap(find.byKey(const Key('prompt_editor_tags_trigger')));
        await t.pumpAndSettle();
        await t.enterText(_edByKey('prompt_editor_tags_search'), 'coding');
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('prompt_tag_create_option')));
        await t.pumpAndSettle();
        await t.enterText(_edByKey('prompt_editor_tags_search'), 'review');
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('prompt_tag_create_option')));
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('prompt_editor_body_input')));
        await t.pumpAndSettle();
        await t.enterText(
          _edByKey('prompt_editor_body_input'),
          'Review {{file}} for edge cases.',
        );
        await t.pump();

        gw.gate('savePromptTemplate');
        await t.tap(find.byKey(const Key('prompt_editor_save_btn')));
        await t.pump();

        // While saving: Save, Cancel, and backdrop dismissal are disabled.
        await t.tap(find.byKey(const Key('prompt_editor_save_btn')));
        await t.tap(find.widgetWithText(EngravedButton, 'Cancel'));
        await t.tapAt(const Offset(8, 8));
        await t.pump();
        expect(find.byKey(const Key('prompt_editor_dialog')), findsOneWidget);
        expect(gw.callsTo('savePromptTemplate'), hasLength(1));

        // Release failing save: dialog stays open with inputs intact and error banner visible.
        gw.release('savePromptTemplate');
        await t.pumpAndSettle();
        expect(find.byKey(const Key('prompt_editor_dialog')), findsOneWidget);
        expect(
          find.byKey(const Key('prompt_editor_error_banner')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('prompt_editor_error_banner')),
            matching: find.text(s.t(L10nKey.diagStorageIoError)),
          ),
          findsOneWidget,
        );
        expect(
          _fieldText(t, 'prompt_editor_title_input'),
          'Code Review Checklist',
        );
        expect(find.text('coding \u00B7 review'), findsOneWidget);
        expect(
          _fieldText(t, 'prompt_editor_body_input'),
          'Review {{file}} for edge cases.',
        );

        // Retry save and succeed: dialog closes and prompt list refreshes.
        shouldFail = false;
        await t.tap(find.byKey(const Key('prompt_editor_save_btn')));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('prompt_editor_dialog')), findsNothing);
        expect(
          s.controller.userPromptTemplates.any(
            (p) => p.title == 'Code Review Checklist',
          ),
          isTrue,
        );
      }, gw: gw);
    },
  );

  testWidgets(
    'prompt popover waits for promptsLoaded before showing empty state',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.gate('listPromptTemplates');
      await withShell(t, (s) async {
        expect(s.controller.catalog.library.promptsLoaded, isFalse);
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await pumpFrames(t, 2);

        expect(find.text('No saved prompts yet.'), findsNothing);

        gw.release('listPromptTemplates');
        await t.pumpAndSettle();
        expect(find.text('No saved prompts yet.'), findsOneWidget);
      }, gw: gw);
    },
  );

  testWidgets(
    'prompt popover row and footer actions deduplicate rapid clicks while in flight',
    (t) async {
      var pickCalls = 0;
      final pickGate = Completer<String?>();
      mockHostChannel(t, (call) {
        if (call.method == 'pickLocalFile') {
          pickCalls++;
          return pickGate.future;
        }
        return null;
      });
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.promptTemplates.addAll(const <EnginePromptTemplate>[
        EnginePromptTemplate(
          id: 'p_user',
          title: 'Custom Prompt',
          body: 'Check tests.',
        ),
        EnginePromptTemplate(
          id: 'p_builtin',
          title: 'Builtin Prompt',
          body: 'Summarize.',
          isBuiltin: true,
        ),
      ]);
      await withShell(t, (s) async {
        await t.tap(find.byKey(const Key('composer_prompts_button')));
        await t.pumpAndSettle();

        final popover = find.byKey(const Key('composer_prompts_popover'));

        // Duplicate row action guard.
        gw.gate('savePromptTemplate');
        final dupBtn = find
            .descendant(
              of: popover,
              matching: find.bySemanticsLabel(
                s.t(L10nKey.composerPromptsDuplicate),
              ),
            )
            .first;
        await t.tap(dupBtn);
        await t.pump();
        await t.tap(dupBtn);
        await t.pump();
        expect(gw.callsTo('savePromptTemplate'), hasLength(1));
        gw.release('savePromptTemplate');
        await t.pumpAndSettle();

        // Hide builtin row action guard.
        gw.gate('setPromptTemplateHidden');
        final hideBtn = find.descendant(
          of: popover,
          matching: find.bySemanticsLabel(s.t(L10nKey.composerPromptsHide)),
        );
        await t.tap(hideBtn);
        await t.pump();
        await t.tap(hideBtn);
        await t.pump();
        expect(gw.callsTo('setPromptTemplateHidden'), hasLength(1));
        gw.release('setPromptTemplateHidden');
        await t.pumpAndSettle();

        // Delete user row action guard (arms on tap 1, confirms on tap 2, disabled while in flight).
        gw.gate('deletePromptTemplate');
        final delBtn = find.byKey(const ValueKey('prompt_delete_p_user'));
        await t.tap(delBtn);
        await t.pump();
        expect(gw.callsTo('deletePromptTemplate'), isEmpty);
        await t.tap(delBtn);
        await t.pump();
        await t.tap(delBtn);
        await t.pump();
        await t.tap(delBtn);
        await t.pump();
        expect(gw.callsTo('deletePromptTemplate'), hasLength(1));
        gw.release('deletePromptTemplate');
        await t.pumpAndSettle();

        // Footer Export guard.
        gw.gate('exportPromptTemplatesJson');
        final exportBtn = find.byKey(const Key('composer_prompts_export_btn'));
        await t.tap(exportBtn);
        await t.pump();
        await t.tap(exportBtn);
        await t.pump();
        expect(gw.callsTo('exportPromptTemplatesJson'), hasLength(1));
        gw.release('exportPromptTemplatesJson');
        await t.pumpAndSettle();

        // Footer Import guard.
        final importBtn = find.byKey(const Key('composer_prompts_import_btn'));
        await t.tap(importBtn);
        await t.pump();
        await t.tap(importBtn);
        await t.pump();
        expect(pickCalls, 1);
        pickGate.complete(null);
        await t.pumpAndSettle();
      }, gw: gw);
    },
  );
}
