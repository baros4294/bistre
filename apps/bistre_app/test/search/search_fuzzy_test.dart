import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/layout/fuzzy_search.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/settings/agent/memory_skills_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/shared/settings_search.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/settings_fixtures.dart' show exerciseEscapeAndConfirm;
import '../support/settings_projection_stub.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

EngineProviderModel _m(String id, String name) =>
    EngineProviderModel(id: id, displayName: name);

Future<void> _tap(WidgetTester t, Finder f) async {
  await t.tap(f);
  await t.pumpAndSettle();
}

Future<void> _type(WidgetTester t, Finder f, String text) async {
  await t.enterText(f, text);
  await t.pumpAndSettle();
}

Future<ShellHarness> _pumpShell(
  WidgetTester tester, {
  RecordingStubGateway? gateway,
  bool settle = false,
}) async {
  final shell = await ShellHarness.pump(
    tester,
    gateway: gateway,
    settle: settle,
  );
  addTearDown(shell.dispose);
  return shell;
}

Future<(TextEditingController, List<String>)> _pumpModelPicker(
  WidgetTester tester, {
  bool prefetch = false,
}) async {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true)
    ..on<List<EngineProviderModel>>(
      'fetchProviderModels',
      (_) => [
        _m(kTestChatModel, kTestChatModelName),
        _m(kTestMiniModel, kTestMiniModelName),
        _m('test-reasoning-mini', 'Test Reasoning Mini'),
      ],
    );
  final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
  final text = TextEditingController();
  final focus = FocusNode();
  addTearDown(() async {
    text.dispose();
    focus.dispose();
    ctrl.dispose();
    await gw.shutdown();
  });
  await ctrl.lifecycleController.bootstrap('memory');
  if (prefetch) await ctrl.fetchModelsForProvider('openai');
  final picked = <String>[];
  await pumpFresh(
    tester,
    Align(
      alignment: AlignmentDirectional.topCenter,
      child: SizedBox(
        width: 360,
        child: ModelPickerField(
          controller: ctrl,
          providerId: 'openai',
          textController: text,
          focusNode: focus,
          placeholder: 'Model',
          onSelectedModel: picked.add,
        ),
      ),
    ),
    settle: true,
  );
  return (text, picked);
}

void main() {
  group('fuzzy search index & picker', () {
    test('ranks Vietnamese unaccented, Arabic folded, path acronyms, reordered, prefix, and subsequence hits', () {
      const path = 'apps/bistre_app/lib/features/chat/markdown_folio_view.dart';
      final index = FuzzySearchIndex<String>(const [
        'Cài đặt',
        'Đóng cửa sổ',
        'الإعدادات',
        'Settings',
        'Dark Theme',
        path,
      ], fieldsOf: (s) => [s]);
      for (final (q, want) in const [
        ('cai dat', 'Cài đặt'),
        ('dong', 'Đóng cửa sổ'),
        ('الاعدادات', 'الإعدادات'),
        ('اعدادات', 'الإعدادات'),
        ('إعدادات', 'الإعدادات'),
        ('set', 'Settings'),
        ('mfv', path),
        ('theme dark', 'Dark Theme'),
      ]) {
        expect(index.search(q).first, want);
      }
      expect(index.search('sxt'), isEmpty);
      List<String> rank(List<String> xs, String q) =>
          fuzzyFilter<String>(xs, q, (s) => [s]);
      expect(rank(const ['OpenRouter', 'Anthropic'], ''), const [
        'OpenRouter',
        'Anthropic',
      ]);
      expect(rank(const ['Anthropic'], 'xyz'), isEmpty);
      expect(
        rank(const ['OpenRouter', 'OpenAI', 'Anthropic', 'DeepSeek'], 'oai'),
        const ['OpenAI'],
      );
      expect(
        rank(const ['My Anthropic Proxy', 'Anthropic'], 'anth').first,
        'Anthropic',
      );
    });

    test('cached index pre-filters by charMask and scales linearly with catalog size', () {
      FuzzySearchIndex<String> buildIndex(
        int count,
      ) => FuzzySearchIndex<String>(<String>[
        for (var i = 0; i < count; i++)
          'vendor_${i % 12}/model-series-${i % 25}-v${i % 5}-${i.toString().padLeft(3, '0')}',
      ], fieldsOf: (m) => <String>[m, m.split('/').first]);

      final queries =
          'v|ve|ven|model-series-12|ms12|vendor_3 v2|series 042|zzz_no_hit'
              .split('|');

      int runSuite(FuzzySearchIndex<String> index, int catalogSize) {
        var totalScored = 0;
        for (final q in queries) {
          final hits = index.search(q);
          final scored = index.debugLastScoredEntries;
          totalScored += scored;
          expect(scored, lessThanOrEqualTo(catalogSize));
          if (q == 'model-series-12') expect(hits, isNotEmpty);
          if (q == 'zzz_no_hit') {
            expect(hits, isEmpty);
            expect(scored, 0);
          }
          if (q == 'series 042') {
            expect(scored, lessThan(catalogSize));
          }
        }
        expect(index.search('').length, catalogSize);
        expect(index.debugLastScoredEntries, 0);
        return totalScored;
      }

      final smallWork = runSuite(buildIndex(400), 400);
      final largeWork = runSuite(buildIndex(1600), 1600);
      expect(smallWork, greaterThan(0));
      expect(largeWork / smallWork, lessThanOrEqualTo(6.0));
    });

    testWidgets('VerticalFuzzyPicker filters across desktop, phone 200%, RTL', (
      tester,
    ) async {
      const searchKey = ValueKey<String>('test_fuzzy_search');
      final l10n = loadShellCatalogs();
      for (final (sz, sc, loc) in const [
        (Size(1280, 820), 1.0, 'en'),
        (Size(360, 740), 2.0, 'en'),
        (Size(360, 740), 2.0, 'ar'),
      ]) {
        l10n.setLocale(loc);
        String? picked;
        await pumpFresh(
          tester,
          Center(
            child: SizedBox(
              width: sz.width - 32,
              child: VerticalFuzzyPicker<LabIconEntry>(
                searchFieldKey: searchKey,
                items: LabIconCatalog.all,
                searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchIcons),
                labelOf: (e) => e.displayName,
                searchFieldsOf: (e) => [e.displayName, e.slug],
                isSelected: (e) => e.slug == picked,
                onSelected: (e) => picked = e.slug,
              ),
            ),
          ),
          size: sz,
          textScale: sc,
          locale: loc,
          settle: true,
        );
        await _type(tester, find.byKey(searchKey), 'anth');
        await _tap(tester, find.text('Anthropic'));
        expect(picked, 'anthropic');
        expect(tester.takeException(), isNull);
      }
    });
  });

  group('mentions, message reveal, and search surfaces', () {
    testWidgets('the @ menu reads the workspace once, off the keystroke path', (
      tester,
    ) async {
      final shell = await _pumpShell(tester);
      final dir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('bistre_mention_'),
      );
      if (dir == null) throw StateError('no temp dir');
      addTearDown(() => dir.deleteSync(recursive: true));
      await tester.runAsync(() async {
        await File('${dir.path}${Platform.pathSeparator}notes.md')
            .writeAsString('x');
        await shell.controller.setWorkspaceRootPath(dir.path);
      });
      expect(shell.controller.threadWorkspaceController.workspaceEntryLoads, 0);
      final input = find.byType(EditableText).last;
      for (final text in const ['@', '@n', '@no', '@not']) {
        await tester.enterText(input, text);
        await pumpUntilFound(tester, find.text('@file:notes.md'));
      }
      expect(shell.controller.threadWorkspaceController.workspaceEntryLoads, 1);
      expect(find.text('@file:notes.md'), findsOneWidget);
      await tester.enterText(input, '');
      await pumpFrames(tester);
    });

    testWidgets('a search hit or pinned reply opens at that exact message', (
      tester,
    ) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final chat = await seedConversation(
        gw,
        title: 'Long',
        messages: 14,
        body: (i) => 'marker-$i\n\n${'Line of text. ' * 40}',
      );
      final ids = gw.nodesOf(chat.id).map((n) => n.id).toList();
      final shell = await _pumpShell(tester, gateway: gw);
      await pumpFrames(tester, 2);
      expect(find.textContaining('marker-2'), findsNothing);
      await shell.controller.revealNode(chat.id, ids[2]);
      await pumpFrames(tester, 2);
      final target = find.textContaining('marker-2');
      expect(target, findsOneWidget);
      final view = tester.getRect(find.bySubtype<CustomScrollView>().last);
      expect(view.overlaps(tester.getRect(target.first)), isTrue);
    });

    test("settings search covers every page's own labels", () {
      const cases = <L10nKey, SettingsTab>{
        L10nKey.settingsAssistantsDefaultProvider: SettingsTab.defaultModels,
        L10nKey.automationsTitle: SettingsTab.agent,
        L10nKey.skillsTitle: SettingsTab.agent,
        L10nKey.settingsTabShortcuts: SettingsTab.general,
        L10nKey.settingsLanguageHeading: SettingsTab.general,
        L10nKey.settingsDesktopSystemTray: SettingsTab.general,
        L10nKey.settingsAppearanceChatDensity: SettingsTab.appearance,
        L10nKey.providerFieldBaseUrl: SettingsTab.providers,
        L10nKey.settingsHistoryLimit: SettingsTab.defaultModels,
      };
      final entries = settingsSearchEntries(
        buildStubSettingsProjection(RecordingStubGateway()),
      );
      for (final e in cases.entries) {
        expect(
          entries.any(
            (entry) =>
                entry.tab == e.value &&
                (entry.labelL10nKey ?? L10nKey.tryFromKey(entry.labelKey)) ==
                    e.key,
          ),
          isTrue,
          reason: 'L10nKey(#${e.key.index})',
        );
      }
    });

    testWidgets(
      'settings search names matched setting and chat filter echoes query',
      (tester) async {
        final shell = await _pumpShell(tester, settle: true);
        shell.controller.setSidebarFilter('zebra');
        await tester.pumpAndSettle();
        expect(find.text('zebra'), findsOneWidget);
        shell.controller.openSettings();
        await tester.pumpAndSettle();
        final search = find.ancestor(
          of: find.text(shell.t(L10nKey.settingsSearchPlaceholder)),
          matching: find.byType(QuillInput),
        );
        await _type(
          tester,
          find.descendant(of: search, matching: find.byType(EditableText)),
          'your name',
        );
        expect(find.text(shell.t(L10nKey.settingsProfileName)), findsWidgets);
      },
    );
  });

  group('model picker & combobox', () {
    test(
      'every model a provider lists can be picked, not only the first 60',
      () {
        final models = <EngineProviderModel>[
          for (var i = 0; i < 150; i++) _m('model-$i', 'Model $i'),
        ];
        final all = modelPickerMatches(models, const <String>{}, '');
        expect(all.length, 150);
        expect(all.last.id, 'model-149');
        final filtered = modelPickerMatches(models, const <String>{
          'model-14',
        }, 'model-14');
        final ids = filtered.map((m) => m.id).toList();
        expect(ids, isNot(contains('model-14')));
        expect(
          ids.take(10),
          containsAll(<String>[for (var i = 140; i < 150; i++) 'model-$i']),
          reason: 'model-140 .. model-149 rank first',
        );
        expect(
          ids,
          contains('model-104'),
          reason: 'fuzzy subsequence matches model-104',
        );
      },
    );

    testWidgets(
      'ModelPickerField lists on focus, filters, picks via arrows+Enter, keeps custom Enter, closes on Esc, and clicks without blur',
      (tester) async {
        final input = find.byType(EditableText);
        final (text, picked) = await _pumpModelPicker(tester);
        expect(input, findsOneWidget);
        await _tap(tester, input);
        expect(find.text(kTestMiniModel), findsOneWidget);
        await _type(tester, input, 'mini');
        expect(find.text(kTestChatModel), findsNothing);
        expect(find.text('test-reasoning-mini'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(picked, <String>['test-reasoning-mini']);
        expect(text.text, 'test-reasoning-mini');
        expect(find.text(kTestMiniModel), findsNothing);

        final (customText, customPicked) = await _pumpModelPicker(tester);
        await _tap(tester, input);
        await _type(tester, input, 'my-local-model');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(customPicked, <String>['my-local-model']);
        expect(customText.text, 'my-local-model');

        final (_, escPicked) = await _pumpModelPicker(tester);
        await _tap(tester, input);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text(kTestMiniModel), findsNothing);
        expect(escPicked, isEmpty);

        final (clickText, clickPicked) = await _pumpModelPicker(
          tester,
          prefetch: true,
        );
        await _tap(tester, input);
        await _tap(tester, find.text('test-reasoning-mini'));
        expect(clickPicked, <String>['test-reasoning-mini']);
        expect(clickText.text, 'test-reasoning-mini');
      },
    );

    testWidgets(
      'header model picker marks exceptions, filters providers and families, and overrides only the open chat',
      (tester) async {
        final gw = seedHeaderPickerGateway();
        final shell = await _pumpShell(tester, gateway: gw, settle: true);
        final ctrl = shell.controller;
        expect(ctrl.activeThread!.modelIdOverride ?? '', isEmpty);
        await ctrl.fetchModelsForProvider('openai');
        await ctrl.fetchModelsForProvider('extra_local');
        await tester.pumpAndSettle();

        await _tap(tester, find.byKey(const Key('composer_model_switcher')));
        expect(find.text(kTestChatModel), findsWidgets);
        expect(find.text('Google Gemini'), findsNothing);
        expect(
          find.textContaining(shell.t(L10nKey.chatModelAllFamilies)),
          findsOneWidget,
        );
        await _tap(
          tester,
          find.byKey(const ValueKey<String>('model_picker_provider_filter')),
        );
        expect(find.text('Google Gemini'), findsOneWidget);
        expect(
          find.text(shell.t(L10nKey.chatModelAllProviders)),
          findsOneWidget,
        );
        final localOption = find.text('Local Ollama');
        await tester.ensureVisible(localOption);
        await tester.pumpAndSettle();
        await _tap(tester, localOption);
        expect(find.text('deepseek/test-reasoner'), findsOneWidget);
        await _tap(tester, find.text('deepseek/test-reasoner'));
        expect(
          (
            ctrl.activeProvider?.id,
            ctrl.activeModelId,
            ctrl.activeThread!.providerIdOverride,
            ctrl.activeThread!.modelIdOverride,
            ctrl.settings.activeProviderId,
          ),
          (
            'extra_local',
            'deepseek/test-reasoner',
            'extra_local',
            'deepseek/test-reasoner',
            'openai',
          ),
        );
        await ctrl.providerCatalogController.setActiveProviderAndModel(
          'openai',
          'picked-model',
          forOpenChat: true,
        );
        await tester.pump();
        expect(
          (
            ctrl.activeThread!.providerIdOverride,
            ctrl.activeThread!.modelIdOverride,
          ),
          ('openai', 'picked-model'),
        );
      },
    );

    testWidgets(
      'VerticalFuzzyPicker renders 2px accentBrass focus border when search query is empty',
      (tester) async {
        const theme = BistreThemeData.warmSepia;
        await pumpFresh(
          tester,
          SizedBox(
            width: 320,
            child: VerticalFuzzyPicker<String>(
              items: const ['Alpha', 'Beta', 'Gamma'],
              labelOf: (s) => s,
              searchFieldsOf: (s) => [s],
              isSelected: (s) => s == 'Gamma',
              onSelected: (_) {},
              autofocus: true,
            ),
          ),
          settle: true,
        );

        bool hasBrassBorder(String label) => find
            .ancestor(
              of: find.text(label),
              matching: find.byWidgetPredicate((w) {
                if (w is! DecoratedBox) return false;
                final dec = w.decoration;
                if (dec is! BoxDecoration || dec.border is! Border) {
                  return false;
                }
                final b = dec.border! as Border;
                return b.top.color == theme.accentBrass && b.top.width == 2;
              }),
            )
            .evaluate()
            .isNotEmpty;

        expect(hasBrassBorder('Alpha'), isTrue);
        expect(hasBrassBorder('Beta'), isFalse);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(hasBrassBorder('Alpha'), isFalse);
        expect(hasBrassBorder('Beta'), isTrue);
      },
    );

    testWidgets(
      'VerticalFuzzyPicker fits tight bounded height without overflow and allows scrolling to tap items',
      (tester) async {
        String? picked;
        const items = <(String, String)>[
          ('', 'All providers'),
          ('openai', 'OpenAI'),
          ('gemini', 'Google Gemini'),
          ('extra_local', 'Local Ollama'),
        ];
        await pumpFresh(
          tester,
          Align(
            alignment: AlignmentDirectional.topStart,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: 416,
                maxHeight: 153.3,
              ),
              child: VerticalFuzzyPicker<(String, String)>(
                items: items,
                maxHeight: 140,
                labelOf: (item) => item.$2,
                searchFieldsOf: (item) => <String>[item.$2],
                isSelected: (item) => item.$1 == '',
                onSelected: (item) => picked = item.$1,
              ),
            ),
          ),
          settle: true,
        );

        expect(tester.takeException(), isNull);
        final localOption = find.text('Local Ollama');
        await tester.scrollUntilVisible(
          localOption,
          40,
          scrollable: find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        );
        await tester.pumpAndSettle();
        await _tap(tester, localOption);
        expect(picked, 'extra_local');
      },
    );

    Future<int> focusAndCountRings(WidgetTester tester, Finder scope) async {
      const theme = BistreThemeData.warmSepia;
      final target = find.descendant(
        of: scope,
        matching: find.byType(GestureDetector),
      );
      Focus.of(tester.element(target.first)).requestFocus();
      await tester.pump();
      await tester.pump();
      return tester
          .widgetList<DecoratedBox>(
            find.descendant(of: scope, matching: find.byType(DecoratedBox)),
          )
          .where((box) {
            final dec = box.decoration;
            if (dec is! BoxDecoration) return false;
            final shadows = dec.boxShadow;
            if (shadows != null && shadows.length >= 2) {
              final outer = shadows[shadows.length - 2];
              return outer.color == focusRingColor(theme) &&
                  outer.spreadRadius ==
                      kDualFocusInnerWidth + kDualFocusOuterWidth;
            }
            if (box.position != DecorationPosition.foreground) return false;
            if (dec.border is! Border) return false;
            final b = dec.border! as Border;
            return b.top.color == theme.accentBrass && b.top.width == 2;
          })
          .length;
    }

    testWidgets('ActivityRowTap inherits foreground focus ring', (
      tester,
    ) async {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(() {
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic;
      });

      await pumpFresh(
        tester,
        ActivityRowTap(
          semanticsLabel: 'Timeline row',
          onPressed: () {},
          child: const Text('Tool call'),
        ),
      );
      expect(await focusAndCountRings(tester, find.byType(ActivityRowTap)), 1);
    });

    testWidgets(
      'ComposerTriggerMenu and ContextBreakdownPanel inherit foreground focus ring',
      (tester) async {
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() {
          FocusManager.instance.highlightStrategy =
              FocusHighlightStrategy.automatic;
        });

        await pumpFresh(
          tester,
          SizedBox(
            width: 320,
            child: ComposerTriggerMenu(
              title: 'Commands',
              items: const [
                ComposerTriggerItem(
                  token: '/goal',
                  label: '/goal',
                  description: 'Set a goal',
                  icon: BistreUiIcon.think,
                ),
              ],
              selectedIndex: 0,
              onSelect: (_) {},
              onHoverIndex: (_) {},
            ),
          ),
        );
        expect(
          await focusAndCountRings(tester, find.byType(BistreInteractive)),
          1,
        );

        await pumpFresh(
          tester,
          SizedBox(
            width: 320,
            child: ContextBreakdownPanel(
              breakdown: const EngineContextBreakdown(
                categories: [
                  EngineContextCategory(
                    kind: 'mcp_tools',
                    tokens: 200,
                    count: 1,
                  ),
                ],
                totalSent: 1000,
                limitTokens: 8000,
                mcp: [
                  EngineMcpServerUsage(
                    serverId: 'srv1',
                    label: 'Docs',
                    tools: [
                      EngineMcpToolUsage(
                        name: 'search',
                        tokens: 200,
                        deferred: true,
                      ),
                    ],
                  ),
                ],
              ),
              limitTokens: 8000,
              sessionSpendMicros: 0,
              uploadedFilesCount: 0,
              onClose: () {},
            ),
          ),
        );
        expect(
          await focusAndCountRings(tester, find.byType(BistreInteractive)),
          1,
        );
      },
    );
  });

  testWidgets(
    'Inline delete confirmation protects memory entries and scheduled tasks',
    (t) async {
      final memories = [
        const EngineMemoryEntry(
          id: 'mem-1',
          scope: 'global',
          scopeId: 'default',
          key: 'style',
          content: 'Prefer concise answers.',
        ),
      ];
      final jobs = [
        const EngineCronJob(
          id: 'cron-1',
          name: 'Morning digest',
          scheduleExpr: '0 9 * * *',
          prompt: 'Summarize open tasks.',
        ),
      ];
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineMemoryEntry>>('listMemoryEntries', (_) => [...memories])
        ..on<void>('deleteMemoryEntry', (c) {
          memories.removeWhere((m) => m.id == c.arg(0));
        })
        ..on<List<EngineCronJob>>('listCronJobs', (_) => [...jobs])
        ..on<void>('deleteCronJob', (c) {
          jobs.removeWhere((j) => j.id == c.arg(0));
        });
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.agent, sectionKey: 'memory');
        final mv = find.byType(MemorySkillsSettingsView);
        Finder btn(L10nKey k) => find.descendant(
          of: mv,
          matching: find.widgetWithText(EngravedButton, s.t(k)),
        );
        Finder ico(L10nKey k, Map<String, Object?> a) => find.descendant(
          of: mv,
          matching: iconButtonByLabel(s.l10n.t(k, a)),
        );
        final memDel = ico(L10nKey.memoryDelete, {
          'content': 'Prefer concise answers.',
        });
        await scrollSettingsTo(t, memDel);
        final hover = await t.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(hover.removePointer);
        await hover.addPointer(location: Offset.zero);
        await hover.moveTo(t.getCenter(find.text('Prefer concise answers.')));
        await t.pumpAndSettle();
        final r = await exerciseEscapeAndConfirm(
          t,
          memDel,
          btn(L10nKey.memoryDeleteConfirm),
          () => expect(c.memoryCronController.memoryEntries.length, 1),
        );
        expect(
          (r, c.memoryCronController.memoryEntries.length),
          ((true, false), 0),
        );
        await openSettingsTab(t, c, SettingsTab.agent, sectionKey: 'schedules');
        final cronDel = ico(L10nKey.automationsDelete, {
          'name': 'Morning digest',
        });
        await scrollSettingsTo(t, cronDel);
        await _tap(t, cronDel);
        expect(c.memoryCronController.cronJobs.length, 1);
        final cronConfirm = btn(L10nKey.automationsDeleteConfirm);
        expect(cronConfirm, findsOneWidget);
        await _tap(t, find.text('Morning digest'));
        expect(cronConfirm, findsNothing);
        await _tap(t, cronDel);
        await _tap(t, cronConfirm);
        expect(c.memoryCronController.cronJobs, isEmpty);
      });
    },
  );
}
