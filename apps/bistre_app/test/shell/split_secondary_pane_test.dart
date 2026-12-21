import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/composer/composer_folder_button.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/settings/library/projects_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/inline_editor_dialog.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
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

Future<void> _ensureMathFont(WidgetTester tester) async {
  await tester.runAsync(() async {
    final file = File('assets/fonts/noto-sans-math-regular.ttf').existsSync()
        ? File('assets/fonts/noto-sans-math-regular.ttf')
        : File('apps/bistre_app/assets/fonts/noto-sans-math-regular.ttf');
    await MathFontGate.ensureLoaded(
      source: Future<ByteData>.value(
        ByteData.sublistView(file.readAsBytesSync()),
      ),
    );
    await Future<void>.delayed(Duration.zero);
  });
  await tester.pump();
}

void main() {
  testWidgets(
    'sidebar context menu opens exact thread in split view on wide desktop and hides on narrow viewport',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(
        title: 'API migration plan',
        updatedAtMs: 3000,
      );
      final target = gw.seedThread(
        title: 'SQLite WAL locking',
        updatedAtMs: 2000,
      );
      gw.seedNode(
        threadId: target.id,
        role: 'assistant',
        content: 'WAL allows concurrent readers.',
      );

      await withShell(t, gw: gw, (s) async {
        final side = find.byType(FolioSidebar);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        await t.tap(targetRow, buttons: kSecondaryButton);
        await pumpFrames(t);

        final openInSplit = find.text(s.t(L10nKey.threadOpenInSplitView));
        expect(openInSplit, findsOneWidget);
        await tapVisible(t, openInSplit);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, target.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.textContaining('WAL allows concurrent readers.'),
          ),
          findsOneWidget,
        );
      });

      final narrowGw = RecordingStubGateway(seedConnectedOpenAi: true);
      narrowGw.seedThread(title: 'API migration plan', updatedAtMs: 3000);
      narrowGw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 2000);
      await withShell(t, gw: narrowGw, (s) async {
        t.view.physicalSize = const Size(820, 800);
        await t.pumpAndSettle();
        final side = find.byType(FolioSidebar);
        expect(t.widget<FolioSidebar>(side).canSplitView, isFalse);
        final targetRow = find.descendant(
          of: side,
          matching: find.text('SQLite WAL locking'),
        );
        final menu = t.widget<ContextMenuRegion>(
          find.ancestor(
            of: targetRow,
            matching: find.byType(ContextMenuRegion),
          ),
        );
        final labels = menu.entries.map((e) => e.label).toList();
        expect(labels, contains(s.t(L10nKey.threadRename)));
        expect(labels, isNot(contains(s.t(L10nKey.threadOpenInSplitView))));
      });
    },
  );

  testWidgets(
    'CommandPalette opens split view, header BistreDropdown switches thread, and close button uses shellClose',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final primary = gw.seedThread(title: 'Primary thread', updatedAtMs: 3000);
      final second = gw.seedThread(title: 'Second thread', updatedAtMs: 2000);
      final third = gw.seedThread(title: 'Third thread', updatedAtMs: 1000);
      gw.seedNode(
        threadId: second.id,
        role: 'assistant',
        content: 'Second body text',
      );
      gw.seedNode(
        threadId: third.id,
        role: 'assistant',
        content: 'Third body text',
      );

      await withShell(t, gw: gw, (s) async {
        // Open Split View via CommandPalette (Ctrl+K).
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.keyK);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpFrames(t);
        await tapVisible(t, find.text(s.t(L10nKey.paletteSplitView)));
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        expect(pane, findsOneWidget);
        expect(s.controller.splitSecondaryThreadId, second.id);

        // Switch secondary thread via header BistreDropdown without changing primary thread.
        final dropdown = find.descendant(
          of: pane,
          matching: find.byType(BistreDropdown<String>),
        );
        expect(dropdown, findsOneWidget);
        await tapVisible(t, dropdown);
        await pumpFrames(t);
        await tapVisible(
          t,
          find.descendant(
            of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
            matching: find.text('Third thread'),
          ),
        );
        await pumpFrames(t);

        expect(s.controller.splitViewOpen, isTrue);
        expect(s.controller.splitSecondaryThreadId, third.id);
        expect(s.controller.activeThread?.id, primary.id);
        expect(
          find.descendant(
            of: pane,
            matching: find.textContaining('Third body text'),
          ),
          findsOneWidget,
        );

        // Unknown thread ID fails closed without changing state.
        s.controller.setSplitSecondaryThread('non-existent-thread');
        expect(s.controller.splitSecondaryThreadId, third.id);

        // Close button exposes shellClose semantics label and closes split view.
        final closeBtn = find.descendant(
          of: pane,
          matching: find.byWidgetPredicate(
            (w) =>
                w is BistreIconButton &&
                w.icon == BistreUiIcon.close &&
                w.semanticsLabel == s.t(L10nKey.shellClose),
          ),
        );
        expect(closeBtn, findsOneWidget);
        await tapVisible(t, closeBtn);
        await pumpFrames(t);
        expect(s.controller.splitViewOpen, isFalse);
        expect(find.byType(SplitSecondaryPane), findsNothing);
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane renders Markdown with copy/save wiring, respects UiDisplayPrefs, and enables SelectableRegion',
    (t) async {
      await _ensureMathFont(t);
      final copied = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>?;
              copied.add(args?['text'] as String? ?? '');
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final ref = gw.seedThread(title: 'SQLite WAL locking', updatedAtMs: 1000);
      final userNode = gw.seedNode(
        threadId: ref.id,
        role: 'user',
        content: '**SQLITE_BUSY** question',
      );
      gw.seedNode(
        threadId: ref.id,
        parentId: userNode.id,
        role: 'assistant',
        content:
            '## Recommended WAL Configuration\n\n'
            '- Journal mode: WAL\n\n'
            'See [SQLite docs](https://sqlite.org/wal.html) and \$x^2\$.\n\n'
            '| Pragma | Value |\n|---|---|\n| mode | WAL |\n\n'
            '```sql\nPRAGMA journal_mode=WAL;\n```',
      );

      await withShell(t, gw: gw, (s) async {
        s.controller.setSplitSecondaryThread(ref.id);
        await pumpFrames(t);

        final pane = find.byType(SplitSecondaryPane);
        final selectable = find.descendant(
          of: pane,
          matching: find.byType(SelectableRegion),
        );
        expect(selectable, findsOneWidget);
        expect(
          t.widget<SelectableRegion>(selectable).selectionControls,
          isA<BistreSelectionControls>(),
        );

        final mdFinder = find.descendant(
          of: pane,
          matching: find.byType(MarkdownFolioView),
        );
        expect(mdFinder, findsNWidgets(2));
        final firstMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(firstMd.renderMath, isTrue);
        expect(firstMd.foldCodeBlocks, isFalse);
        expect(firstMd.onSaveCode, isNotNull);
        expect(firstMd.onOpenLink, isNotNull);

        // Copy code button inside secondary pane copies the fenced SQL block.
        final copyCodeBtn = find.descendant(
          of: pane,
          matching: find.bySemanticsLabel(s.t(L10nKey.chatCodeCopy)),
        );
        expect(copyCodeBtn, findsOneWidget);
        await tapVisible(t, copyCodeBtn);
        await pumpFrames(t);
        expect(copied.last, contains('PRAGMA journal_mode=WAL;'));

        // Respect UiDisplayPrefs: renderUserMarkdown, renderMathFormulas, autoCollapseCodeBlocks.
        await s.controller.saveUiPrefs(
          s.controller.uiPrefs.copyWith(
            renderUserMarkdown: false,
            renderMathFormulas: false,
            autoCollapseCodeBlocks: true,
          ),
        );
        await pumpFrames(t);

        expect(mdFinder, findsOneWidget);
        final assistantMd = t.widget<MarkdownFolioView>(mdFinder.first);
        expect(assistantMd.renderMath, isFalse);
        expect(assistantMd.foldCodeBlocks, isTrue);
        expect(
          find.descendant(
            of: pane,
            matching: find.text('**SQLITE_BUSY** question'),
          ),
          findsOneWidget,
        );
        // Drain lazy NotoSansMath registration frame before unmounting.
        await t.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'SplitSecondaryPane stays overflow-free at 200% text scale, narrow split width, and RTL locale',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Primary', updatedAtMs: 2000);
      final rtlThread = gw.seedThread(
        title: 'A very long reference conversation title that must ellipsize cleanly without overflowing',
        updatedAtMs: 1000,
      );
      gw.seedNode(
        threadId: rtlThread.id,
        role: 'assistant',
        content: 'مرحبا بالعالم\n\n```sql\nSELECT 1;\n```',
      );

      await withShell(t, gw: gw, scale: 2.0, locale: 'ar', (s) async {
        t.view.physicalSize = const Size(980, 700);
        await pumpFrames(t);
        s.controller.setSplitSecondaryThread(rtlThread.id);
        await pumpFrames(t);

        expect(find.byType(SplitSecondaryPane), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(SplitSecondaryPane),
            matching: find.byType(BistreDropdown<String>),
          ),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
      });
    },
  );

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
