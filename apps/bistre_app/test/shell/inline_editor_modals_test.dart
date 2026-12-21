import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_folder_button.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/settings/library/projects_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/inline_assistant_editor_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_project_editor_modal.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

const MethodChannel _kDesktopHostChannel = MethodChannel('bistre/desktop_host');

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _btn(String label) => find.widgetWithText(EngravedButton, label);

void _mockFolderPicker(WidgetTester t, String? Function() result) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        _kDesktopHostChannel,
        (call) async => call.method == 'pickLocalFolder' ? result() : null,
      );
  addTearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_kDesktopHostChannel, null),
  );
}

void main() {
  testWidgets(
    'Sidebar project buttons open inline modal over chat, save, and link to Settings',
    (t) async {
      final (gw, projects) = seedProjectGateway(folderPath: '/books/novel');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final sb = find.byType(FolioSidebar);
        await tapSettled(
          t,
          _in(sb, iconButtonByLabel(s.t(L10nKey.settingsProjectsNew))),
        );
        expect(c.settingsOpen, isFalse);
        expect(c.projectEditorOpen, isTrue);
        final modal = find.byType(InlineProjectEditorModal);
        expect(modal, findsOneWidget);

        await t.enterText(_in(modal, find.byType(EditableText)).first, 'Atlas');
        await tapSettled(
          t,
          _in(modal, _btn(s.t(L10nKey.settingsProjectsCreate))),
        );
        expect(c.projectEditorOpen, isFalse);
        expect(c.settingsOpen, isFalse);
        expect(projects.map((p) => p.name), contains('Atlas'));
        expect(c.toastKey, L10nKey.toastSettingsSaved);

        await tapSettled(
          t,
          _in(
            sb,
            iconButtonByLabel(
              s.t(L10nKey.sidebarProjectSettings, {'name': 'Novel'}),
            ),
          ),
        );
        expect(modal, findsOneWidget);
        expect(_in(modal, find.text('/books/novel')), findsOneWidget);
        await tapSettled(t, _in(modal, _btn(s.t(L10nKey.shortcutSettings))));
        expect(c.projectEditorOpen, isFalse);
        expect(c.settingsOpen, isTrue);
        expect(c.settingsTab, SettingsTab.projects);
        expect(find.byType(ProjectsSettingsView), findsOneWidget);
      });
    },
  );

  testWidgets(
    'Sidebar assistant buttons open inline modal over chat, save, and link to Settings',
    (t) async {
      final (gw, _) = wireLibraryActionGateway();
      gw.on<EngineAssistant>('updateAssistant', (c) {
        final id = c.named['assistantId']! as String;
        final idx = gw.assistants.indexWhere((a) => a.id == id);
        final prev = gw.assistants[idx];
        final next = EngineAssistant(
          id: prev.id,
          name: (c.named['name'] as String?) ?? prev.name,
          roleSubtitle:
              (c.named['roleSubtitle'] as String?) ?? prev.roleSubtitle,
          systemPrompt:
              (c.named['systemPrompt'] as String?) ?? prev.systemPrompt,
          defaultMode: prev.defaultMode,
          badgeCode: prev.badgeCode,
          isBuiltin: prev.isBuiltin,
          createdAtMs: prev.createdAtMs,
          defaultProviderId:
              (c.named['defaultProviderId'] as String?) ??
              prev.defaultProviderId,
          defaultModelId:
              (c.named['defaultModelId'] as String?) ?? prev.defaultModelId,
        );
        gw.assistants[idx] = next;
        return next;
      });
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final sb = find.byType(FolioSidebar);
        await tapSettled(
          t,
          _in(sb, find.text(s.t(L10nKey.sidebarTabAssistant))),
        );
        await tapSettled(t, _in(sb, _btn(s.t(L10nKey.sidebarAssistantNew))));
        expect(c.settingsOpen, isFalse);
        expect(c.assistantEditorOpen, isTrue);
        final modal = find.byType(InlineAssistantEditorModal);
        expect(modal, findsOneWidget);

        final fields = _in(modal, find.byType(EditableText));
        await t.enterText(fields.at(0), 'Editor Helper');
        await t.enterText(fields.at(1), 'Concise reviewer');
        await t.enterText(fields.at(2), 'Be brief.');
        await tapSettled(
          t,
          _in(modal, _btn(s.t(L10nKey.settingsAssistantsCreateAction))),
        );
        expect(c.assistantEditorOpen, isFalse);
        expect(c.settingsOpen, isFalse);
        expect(c.assistants.any((a) => a.name == 'Editor Helper'), isTrue);

        c.openAssistantEditor(c.assistants.first.id);
        await t.pumpAndSettle();
        expect(modal, findsOneWidget);
        await t.enterText(
          _in(modal, find.byType(EditableText)).first,
          'Renamed Assistant',
        );
        await tapSettled(
          t,
          _in(modal, _btn(s.t(L10nKey.settingsAssistantsSaveAction))),
        );
        expect(c.assistantEditorOpen, isFalse);
        expect(c.assistants.first.name, 'Renamed Assistant');

        c.openAssistantEditor(c.assistants.first.id);
        await t.pumpAndSettle();
        await tapSettled(t, _in(modal, _btn(s.t(L10nKey.shortcutSettings))));
        expect(c.assistantEditorOpen, isFalse);
        expect(c.settingsOpen, isTrue);
        expect(c.settingsTab, SettingsTab.assistants);
        expect(find.byType(AssistantsSettingsView), findsOneWidget);
      });
    },
  );

  testWidgets(
    'Unsaved changes guard warns on close, Discard closes, and Escape/Back dismiss modals',
    (t) async {
      final (gw, _) = seedProjectGateway(folderPath: '/books/novel');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final activeId = c.activeThread?.id;

        c.openProjectEditor('p1');
        await t.pumpAndSettle();
        expect(find.byType(InlineProjectEditorModal), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(c.projectEditorOpen, isFalse);
        expect(c.activeThread?.id, activeId);

        c.openProjectEditor('p1');
        await t.pumpAndSettle();
        final modal = find.byType(InlineProjectEditorModal);
        await t.enterText(
          _in(modal, find.byType(EditableText)).first,
          'Edited',
        );
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(c.projectEditorOpen, isTrue);
        expect(
          _in(modal, find.text(s.t(L10nKey.settingsUnsavedChanges))),
          findsOneWidget,
        );
        await tapSettled(
          t,
          _in(modal, _btn(s.t(L10nKey.settingsDiscardChanges))),
        );
        expect(c.projectEditorOpen, isFalse);
        expect(c.projects.first.name, 'Novel');

        c.openAssistantEditor(c.assistants.first.id);
        await t.pumpAndSettle();
        expect(find.byType(InlineAssistantEditorModal), findsOneWidget);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(c.assistantEditorOpen, isFalse);
        expect(c.activeThread?.id, activeId);
      });
    },
  );

  testWidgets(
    'Project chat composer folder button and Tools popover pick folder inline via saveProject',
    (t) async {
      var nextPick = '/books/picked-from-composer';
      _mockFolderPicker(t, () => nextPick);
      final (gw, projects) = seedProjectGateway(folderPath: '/books/novel');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final draft = c.threads.firstWhere((x) => x.title == 'Draft chapter');
        await c.selectThread(draft.id);
        await t.pumpAndSettle();
        expect(c.workspaceRootPath, '/books/novel');

        await tapSettled(t, find.byType(ComposerFolderButton));
        expect(c.settingsOpen, isFalse);
        expect(c.projectEditorOpen, isFalse);
        expect(c.workspaceRootPath, '/books/picked-from-composer');
        expect(projects.single.folderPath, '/books/picked-from-composer');
        expect(c.toastKey, L10nKey.toastSettingsSaved);

        nextPick = '/books/picked-from-tools';
        await tapSettled(t, find.byType(ComposerToolsControl));
        await tapSettled(t, _btn(s.t(L10nKey.settingsAgentChooseFolder)));
        expect(c.settingsOpen, isFalse);
        expect(c.projectEditorOpen, isFalse);
        expect(c.workspaceRootPath, '/books/picked-from-tools');
        expect(projects.single.folderPath, '/books/picked-from-tools');
      });
    },
  );
}
