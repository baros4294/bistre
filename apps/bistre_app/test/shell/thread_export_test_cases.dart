import 'dart:io';

import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled, tapVisible;
import '../support/test_helpers.dart';

void registerThreadExportTests() {
  test('export helpers map markdown, html, and json extensions/filters', () {
    for (final (f, ext, k) in const [
      ('markdown', 'md', L10nKey.fileFilterMarkdown),
      ('html', 'html', L10nKey.fileFilterHtml),
      ('json', 'json', L10nKey.fileFilterJson),
    ]) {
      expect(
        (
          exportFileExtension(f),
          exportFileFilterKey(f),
          defaultExportFileName('My Chat!', f),
        ),
        (ext, k, 'My-Chat.$ext'),
      );
    }
  });

  testWidgets('thread export header menu triggers localized HTML save', (
    t,
  ) async {
    final dir = Directory.systemTemp.createTempSync('bistre_export_ui_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final saves = <Map<String, Object?>>[];
    mockHostChannel(t, (call) {
      if (call.method == 'saveLocalFile') {
        final args = Map<String, Object?>.from(call.arguments as Map);
        saves.add(args);
        return '${dir.path}/${args['defaultName'] ?? 'out.txt'}';
      }
      return call.method == 'commitSavedFile' ? true : null;
    });
    final gw = RecordingStubGateway();
    final th = gw.seedThread(title: 'Export Notes', updatedAtMs: 2000);
    final u = gw.seedNode(threadId: th.id, role: 'user', content: 'Hello');
    gw.seedNode(
      threadId: th.id,
      parentId: u.id,
      role: 'assistant',
      content: 'World',
    );
    gw.on<String>(
      'exportThread',
      (c) => switch (c.named['format']) {
        'html' => '<!DOCTYPE html><html><body>World</body></html>',
        'json' => '{"format_version":2,"threads":[]}',
        _ => '# Export Notes\n\n## You\n\nHello\n',
      },
    );
    await withShell(t, gw: gw, (s) async {
      await tapSettled(
        t,
        find.descendant(
          of: find.byType(ChatHeaderActions),
          matching: find.bySemanticsLabel(s.t(L10nKey.shellHeaderChatActions)),
        ),
      );
      for (final fmt in ChatExportFormat.values) {
        expect(find.text(s.t(fmt.inspectorKey)), findsOneWidget);
      }
      await tapSettled(t, find.text(s.t(L10nKey.chatInspectorExportHtml)));
      expect(
        (
          gw.callsTo('exportThread').last.named['format'],
          saves.last['defaultName'],
          saves.last['filterLabel'],
          saves.last['filterSpec'],
        ),
        ('html', 'Export-Notes.html', s.t(L10nKey.fileFilterHtml), '*.html'),
      );
      final written = await t.runAsync(() async {
        await s.controller.exportActiveThreadToFileOrClipboard(
          'html',
          saveTitle: s.t(L10nKey.chatInspectorExportHtml),
          filterLabel: s.t(L10nKey.fileFilterHtml),
        );
        return File('${dir.path}/Export-Notes.html').readAsString();
      });
      expect(written, contains('<!DOCTYPE html>'));
    });
  });

  testWidgets('command palette filters and triggers markdown export', (
    t,
  ) async {
    final dir = Directory.systemTemp.createTempSync('bistre_export_pal_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final saves = <Map<String, Object?>>[];
    mockHostChannel(t, (call) {
      if (call.method == 'saveLocalFile') {
        final args = Map<String, Object?>.from(call.arguments as Map);
        saves.add(args);
        return '${dir.path}/${args['defaultName'] ?? 'out.txt'}';
      }
      return call.method == 'commitSavedFile' ? true : null;
    });
    final gw = RecordingStubGateway();
    final th = gw.seedThread(title: 'Export Notes', updatedAtMs: 2000);
    gw.seedNode(threadId: th.id, role: 'user', content: 'Hello');
    gw.on<String>('exportThread', (_) => '# Export Notes\n');
    await withShell(t, gw: gw, (s) async {
      s.controller.toggleCommandPalette();
      await t.pumpAndSettle();
      await t.enterText(
        find.descendant(
          of: find.byType(CommandPalette),
          matching: find.byType(EditableText),
        ),
        'export',
      );
      await t.pumpAndSettle();
      for (final fmt in ChatExportFormat.values) {
        expect(find.text(s.t(fmt.paletteKey)), findsOneWidget);
      }
      await tapVisible(t, find.text(s.t(L10nKey.paletteExportMarkdown)));
      expect(
        (
          gw.callsTo('exportThread').last.named['format'],
          saves.last['defaultName'],
          saves.last['filterLabel'],
        ),
        ('markdown', 'Export-Notes.md', s.t(L10nKey.fileFilterMarkdown)),
      );
    });
  });
}
