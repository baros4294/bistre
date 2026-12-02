import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/bistre_controls.dart';
import 'package:bistre_app/design/bistre_icons.dart';
import 'package:bistre_app/design/bistre_theme.dart';
import 'package:bistre_app/design/math_font_gate.dart';
import 'package:bistre_app/features/chat/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/math_folio_view.dart';
import 'package:bistre_app/features/settings/model_picker_field.dart';
import 'package:bistre_app/features/shell/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/shell_harness.dart';

void main() {
  group('Provider readiness and local file policy', () {
    test('EngineProvider.isReady requires an API key only when requiresApiKey is true', () {
      const openRouterNoKey = EngineProvider(
        id: 'openrouter',
        name: 'OpenRouter',
        dialect: 'custom_openai',
        baseUrl: 'https://openrouter.ai/api/v1',
        defaultModel: '',
        keyHint: '',
        hasApiKey: false,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        createdAtMs: 1,
        updatedAtMs: 1,
      );
      expect(openRouterNoKey.isReady, isFalse);

      const localServerNoKey = EngineProvider(
        id: 'local',
        name: 'Local',
        dialect: 'custom_openai',
        baseUrl: 'http://127.0.0.1:11434/v1',
        defaultModel: 'local-m',
        keyHint: '',
        hasApiKey: false,
        requiresApiKey: false,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        createdAtMs: 1,
        updatedAtMs: 1,
      );
      expect(localServerNoKey.isReady, isTrue);
    });

    test('isSafeLocalFile rejects blocked extensions, trailing dots/spaces, and UNC paths', () {
      final dir = Directory.systemTemp.createTempSync('bistre_safe_file_');
      addTearDown(() => dir.deleteSync(recursive: true));

      final safe = File('${dir.path}${Platform.pathSeparator}note.txt')
        ..writeAsStringSync('ok');
      final exe = File('${dir.path}${Platform.pathSeparator}run.exe')
        ..writeAsStringSync('bin');

      expect(BistreDesktopHost.isSafeLocalFile(safe.path), isTrue);
      expect(BistreDesktopHost.isSafeLocalFile(exe.path), isFalse);
      expect(BistreDesktopHost.isSafeLocalFile('${exe.path}.'), isFalse);
      expect(BistreDesktopHost.isSafeLocalFile('${exe.path} '), isFalse);
      expect(
        BistreDesktopHost.isSafeLocalFile(r'\\server\share\note.txt'),
        isFalse,
      );
    });
  });

  group('Theme equality, math parser, and markdown streaming', () {
    test('BistreThemeData equality includes syntaxThemeId', () {
      final a = BistreThemeData.resolve(
        isDark: false,
        themeId: 'warm_sepia',
        syntaxThemeId: 'warm_sepia',
      );
      final b = BistreThemeData.resolve(
        isDark: false,
        themeId: 'warm_sepia',
        syntaxThemeId: 'github_dark',
      );
      expect(a == b, isFalse);
    });

    test('MathFolioView symbol substitution preserves longer commands', () {
      final rendered = MathFolioView.renderInlineUnicode(
        r'\leftarrow \subseteq \left( x \right) \le y',
      );
      expect(rendered, contains('\u2190'));
      expect(rendered, contains('\u2286'));
      expect(rendered, contains('\u2264'));
      expect(rendered, isNot(contains('\u2264ftarrow')));
      expect(rendered, isNot(contains('\u2282eq')));
    });

    testWidgets(
      'MathFolioView caps recursion depth and Markdown handles currency + empty fence',
      (tester) async {
        await tester.runAsync(() async {
          await MathFontGate.ensureLoaded(
            source: Future<ByteData>.value(
              ByteData.sublistView(
                File('assets/fonts/noto-sans-math-regular.ttf')
                    .readAsBytesSync(),
              ),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pump();
        final l10n = loadShellCatalogs();
        final deep =
            '${List<String>.filled(40, r'\frac{1}{').join()}x${List<String>.filled(40, '}').join()}';

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: BistreLocalizations(
              controller: l10n,
              child: BistreTheme(
                data: BistreThemeData.resolve(isDark: false),
                child: Column(
                  children: [
                    MathFolioView(latex: deep, onCopyLatex: (_) {}),
                    MarkdownFolioView(
                      markdown: '```\n```\nAfter empty fence\n\nPrice \$10 and \$x^2\$',
                      onCopyCode: (_) {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          find.textContaining('After empty fence', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.textContaining('Price \$10', findRichText: true),
          findsOneWidget,
        );
      },
    );
  });

  group('Shell, settings, studio, and user-message regressions', () {
    testWidgets(
      'Pre-boot persistWindowBounds and updateSettings do not touch gateway or leak diagnostic',
      (tester) async {
        final gateway = FakeEngineGateway(seedConnectedOpenAi: true);
        final ctrl = FolioController(
          gateway: gateway,
          defaultThreadTitle: 'New chat',
        );
        addTearDown(ctrl.dispose);

        await ctrl.persistWindowBounds(
          const DesktopWindowBounds(
            x: 10,
            y: 20,
            width: 1200,
            height: 800,
            maximized: false,
          ),
        );
        await ctrl.updateSettings(ctrl.settings.copyWith(sidebarOpen: false));
        await tester.pump(const Duration(milliseconds: 500));
        expect(gateway.callsTo('saveSettings'), isEmpty);

        await ctrl.bootstrap('memory');
        expect(ctrl.bootState, BootState.ready);
        expect(ctrl.lastDiagnosticKey, isNull);
      },
    );

    testWidgets(
      'Worldbook switch preserves Lorebook V3 fields and charx export button is shown',
      (tester) async {
        final gateway = FakeEngineGateway(seedConnectedOpenAi: true);
        await gateway.upsertStoryEntry(
          const EngineStoryEntry(
            id: 'e1',
            name: 'Archive',
            content: 'Secret lore',
            keys: <String>['archive'],
            secondaryKeys: <String>['vault'],
            selectiveLogic: 'not_any',
            constant: true,
            insertionOrder: 42,
            depth: 3,
          ),
        );
        await gateway.upsertCharacterCard(
          const EngineCharacterCard(
            id: 'card-1',
            name: 'Ada',
            description: 'Archivist',
          ),
        );
        final shell = await ShellHarness.pump(tester, gateway: gateway);
        shell.controller.openSettings(SettingsTab.worldBook);
        await tester.pumpAndSettle();

        final sw = find.byType(BistreSwitch).first;
        await tester.ensureVisible(sw);
        await tester.pumpAndSettle();
        await tester.tap(sw);
        await tester.pumpAndSettle();

        final entries = await gateway.listStoryEntries();
        expect(entries.single.enabled, isFalse);
        expect(entries.single.constant, isTrue);
        expect(entries.single.selectiveLogic, 'not_any');
        expect(entries.single.insertionOrder, 42);
        expect(entries.single.depth, 3);
        expect(entries.single.secondaryKeys, <String>['vault']);

        final charxBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreIconButton &&
              w.semanticsLabel == shell.t(L10nKey.storyExportCharx),
        );
        expect(charxBtn, findsOneWidget);
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets('RunsDockPanel displays active thread todos', (tester) async {
      final gateway = FakeEngineGateway(seedConnectedOpenAi: true);
      final thread = gateway.seedThread(title: 'Build', updatedAtMs: 1000);
      gateway.threadTodos[thread.id] = const <EngineThreadTodoItem>[
        EngineThreadTodoItem(
          id: '1',
          content: 'Audit storage',
          status: 'completed',
        ),
        EngineThreadTodoItem(
          id: '2',
          content: 'Verify gallery',
          status: 'in_progress',
        ),
      ];
      final shell = await ShellHarness.pump(tester, gateway: gateway);
      await shell.controller.selectThread(thread.id);
      shell.controller.setStudioTab(StudioTab.runs);
      await tester.pumpAndSettle();

      expect(find.text('Audit storage'), findsOneWidget);
      expect(find.text('Verify gallery'), findsOneWidget);
    });

    testWidgets(
      'ModelPickerField click selects dropdown item without premature blur',
      (tester) async {
        final gateway = FakeEngineGateway(seedConnectedOpenAi: true);
        final l10n = loadShellCatalogs();
        final ctrl = FolioController(
          gateway: gateway,
          defaultThreadTitle: 'New chat',
        );
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('memory');
        await ctrl.fetchModelsForProvider('openai');

        final textCtrl = TextEditingController();
        final focus = FocusNode();
        addTearDown(textCtrl.dispose);
        addTearDown(focus.dispose);
        String? picked;

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: BistreLocalizations(
              controller: l10n,
              child: BistreTheme(
                data: BistreThemeData.resolve(isDark: false),
                child: Overlay(
                  initialEntries: <OverlayEntry>[
                    OverlayEntry(
                      builder: (_) => Align(
                        alignment: AlignmentDirectional.topStart,
                        child: SizedBox(
                          width: 320,
                          child: ModelPickerField(
                            controller: ctrl,
                            providerId: 'openai',
                            textController: textCtrl,
                            focusNode: focus,
                            placeholder: 'Choose model',
                            onSelectedModel: (v) => picked = v,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byType(EditableText));
        await tester.pumpAndSettle();
        await tester.tap(find.text('o4-mini'));
        await tester.pumpAndSettle();

        expect(picked, 'o4-mini');
        expect(textCtrl.text, 'o4-mini');
      },
    );

    testWidgets('AssistantIcon renders custom emoji slug', (tester) async {
      const owl = '\u{1F989}';
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.resolve(isDark: false),
            child: const AssistantIcon(iconSlug: 'emoji:$owl', size: 20),
          ),
        ),
      );
      expect(find.text(owl), findsOneWidget);
    });

    testWidgets(
      'User message Regenerate calls regenerateReply and Stop shows immediately',
      (tester) async {
        final gateway = FakeEngineGateway(seedConnectedOpenAi: true);
        final thread = gateway.seedThread(title: 'Retry', updatedAtMs: 1000);
        final user = gateway.seedNode(
          threadId: thread.id,
          role: 'user',
          content: 'Try again please',
        );
        final shell = await ShellHarness.pump(tester, gateway: gateway);
        await shell.controller.selectThread(thread.id);
        await tester.pumpAndSettle();

        final regenBtn = find.byWidgetPredicate(
          (w) =>
              w is BistreIconButton &&
              w.semanticsLabel == shell.t(L10nKey.chatActionRegenerate),
        );
        expect(regenBtn, findsOneWidget);

        gateway.gate('regenerateReply');
        await tester.tap(regenBtn);
        await tester.pump();

        expect(shell.controller.isStreaming, isTrue);
        expect(
          find.bySemanticsLabel(shell.t(L10nKey.chatActionStop)),
          findsOneWidget,
        );

        gateway.release('regenerateReply');
        await tester.pumpAndSettle();
        expect(
          gateway.callsTo('regenerateReply').single.args['userNodeId'],
          user.id,
        );
      },
    );

    testWidgets(
      'Providers & Keys exposes Import share code, direct model settings, and permanent model deletion',
      (tester) async {
        final gateway = FakeEngineGateway(seedConnectedOpenAi: true);
        final shell = await ShellHarness.pump(tester, gateway: gateway);
        await shell.controller.fetchModelsForProvider('openai');
        shell.controller.openSettings();
        await tester.pumpAndSettle();

        expect(
          find.text(shell.t(L10nKey.providerImportShareCode)),
          findsWidgets,
        );
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is BistreIconButton &&
                w.semanticsLabel == shell.t(L10nKey.providerModelSettings),
          ),
          findsNWidgets(3),
        );
        expect(find.textContaining('Restore hidden'), findsNothing);

        await shell.controller.removeModelForProvider('openai', 'o4-mini');
        await tester.pumpAndSettle();
        expect(
          shell.controller
              .modelsForProvider('openai')
              .map((m) => m.id)
              .toList(),
          <String>['gpt-4.1'],
        );
        final cached = await gateway.getKvMeta('provider.cached_models:openai');
        expect(cached, contains('gpt-4.1'));
        expect(cached, isNot(contains('o4-mini')));
      },
    );
  });
}
