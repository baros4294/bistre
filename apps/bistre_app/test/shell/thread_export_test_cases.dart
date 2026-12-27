import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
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
        expect(find.text(s.t(fmt.inspectorKey)), findsNothing);
      }
      await tapSettled(t, find.text(s.t(L10nKey.chatInspectorExportSection)));
      expect(
        find.byKey(const ValueKey<String>('thread_export_sheet')),
        findsOneWidget,
      );
      await tapSettled(
        t,
        find.byKey(const ValueKey<String>('export_format_html')),
      );
      await tapSettled(t, find.text(s.t(L10nKey.chatExportScopeAll)));
      await tapSettled(
        t,
        find.byKey(const ValueKey<String>('export_include_thinking')),
      );
      await tapSettled(
        t,
        find.byKey(const ValueKey<String>('export_include_tools')),
      );
      await tapSettled(
        t,
        find.byKey(const ValueKey<String>('thread_export_confirm')),
      );
      final call = gw.callsTo('exportThread').last;
      expect(
        (
          call.named['format'],
          call.named['branchScope'],
          call.named['includeThinking'],
          call.named['includeTools'],
          saves.last['defaultName'],
          saves.last['filterLabel'],
          saves.last['filterSpec'],
        ),
        (
          'html',
          'all_branches',
          false,
          false,
          'Export-Notes.html',
          s.t(L10nKey.fileFilterHtml),
          '*.html',
        ),
      );
      final written = await t.runAsync(() async {
        await s.controller.threadTransferController
            .exportActiveThreadToFileOrClipboard(
              'html',
              saveTitle: s.t(L10nKey.chatInspectorExportHtml),
              filterLabel: s.t(L10nKey.fileFilterHtml),
              branchScope: 'all_branches',
              includeThinking: false,
              includeTools: false,
            );
        return File('${dir.path}/Export-Notes.html').readAsString();
      });
      expect(written, contains('<!DOCTYPE html>'));
    });
  });

  testWidgets(
    'adaptive overflow menu omits wide header tools and shows them on narrow viewports',
    (t) async {
      RecordingStubGateway seeded() {
        final gw = RecordingStubGateway();
        final th = gw.seedThread(title: 'Export Notes', updatedAtMs: 2000);
        gw.seedNode(threadId: th.id, role: 'user', content: 'Hello');
        return gw;
      }

      await withShell(t, gw: seeded(), (s) async {
        await tapSettled(
          t,
          find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.bySemanticsLabel(
              s.t(L10nKey.shellHeaderChatActions),
            ),
          ),
        );
        expect(find.text(s.t(L10nKey.shellHeaderSearchMessages)), findsNothing);
        expect(find.text(s.t(L10nKey.studioTitle)), findsNothing);
        expect(find.text(s.t(L10nKey.threadPin)), findsNothing);
        expect(find.text(s.t(L10nKey.threadRegenerateTitle)), findsNothing);
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsOneWidget);
        expect(
          find.text(s.t(L10nKey.chatInspectorExportSection)),
          findsOneWidget,
        );
        final desktopMenu = find.ancestor(
          of: find.text(s.t(L10nKey.shortcutPalette)),
          matching: find.byType(SingleChildScrollView),
        );
        expect(
          find.descendant(of: desktopMenu, matching: find.byType(FolioDivider)),
          findsOneWidget,
        );
      });

      await withShell(t, gw: seeded(), layout: ShellLayout.phone, (s) async {
        await tapSettled(
          t,
          find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.bySemanticsLabel(
              s.t(L10nKey.shellHeaderChatActions),
            ),
          ),
        );
        expect(
          find.text(s.t(L10nKey.shellHeaderSearchMessages)),
          findsOneWidget,
        );
        expect(find.text(s.t(L10nKey.studioTitle)), findsOneWidget);
        expect(find.text(s.t(L10nKey.threadPin)), findsOneWidget);
        expect(find.text(s.t(L10nKey.threadRegenerateTitle)), findsOneWidget);
        expect(
          find.text(s.t(L10nKey.chatInspectorExportSection)),
          findsOneWidget,
        );
        await tapSettled(t, find.text(s.t(L10nKey.studioTitle)));
        expect(s.controller.studioPaneOpen, isTrue);
      });
    },
  );

  testWidgets(
    'ThreadExportSheet renders without overflow at 200% text scale in RTL',
    (t) async {
      final gw = RecordingStubGateway();
      final th = gw.seedThread(title: 'Export Notes', updatedAtMs: 2000);
      gw.seedNode(threadId: th.id, role: 'user', content: 'Hello');
      await withShell(
        t,
        gw: gw,
        layout: ShellLayout.phone,
        locale: 'ar',
        scale: 2.0,
        (s) async {
          await tapSettled(
            t,
            find.descendant(
              of: find.byType(ChatHeaderActions),
              matching: find.bySemanticsLabel(
                s.t(L10nKey.shellHeaderChatActions),
              ),
            ),
          );
          await tapSettled(
            t,
            find.text(s.t(L10nKey.chatInspectorExportSection)),
          );
          expect(
            find.byKey(const ValueKey<String>('thread_export_sheet')),
            findsOneWidget,
          );
          expect(t.takeException(), isNull);
          await tapSettled(t, find.text(s.t(L10nKey.threadCancel)));
          expect(
            find.byKey(const ValueKey<String>('thread_export_sheet')),
            findsNothing,
          );
        },
      );
    },
  );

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
      expect(find.text(s.t(L10nKey.paletteExportChat)), findsOneWidget);
      await tapVisible(t, find.text(s.t(L10nKey.paletteExportChat)));
      expect(find.byKey(const ValueKey('thread_export_sheet')), findsOneWidget);
      await tapSettled(t, find.byKey(const ValueKey('thread_export_confirm')));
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

  testWidgets(
    'CommandPalette hides Export Chat on empty threads and shows it once messages exist',
    (t) async {
      final gw = RecordingStubGateway();
      final emptyThread = gw.seedThread(
        title: 'Blank Draft',
        updatedAtMs: 2000,
      );
      final filledThread = gw.seedThread(
        title: 'Filled Chat',
        updatedAtMs: 1000,
      );
      gw.seedNode(threadId: filledThread.id, role: 'user', content: 'Hello');
      await withShell(t, gw: gw, (s) async {
        expect(s.controller.activeThread?.id, emptyThread.id);
        s.controller.toggleCommandPalette();
        await t.pumpAndSettle();
        final pal = find.byType(CommandPalette);
        expect(
          find.descendant(
            of: pal,
            matching: find.text(s.t(L10nKey.paletteExportChat)),
          ),
          findsNothing,
        );
        s.controller.closeCommandPalette();
        await t.pumpAndSettle();

        await s.controller.selectThread(filledThread.id);
        await t.pumpAndSettle();
        s.controller.toggleCommandPalette();
        await t.pumpAndSettle();
        expect(
          find.descendant(
            of: pal,
            matching: find.text(s.t(L10nKey.paletteExportChat)),
          ),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'CommandPalette Quick Actions lead with New chat, unify Studio, and distinguish search icons',
    (t) async {
      final gw = RecordingStubGateway();
      final th = gw.seedThread(title: 'Daily Notes', updatedAtMs: 2000);
      gw.seedNode(threadId: th.id, role: 'user', content: 'Daily note');
      await withShell(t, gw: gw, (s) async {
        s.controller.toggleCommandPalette();
        await t.pumpAndSettle();
        final pal = find.byType(CommandPalette);
        final rows = find.descendant(of: pal, matching: find.byType(InkText));
        final labels = t
            .widgetList<InkText>(rows)
            .map((w) => w.data)
            .toList(growable: false);
        final actionsIdx = labels.indexOf(s.t(L10nKey.paletteSectionActions));
        expect(actionsIdx, greaterThanOrEqualTo(0));
        final firstActionLabel = labels
            .skip(actionsIdx + 1)
            .firstWhere((label) => int.tryParse(label) == null);
        expect(firstActionLabel, s.t(L10nKey.shortcutNewFolio));
        expect(
          find.descendant(
            of: pal,
            matching: find.text(s.t(L10nKey.shortcutTheme)),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: pal,
            matching: find.text(s.t(L10nKey.studioTitle)),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: pal,
            matching: find.text(s.t(L10nKey.paletteExportChat)),
          ),
          findsOneWidget,
        );

        BistreUiIcon iconFor(L10nKey key) {
          final tile = find.ancestor(
            of: find.descendant(of: pal, matching: find.text(s.t(key))),
            matching: find.byType(Row),
          );
          return t
              .widget<BistreIcon>(
                find
                    .descendant(
                      of: tile.first,
                      matching: find.byType(BistreIcon),
                    )
                    .first,
              )
              .icon;
        }

        expect(iconFor(L10nKey.shortcutFindInChat), BistreUiIcon.search);
        expect(iconFor(L10nKey.shortcutSearch), BistreUiIcon.chat);
        expect(
          iconFor(L10nKey.shortcutFindInChat),
          isNot(iconFor(L10nKey.shortcutSearch)),
        );
      });
    },
  );

  testWidgets(
    'CommandPalette matches settings search and ellipsizes long assistant subtitles without overflow',
    (t) async {
      const longSubtitle =
          'Reviews distributed systems architecture, SQLite concurrency '
          'invariants, and cross-platform layout stability across narrow viewports';
      final gw = RecordingStubGateway();
      gw.assistants.add(
        const EngineAssistant(
          id: 'asst_long_subtitle',
          name: 'Systems Reviewer',
          roleSubtitle: longSubtitle,
          systemPrompt: 'Review architecture carefully.',
          defaultMode: 'chat',
          badgeCode: 'SR',
          isBuiltin: false,
          createdAtMs: 2,
        ),
      );
      await withShell(t, gw: gw, (s) async {
        s.controller.toggleCommandPalette();
        await t.pumpAndSettle();
        final pal = find.byType(CommandPalette);
        final subtitleFinder = find.descendant(
          of: pal,
          matching: find.text(longSubtitle),
        );
        expect(subtitleFinder, findsOneWidget);
        final subtitleWidget = t.widget<Text>(subtitleFinder);
        expect(subtitleWidget.maxLines, 1);
        expect(subtitleWidget.overflow, TextOverflow.ellipsis);
        expect(
          t.getRect(subtitleFinder).right,
          lessThanOrEqualTo(t.getRect(pal).right),
        );
        expect(t.takeException(), isNull);

        await t.enterText(
          find.descendant(of: pal, matching: find.byType(EditableText)),
          'settings',
        );
        await t.pumpAndSettle();
        final settingsEntry = find.descendant(
          of: pal,
          matching: find.text(s.t(L10nKey.shortcutSettings)),
        );
        expect(settingsEntry, findsOneWidget);
        expect(
          find.descendant(
            of: pal,
            matching: find.text(s.t(L10nKey.settingsTabProviders)),
          ),
          findsNothing,
        );
        await tapVisible(t, settingsEntry);
        expect(find.byType(CommandPalette), findsNothing);
        expect(s.controller.settingsOpen, isTrue);
      });
    },
  );
}
