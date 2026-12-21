import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/overlays/bistre_selection_controls.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/settings/providers/provider_api_keys_section.dart';
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled, tapVisible;
import '../support/test_helpers.dart';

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

  test(
    'export helpers map markdown, html, and json extensions and filters',
    () {
      expect(exportFileExtension('markdown'), 'md');
      expect(exportFileExtension('html'), 'html');
      expect(exportFileExtension('json'), 'json');
      expect(exportFileFilterKey('markdown'), L10nKey.fileFilterMarkdown);
      expect(exportFileFilterKey('html'), L10nKey.fileFilterHtml);
      expect(exportFileFilterKey('json'), L10nKey.fileFilterJson);
      expect(defaultExportFileName('My Chat!', 'markdown'), 'My-Chat.md');
      expect(defaultExportFileName('My Chat!', 'html'), 'My-Chat.html');
      expect(defaultExportFileName('My Chat!', 'json'), 'My-Chat.json');
    },
  );

  testWidgets(
    'chat header overflow menu and command palette export markdown, html, and json',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_hdr_export_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final saves = _captureSaveDialogs(tester, dir);
      final gw = _seedExportGateway();

      await withShell(tester, gw: gw, (s) async {
        final overflow = find.descendant(
          of: find.byType(ChatHeaderActions),
          matching: find.bySemanticsLabel(s.t(L10nKey.shellHeaderChatActions)),
        );
        await tapSettled(tester, overflow);
        expect(find.text(s.t(L10nKey.chatInspectorExportMd)), findsOneWidget);
        expect(find.text(s.t(L10nKey.chatInspectorExportHtml)), findsOneWidget);
        expect(find.text(s.t(L10nKey.chatInspectorExportJson)), findsOneWidget);

        await tapSettled(
          tester,
          find.text(s.t(L10nKey.chatInspectorExportHtml)),
        );
        expect(gw.callsTo('exportThread').last.named['format'], 'html');
        expect(saves.last['defaultName'], 'Export-Notes.html');
        expect(saves.last['filterLabel'], s.t(L10nKey.fileFilterHtml));
        expect(saves.last['filterSpec'], '*.html');

        final written = await tester.runAsync(() async {
          await s.controller.exportActiveThreadToFileOrClipboard(
            'html',
            saveTitle: s.t(L10nKey.chatInspectorExportHtml),
            filterLabel: s.t(L10nKey.fileFilterHtml),
          );
          return File('${dir.path}/Export-Notes.html').readAsString();
        });
        expect(written, contains('<!DOCTYPE html>'));

        s.controller.toggleCommandPalette();
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byType(CommandPalette),
            matching: find.byType(EditableText),
          ),
          'export',
        );
        await tester.pumpAndSettle();
        expect(find.text(s.t(L10nKey.paletteExportMarkdown)), findsOneWidget);
        expect(find.text(s.t(L10nKey.paletteExportHtml)), findsOneWidget);
        expect(find.text(s.t(L10nKey.paletteExportJson)), findsOneWidget);
        await tapSettled(tester, find.text(s.t(L10nKey.paletteExportMarkdown)));
        expect(gw.callsTo('exportThread').last.named['format'], 'markdown');
        expect(saves.last['defaultName'], 'Export-Notes.md');
        expect(saves.last['filterLabel'], s.t(L10nKey.fileFilterMarkdown));
      });
    },
  );

  testWidgets(
    'inspector drawer includes HTML export and Settings uses format-specific filters',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('bistre_set_export_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final saves = _captureSaveDialogs(tester, dir);
      final gw = _seedExportGateway();

      await withShell(tester, gw: gw, (s) async {
        s.controller.toggleInspector();
        await tester.pumpAndSettle();
        await tapVisible(
          tester,
          find.text(s.t(L10nKey.chatInspectorConversationActions)),
        );
        await tapVisible(
          tester,
          find.text(s.t(L10nKey.chatInspectorExportHtml)),
        );
        expect(gw.callsTo('exportThread').last.named['format'], 'html');
        expect(saves.last['filterLabel'], s.t(L10nKey.fileFilterHtml));
        expect(saves.last['filterSpec'], '*.html');

        s.controller.openSettings(SettingsTab.updates);
        await tester.pumpAndSettle();
        for (final fmt in ChatExportFormat.values) {
          await tapVisible(tester, find.text(s.t(fmt.settingsKey)));
          expect(saves.last['filterLabel'], s.t(fmt.filterKey));
          expect(saves.last['filterSpec'], '*.${fmt.ext}');
        }
      });
    },
  );

  test('deleteAssistant defers commit with 20s extendable undo toast, restores on undo, and commits on supersede', () async {
    final gw = RecordingStubGateway();
    final a1 = _makeAssistant('asst_1', 'Primary');
    final a2 = _makeAssistant('asst_2', 'Writer');
    gw.assistants
      ..clear()
      ..addAll(<EngineAssistant>[a1, a2]);
    gw.on<void>(
      'deleteAssistant',
      (c) => gw.assistants.removeWhere((a) => a.id == c.arg(0)),
    );
    final c = await _bootController(gw);
    addTearDown(c.dispose);
    await c.selectAssistant(a2.id);

    final deleted = await c.deleteAssistant(a2.id);
    expect(deleted, isTrue);
    expect(c.assistants.map((a) => a.id), <String>[a1.id]);
    expect(c.catalog.activeAssistantId, a1.id);
    expect(c.activeAssistant?.id, a1.id);
    expect(c.toast.value?.key, L10nKey.toastAssistantDeleted);
    expect(c.toast.value?.extendable, isTrue);
    expect(gw.callsTo('deleteAssistant'), isEmpty);

    c.toast.value!.onAction!.call();
    await Future<void>.delayed(Duration.zero);
    expect(c.assistants.map((a) => a.id), <String>[a1.id, a2.id]);
    expect(c.catalog.activeAssistantId, a2.id);
    expect(c.activeAssistant?.id, a2.id);
    expect(gw.callsTo('deleteAssistant'), isEmpty);

    await c.deleteAssistant(a2.id);
    c.showToast(L10nKey.toastCopied);
    await Future<void>.delayed(Duration.zero);
    expect(gw.callsTo('deleteAssistant').map((call) => call.arg(0)), <Object?>[
      a2.id,
    ]);
    expect(c.assistants.map((a) => a.id), <String>[a1.id]);
  });

  testWidgets(
    'removeProviderApiKeyAt and clearProviderApiKey defer vault writes, restore UI on undo, and wipe snapshots on commit',
    (t) async {
      final vaultKeys = <String>['sk-secret-alpha-1111', 'sk-secret-beta-2222'];
      final gw = RecordingStubGateway();
      gw.on<List<String>>(
        'getProviderApiKeys',
        (_) => List<String>.of(vaultKeys),
      );
      gw.on<void>('setProviderApiKey', (c) {
        final raw = c.named['apiKey']! as String;
        vaultKeys
          ..clear()
          ..addAll(raw.split('\n').where((k) => k.isNotEmpty));
      });
      gw.on<void>('clearProviderApiKey', (_) => vaultKeys.clear());
      final logs = <String>[];
      gw.on<void>(
        'recordUiLog',
        (c) => logs.add(c.args.values.map((v) => '$v').join(' ')),
      );

      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        final pid = c.providers.first.id;
        await openSettingsOn(s, SettingsTab.providers);
        await t.pumpAndSettle();
        expect(find.byType(ProviderApiKeyVaultCard), findsOneWidget);

        await c.removeProviderApiKeyAt(pid, 1);
        await t.pumpAndSettle();
        expect(await c.loadProviderApiKeys(pid), <String>[
          'sk-secret-alpha-1111',
        ]);
        expect(c.toast.value?.key, L10nKey.toastKeyRemoved);
        expect(c.toast.value?.extendable, isTrue);
        expect(gw.callsTo('setProviderApiKey'), isEmpty);

        await tapSettled(t, find.text(s.t(L10nKey.toastUndo)));
        expect(await c.loadProviderApiKeys(pid), <String>[
          'sk-secret-alpha-1111',
          'sk-secret-beta-2222',
        ]);
        expect(gw.callsTo('setProviderApiKey'), isEmpty);

        await c.removeProviderApiKeyAt(pid, 1);
        c.toast.dismiss(triggerExpire: true);
        await t.pumpAndSettle();
        expect(gw.callsTo('setProviderApiKey'), hasLength(1));
        expect(vaultKeys, <String>['sk-secret-alpha-1111']);
        expect(c.catalog.pendingDeletes.effectiveApiKeys(pid), isNull);

        await c.clearProviderApiKey(pid);
        expect(await c.loadProviderApiKeys(pid), isEmpty);
        expect(gw.callsTo('clearProviderApiKey'), isEmpty);
        c.toast.dismiss(triggerExpire: true);
        await t.pumpAndSettle();
        expect(gw.callsTo('clearProviderApiKey'), hasLength(1));
        expect(logs.join(' '), isNot(contains('sk-secret-')));
      });
    },
  );

  test('removeMcpServer, deleteMemoryEntry, and deleteCronJob restore in place on undo and commit on expiry', () async {
    final gw = RecordingStubGateway();
    final m1 = _makeMemory('mem_1', 'Remember Dart');
    final m2 = _makeMemory('mem_2', 'Remember Rust');
    final j1 = _makeCron('job_1', 'Daily digest');
    final j2 = _makeCron('job_2', 'Weekly audit');
    final memories = <EngineMemoryEntry>[m1, m2];
    final jobs = <EngineCronJob>[j1, j2];
    gw.on<List<EngineMemoryEntry>>(
      'listMemoryEntries',
      (_) => List<EngineMemoryEntry>.of(memories),
    );
    gw.on<void>(
      'deleteMemoryEntry',
      (c) => memories.removeWhere((e) => e.id == c.arg(0)),
    );
    gw.on<List<EngineCronJob>>(
      'listCronJobs',
      (_) => List<EngineCronJob>.of(jobs),
    );
    gw.on<void>(
      'deleteCronJob',
      (c) => jobs.removeWhere((j) => j.id == c.arg(0)),
    );

    final c = await _bootController(gw);
    addTearDown(c.dispose);
    final s1 = _makeMcp('mcp_1', 'Git');
    final s2 = _makeMcp('mcp_2', 'Docs');
    c.catalog.mcpServers = <EngineMcpServerConfig>[s1, s2];
    c.catalog.memoryEntries = List<EngineMemoryEntry>.of(memories);
    c.catalog.cronJobs = List<EngineCronJob>.of(jobs);

    await c.removeMcpServer(s1.id);
    expect(c.mcpServers.map((s) => s.id), <String>[s2.id]);
    expect(c.toast.value?.extendable, isTrue);
    c.toast.value!.onAction!.call();
    await Future<void>.delayed(Duration.zero);
    expect(c.mcpServers.map((s) => s.id), <String>[s1.id, s2.id]);

    await c.deleteMemoryEntry(m1.id);
    expect(c.memoryEntries.map((e) => e.id), <String>[m2.id]);
    expect(gw.callsTo('deleteMemoryEntry'), isEmpty);
    c.toast.value!.onAction!.call();
    await Future<void>.delayed(Duration.zero);
    expect(c.memoryEntries.map((e) => e.id), <String>[m1.id, m2.id]);

    await c.deleteMemoryEntry(m1.id);
    c.toast.dismiss(triggerExpire: true);
    await Future<void>.delayed(Duration.zero);
    expect(gw.callsTo('deleteMemoryEntry'), hasLength(1));

    await c.deleteCronJob(j1.id);
    expect(c.cronJobs.map((j) => j.id), <String>[j2.id]);
    expect(gw.callsTo('deleteCronJob'), isEmpty);
    c.toast.value!.onAction!.call();
    await Future<void>.delayed(Duration.zero);
    expect(c.cronJobs.map((j) => j.id), <String>[j1.id, j2.id]);

    await c.deleteCronJob(j1.id);
    c.toast.dismiss(triggerExpire: true);
    await Future<void>.delayed(Duration.zero);
    expect(gw.callsTo('deleteCronJob'), hasLength(1));
  });

  test('flushPendingDeletes commits all five catalog delete queues on app shutdown', () async {
    final gw = RecordingStubGateway();
    final a1 = _makeAssistant('asst_1', 'Primary');
    final a2 = _makeAssistant('asst_2', 'Temp');
    gw.assistants
      ..clear()
      ..addAll(<EngineAssistant>[a1, a2]);
    gw.on<List<String>>(
      'getProviderApiKeys',
      (_) => const <String>['sk-one-1111', 'sk-two-2222'],
    );
    gw.on<void>('deleteAssistant', (_) {});
    gw.on<void>('setProviderApiKey', (_) {});
    gw.on<void>('deleteMemoryEntry', (_) {});
    gw.on<void>('deleteCronJob', (_) {});

    final c = await _bootController(gw);
    addTearDown(c.dispose);
    final pid = c.providers.first.id;
    c.catalog.mcpServers = <EngineMcpServerConfig>[_makeMcp('mcp_1', 'Git')];
    c.catalog.memoryEntries = <EngineMemoryEntry>[_makeMemory('m1', 'Fact')];
    c.catalog.cronJobs = <EngineCronJob>[_makeCron('c1', 'Job')];

    await c.deleteAssistant(a2.id);
    await c.flushPendingDeletes();
    expect(gw.callsTo('deleteAssistant'), hasLength(1));

    await c.removeProviderApiKeyAt(pid, 1);
    await c.flushPendingDeletes();
    expect(gw.callsTo('setProviderApiKey'), hasLength(1));
    expect(c.catalog.pendingDeletes.effectiveApiKeys(pid), isNull);

    await c.removeMcpServer('mcp_1');
    await c.flushPendingDeletes();
    expect(
      gw.callsTo('setKvMeta').any((call) => call.arg(0) == 'agent.mcp_servers'),
      isTrue,
    );

    await c.deleteMemoryEntry('m1');
    await c.flushPendingDeletes();
    expect(gw.callsTo('deleteMemoryEntry'), hasLength(1));

    await c.deleteCronJob('c1');
    await c.flushPendingDeletes();
    expect(gw.callsTo('deleteCronJob'), hasLength(1));
    expect(c.toast.value, isNull);
  });
}

RecordingStubGateway _seedExportGateway() {
  final gw = RecordingStubGateway();
  final t = gw.seedThread(title: 'Export Notes', updatedAtMs: 2000);
  final u = gw.seedNode(threadId: t.id, role: 'user', content: 'Hello');
  gw.seedNode(
    threadId: t.id,
    parentId: u.id,
    role: 'assistant',
    content: 'World',
  );
  gw.on<String>('exportThread', (c) {
    final fmt = c.named['format'] as String? ?? 'markdown';
    if (fmt == 'html') return '<!DOCTYPE html><html><body>World</body></html>';
    if (fmt == 'json') return '{"format_version":2,"threads":[]}';
    return '# Export Notes\n\n## You\n\nHello\n';
  });
  return gw;
}

List<Map<String, Object?>> _captureSaveDialogs(
  WidgetTester tester,
  Directory dir,
) {
  final calls = <Map<String, Object?>>[];
  mockHostChannel(tester, (MethodCall call) {
    if (call.method == 'saveLocalFile') {
      final args = Map<String, Object?>.from(call.arguments as Map);
      calls.add(args);
      final name = args['defaultName'] as String? ?? 'out.txt';
      return '${dir.path}/$name';
    }
    if (call.method == 'commitSavedFile') return true;
    return null;
  });
  return calls;
}

EngineAssistant _makeAssistant(String id, String name) => EngineAssistant(
  id: id,
  name: name,
  roleSubtitle: 'Helper',
  systemPrompt: 'Be helpful.',
  defaultMode: 'chat',
  badgeCode: 'H',
  isBuiltin: false,
  createdAtMs: 0,
);

EngineMcpServerConfig _makeMcp(String id, String name) => EngineMcpServerConfig(
  id: id,
  name: name,
  transport: 'stdio',
  command: 'mcp-srv',
);

EngineMemoryEntry _makeMemory(String id, String content) => EngineMemoryEntry(
  id: id,
  scope: 'global',
  scopeId: '',
  key: 'note_$id',
  content: content,
);

EngineCronJob _makeCron(String id, String name) => EngineCronJob(
  id: id,
  name: name,
  scheduleExpr: '0 9 * * *',
  prompt: 'Morning check',
);

Future<FolioController> _bootController(RecordingStubGateway gw) async {
  final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  await c.bootstrap('/tmp/bistre-test');
  return c;
}
