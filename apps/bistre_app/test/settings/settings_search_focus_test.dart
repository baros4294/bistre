import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/memory_skills_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/providers/provider_model_config_row.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_master_detail.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_search.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/settings_projection_stub.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

bool _isHeaderNode(WidgetTester tester, Finder finder) =>
    tester.getSemantics(finder).getSemanticsData().flagsCollection.isHeader;

Finder _anchorFinder(String anchorKey) => find.byWidgetPredicate(
  (w) => w is BistreSettingAnchor && w.anchorKey == anchorKey,
);

Finder _searchInput() => find
    .descendant(
      of: find.byType(QuillInput).first,
      matching: find.byType(EditableText),
    )
    .first;

void main() {
  test('settingsSearchEntries covers all 7 tabs, macOS desktop, DesktopOrAndroid, and canonical anchors', () {
    final l10n = loadShellCatalogs();
    final proj = buildStubSettingsProjection(RecordingStubGateway());
    final allEntries = settingsSearchEntries(proj);
    expect(kSettingsTabs, hasLength(7));
    final probes = <SettingsTab, List<L10nKey>>{
      SettingsTab.general: [
        L10nKey.settingsTabShortcuts,
        L10nKey.settingsLanguageHeading,
      ],
      SettingsTab.appearance: [
        L10nKey.settingsAppearanceChatDensity,
        L10nKey.settingsAppearanceTheme,
      ],
      SettingsTab.providers: [
        L10nKey.providerFieldName,
        L10nKey.providerFieldBaseUrl,
      ],
      SettingsTab.defaultModels: [
        L10nKey.settingsDefaultModelsThinkingLevelsHeading,
        L10nKey.settingsHistoryLimit,
      ],
      SettingsTab.trust: [
        L10nKey.settingsTrustMaskTitles,
        L10nKey.settingsPricesHeading,
      ],
      SettingsTab.agent: [
        L10nKey.automationsTitle,
        L10nKey.memoryTitle,
        L10nKey.skillsTitle,
      ],
      SettingsTab.data: [
        L10nKey.settingsStorageAppLogTitle,
        L10nKey.settingsOtaFeedUrl,
      ],
    };
    for (final entry in kSettingsTabs) {
      expect(allEntries.where((e) => e.tab == entry.$1), isNotEmpty);
      for (final key in probes[entry.$1]!) {
        final q = l10n.t(key).toLowerCase();
        expect(
          settingsTabMatches(l10n, proj, entry, q),
          isTrue,
          reason: '${entry.$1.name} should match #${key.index}',
        );
      }
    }
    const macEnv = SettingsPlatformEnv(isMacOS: true);
    const androidEnv = SettingsPlatformEnv(isAndroid: true);
    expect(
      settingsMatchingEntries(
        l10n,
        proj,
        SettingsTab.agent,
        l10n.t(L10nKey.settingsSleepDaemonActive),
        env: macEnv,
      ).map((m) => m.entry.anchorKey),
      contains('agent.daemon_keep_alive'),
    );
    expect(
      settingsMatchingEntries(
        l10n,
        proj,
        SettingsTab.general,
        l10n.t(L10nKey.settingsDesktopNotify),
        env: androidEnv,
      ).map((m) => m.entry.anchorKey),
      contains('appearance.desktop.notify'),
    );
    expect(settingsSearchEntryByAnchor(proj, 'trust.daily_limit'), isNotNull);
    expect(
      settingsSearchEntryByAnchor(proj, 'providers.reasoning_effort'),
      isNotNull,
    );
  });

  test('settingsMatchingEntries ranks prefix > substring > description and includes long labels', () {
    final l10n = loadShellCatalogs();
    final proj = buildStubSettingsProjection(RecordingStubGateway());
    final allEntries = settingsSearchEntries(proj);
    final anchors = <String>{};
    expect(allEntries.where((e) => !anchors.add(e.anchorKey)), isEmpty);
    expect(
      allEntries.where((e) => e.anchorKey.contains('quick_entry')),
      isEmpty,
    );
    expect(
      settingsMatchingEntries(l10n, proj, SettingsTab.general, 'quick entry'),
      isEmpty,
    );
    final longEntries = allEntries.where(
      (e) =>
          settingsPlatformMatches(e.platform) &&
          settingsSearchEntryLabel(l10n, e).length > 36,
    );
    expect(longEntries, isNotEmpty);
    for (final entry in longEntries) {
      final matches = settingsMatchingEntries(
        l10n,
        proj,
        entry.tab,
        settingsSearchEntryLabel(l10n, entry),
      );
      expect(matches.map((m) => m.entry.anchorKey), contains(entry.anchorKey));
    }
    final fontMatches = settingsMatchingEntries(
      l10n,
      proj,
      SettingsTab.appearance,
      'font',
    );
    expect(fontMatches.first.rank, 0);
    for (var i = 1; i < fontMatches.length; i++) {
      expect(fontMatches[i - 1].rank, lessThanOrEqualTo(fontMatches[i].rank));
    }
    final descWord = l10n
        .t(L10nKey.settingsAppearanceCodeWrapHint)
        .split(' ')
        .firstWhere(
          (w) =>
              w.length >= 5 &&
              !l10n
                  .t(L10nKey.settingsAppearanceCodeWrap)
                  .toLowerCase()
                  .contains(w.toLowerCase()),
        )
        .replaceAll(RegExp(r'[^a-zA-Z]'), '');
    final descMatches = settingsMatchingEntries(
      l10n,
      proj,
      SettingsTab.appearance,
      descWord,
    );
    expect(
      descMatches
          .firstWhere((m) => m.entry.anchorKey == 'appearance.code_wrap')
          .rank,
      2,
    );
  });

  testWidgets(
    'desktop settings search expands overflow, scrolls, pulses highlight, announces, and clears',
    (t) async {
      await withShell(t, (s) async {
        s.controller.openSettings();
        await t.pumpAndSettle();
        await t.enterText(_searchInput(), 'chat');
        await t.pumpAndSettle();
        final allShow = settingsMatchingEntries(
          s.l10n,
          s.controller.settingsProjection,
          SettingsTab.general,
          'chat',
        );
        expect(allShow.length, greaterThan(kSettingsSearchCollapsedLimit));
        final moreLabel = s.l10n.t(
          L10nKey.settingsSearchShowMore,
          <String, Object?>{
            'count': allShow.length - kSettingsSearchCollapsedLimit,
          },
        );
        await t.tap(find.text(moreLabel));
        await t.pumpAndSettle();
        expect(find.text(s.t(L10nKey.settingsSearchShowLess)), findsOneWidget);

        await t.enterText(_searchInput(), 'language');
        await t.pumpAndSettle();
        final lang = settingsMatchingEntries(
          s.l10n,
          s.controller.settingsProjection,
          SettingsTab.general,
          'language',
        ).first;
        final pulseKey = ValueKey<String>(
          'setting_highlight_pulse_${lang.entry.anchorKey}',
        );
        await t.tap(find.text(lang.label).first);
        await pumpFrames(t, 12);
        expect(find.byKey(pulseKey), findsOneWidget);
        final revealed = s.l10n.t(
          L10nKey.settingsSearchRevealed,
          <String, Object?>{'label': lang.label},
        );
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is Semantics &&
                w.properties.liveRegion == true &&
                w.properties.label == revealed,
          ),
          findsOneWidget,
        );
        await t.pump(const Duration(milliseconds: 1100));
        await t.pump(const Duration(milliseconds: 1100));
        expect(find.byKey(pulseKey), findsNothing);

        await t.tap(find.text(lang.label).first);
        await pumpFrames(t, 6);
        expect(find.byKey(pulseKey), findsOneWidget);
        await t.tapAt(t.getCenter(find.byType(SettingsAnchorScope)));
        await t.pump();
        expect(find.byKey(pulseKey), findsNothing);
      });
    },
  );

  testWidgets(
    'settings search reduced motion, disclosure auto-expand, mobile chips, and registry integrity',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EnginePowerGuardStatus>(
          'powerGuardStatus',
          (_) => const EnginePowerGuardStatus(daemonConnected: true),
        );
      await withShell(t, gw: gw, (s) async {
        t.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          () => t.platformDispatcher.clearAccessibilityFeaturesTestValue(),
        );
        s.controller.openSettingsAt(
          SettingsTab.general,
          sectionKey: 'general',
          anchorKey: 'appearance.language',
        );
        await pumpFrames(t, 6);
        expect(
          find.byKey(
            const ValueKey<String>(
              'setting_highlight_static_appearance.language',
            ),
          ),
          findsOneWidget,
        );
        t.platformDispatcher.clearAccessibilityFeaturesTestValue();

        for (final (tab, sec, anchor, disc)
            in const <(SettingsTab, String, String, String)>[
              (
                SettingsTab.agent,
                'mcp',
                'agent.mcp.registry',
                SettingsDisclosureIds.mcpRegistry,
              ),
              (
                SettingsTab.data,
                'storage',
                'updates.diagnostic_log_clear',
                SettingsDisclosureIds.diagnosticLog,
              ),
            ]) {
          s.controller.openSettingsAt(
            tab,
            sectionKey: sec,
            anchorKey: anchor,
            disclosureId: disc,
          );
          await t.pumpAndSettle();
          expect(_anchorFinder(anchor), findsOneWidget);
        }

        final missing = <String>[];
        final duplicates = <String>[];
        for (final entry in settingsSearchEntries(
          s.controller.settingsProjection,
        )) {
          if (!settingsPlatformMatches(entry.platform)) continue;
          if (s.controller.settingsTab != entry.tab ||
              _anchorFinder(entry.anchorKey).evaluate().isEmpty) {
            s.controller.openSettingsAt(
              entry.tab,
              sectionKey: entry.sectionKey,
              anchorKey: entry.anchorKey,
              disclosureId: entry.disclosureId,
            );
            await t.pumpAndSettle();
          }
          final count = _anchorFinder(entry.anchorKey).evaluate().length;
          if (count == 0) {
            missing.add('${entry.tab.name}:${entry.anchorKey}');
          } else if (count > 1) {
            duplicates.add('${entry.tab.name}:${entry.anchorKey} (x$count)');
          }
        }
        expect(missing, isEmpty, reason: 'Unmounted anchors: $missing');
        expect(duplicates, isEmpty, reason: 'Duplicate anchors: $duplicates');
      });

      await withShell(t, layout: ShellLayout.phone, (s) async {
        s.controller.openSettings();
        await t.pumpAndSettle();
        await t.enterText(_searchInput(), 'font');
        await t.pumpAndSettle();
        final matches = settingsMatchingEntries(
          s.l10n,
          s.controller.settingsProjection,
          SettingsTab.appearance,
          'font',
        );
        await tapVisible(t, find.text(matches[1].label).first);
        await t.pumpAndSettle();
        expect(s.controller.settingsTab, SettingsTab.appearance);
        expect(_anchorFinder(matches[1].entry.anchorKey), findsOneWidget);
      });
    },
  );

  testWidgets('SettingsPageHeader exposes header semantics and focus node', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final focus = FocusNode(debugLabel: 'test_settings_header');
    addTearDown(focus.dispose);
    try {
      await pumpFresh(
        tester,
        SettingsPageHeader(title: 'Appearance', focusNode: focus),
        settle: true,
      );
      expect(_isHeaderNode(tester, find.byType(SettingsPageHeader)), isTrue);
      expect(find.text('Appearance'), findsOneWidget);
      expect(focus.skipTraversal, isTrue);

      focus.requestFocus();
      await tester.pump();
      expect(focus.hasPrimaryFocus, isTrue);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('All Settings page headings expose SemanticsFlag.isHeader', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      await pumpFresh(
        tester,
        SettingsSubpageHeader(title: 'Advanced', onBack: () {}),
        settle: true,
      );
      expect(_isHeaderNode(tester, find.byType(SettingsPageHeader)), isTrue);

      final gw = wireShareCodeGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_a11y_headers');

      for (final page in <Widget>[
        SingleChildScrollView(
          child: ProviderCreatePanel(
            controller: ctrl,
            initialPreset: null,
            onCancel: () {},
            onCreated: (_) {},
          ),
        ),
      ]) {
        await pumpFresh(
          tester,
          page,
          size: const Size(1280, 900),
          settle: true,
        );
        expect(
          _isHeaderNode(tester, find.byType(SettingsPageHeader).first),
          isTrue,
        );
      }
    } finally {
      handle.dispose();
    }
  });

  testWidgets('Desktop Settings category switch moves focus to active pane', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      await withShell(tester, gw: wireShareCodeGateway(), (s) async {
        s.controller.openSettings(SettingsTab.providers);
        await tester.pumpAndSettle();
        expect(
          _isHeaderNode(tester, find.byType(SettingsPageHeader).first),
          isTrue,
        );

        await tester.tap(find.text(s.t(L10nKey.settingsTabAppearance)).first);
        await tester.pumpAndSettle();
        expect(s.controller.settingsTab, SettingsTab.appearance);
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          'settings_active_pane',
        );
      });
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
    'Mobile Settings moves focus to page header and restores on Back',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        await withShell(
          tester,
          gw: wireShareCodeGateway(),
          layout: ShellLayout.phone,
          (s) async {
            s.controller.openSettings();
            await tester.pumpAndSettle();
            expect(
              _isHeaderNode(tester, find.byType(SettingsPageHeader).first),
              isTrue,
            );

            await tester.tap(find.text(s.t(L10nKey.settingsTabAppearance)));
            await tester.pumpAndSettle();
            expect(
              _isHeaderNode(tester, find.byType(SettingsPageHeader).first),
              isTrue,
            );
            expect(
              FocusManager.instance.primaryFocus?.debugLabel,
              'settings_mobile_page_header',
            );

            await tester.tap(
              find.widgetWithText(EngravedButton, s.t(L10nKey.settingsTitle)),
            );
            await tester.pumpAndSettle();
            expect(
              FocusManager.instance.primaryFocus?.debugLabel,
              'settings_mobile_card_appearance',
            );
          },
        );
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets('Narrow SettingsMasterDetailPane transfers and restores focus', (
    tester,
  ) async {
    final rowFocus = FocusNode(debugLabel: 'master_item_row');
    addTearDown(rowFocus.dispose);
    var showingDetail = false;
    late StateSetter setHostState;

    await pumpFresh(
      tester,
      StatefulBuilder(
        builder: (context, setState) {
          setHostState = setState;
          return SettingsMasterDetailPane(
            showingDetail: showingDetail,
            masterChildrenBuilder: (_, _) => <Widget>[
              PressableArea(
                label: 'Open item',
                focusNode: rowFocus,
                onPressed: () => setState(() => showingDetail = true),
                child: const InkText('Item 1'),
              ),
            ],
            detailChildrenBuilder: (_, _) => const <Widget>[
              SettingsPageHeader(title: 'Item detail'),
            ],
          );
        },
      ),
      size: const Size(480, 720),
      settle: true,
    );

    rowFocus.requestFocus();
    await tester.pump();
    expect(rowFocus.hasPrimaryFocus, isTrue);

    setHostState(() => showingDetail = true);
    await tester.pumpAndSettle();
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'settings_detail_pane',
    );

    setHostState(() => showingDetail = false);
    await tester.pumpAndSettle();
    expect(rowFocus.hasPrimaryFocus, isTrue);
  });

  testWidgets(
    'Shared input wrappers bind inline errorText, liveRegion, and top-aligned action bar',
    (tester) async {
      final ctrls = List.generate(3, (_) => TextEditingController());
      final nodes = List.generate(3, (_) => FocusNode());
      addTearDown(() {
        for (final n in [...ctrls, ...nodes]) {
          n.dispose();
        }
      });
      var changed = '';
      const errs = ['Field one invalid.', 'Cap invalid.', 'Payload invalid.'];
      Widget buildWrappers() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsLabeledInput(
            label: 'Field one',
            controller: ctrls[0],
            focusNode: nodes[0],
            placeholder: 'Enter',
            errorText: errs[0],
            onSubmitted: () {},
          ),
          SettingsInputActionBar(
            controller: ctrls[1],
            focusNode: nodes[1],
            placeholder: '5.00',
            semanticsLabel: 'Daily cap',
            actionLabel: 'Save',
            errorText: errs[1],
            onSubmit: () {},
          ),
          ProviderFieldRow(
            label: 'Share payload',
            ctrl: ctrls[2],
            focus: nodes[2],
            placeholder: 'bistre://...',
            errorText: errs[2],
            onChanged: (v) => changed = v,
          ),
        ],
      );

      await pumpFresh(
        tester,
        buildWrappers(),
        size: const Size(480, 720),
        settle: true,
      );
      final theme = BistreTheme.of(
        tester.element(find.byType(QuillInput).first),
      );
      for (final err in errs) {
        final tf = find.text(err);
        expect(tf, findsOneWidget);
        expect(
          find.ancestor(
            of: tf,
            matching: find.byWidgetPredicate(
              (w) => w is Semantics && w.properties.liveRegion == true,
            ),
          ),
          findsWidgets,
        );
      }
      final errBorders = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(QuillInput),
              matching: find.byType(DecoratedBox),
            ),
          )
          .where((c) {
            final d = c.decoration;
            return d is BoxDecoration &&
                d.border is Border &&
                (d.border! as Border).top.color == theme.statusErr;
          });
      expect(errBorders, hasLength(3));

      final bar = find.byType(SettingsInputActionBar);
      final inputTop = tester
          .getTopLeft(
            find.descendant(of: bar, matching: find.byType(DecoratedBox)).first,
          )
          .dy;
      final btnTop = tester
          .getTopLeft(
            find.descendant(of: bar, matching: find.byType(EngravedButton)),
          )
          .dy;
      expect((btnTop - inputTop).abs(), lessThanOrEqualTo(6));

      await tester.enterText(
        find.descendant(
          of: find.byType(ProviderFieldRow),
          matching: find.byType(EditableText),
        ),
        'ok',
      );
      expect(changed, 'ok');
    },
  );

  testWidgets(
    'Shared input wrappers with inline errors render without overflow at 320px/RTL/200%',
    (tester) async {
      final ctrls = List.generate(3, (_) => TextEditingController());
      final nodes = List.generate(3, (_) => FocusNode());
      addTearDown(() {
        for (final n in [...ctrls, ...nodes]) {
          n.dispose();
        }
      });
      await pumpFresh(
        tester,
        Directionality(
          textDirection: TextDirection.rtl,
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 800),
              textScaler: TextScaler.linear(2.0),
            ),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SettingsLabeledInput(
                    label: 'Field',
                    controller: ctrls[0],
                    focusNode: nodes[0],
                    placeholder: 'Enter',
                    errorText: 'Validation message that wraps cleanly.',
                    onSubmitted: () {},
                  ),
                  SettingsInputActionBar(
                    controller: ctrls[1],
                    focusNode: nodes[1],
                    placeholder: '5.00',
                    semanticsLabel: 'Cap',
                    actionLabel: 'Save',
                    errorText: 'Must be greater than zero.',
                    onSubmit: () {},
                  ),
                  ProviderFieldRow(
                    label: 'Share',
                    ctrl: ctrls[2],
                    focus: nodes[2],
                    placeholder: 'bistre://...',
                    errorText: 'Invalid share string.',
                  ),
                ],
              ),
            ),
          ),
        ),
        size: const Size(320, 800),
        settle: true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Scoped sub-tabs isolate content across Agent, Appearance, and Updates',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        Future<void> go(L10nKey k, Finder yes, [Finder? no]) async {
          await tapSettled(t, find.text(s.t(k)));
          expect(yes, findsOneWidget);
          if (no != null) expect(no, findsNothing);
        }

        await openSettingsTab(t, c, SettingsTab.agent);
        expect(
          find.text(s.t(L10nKey.settingsSubtabAgentWorkspaceTools)),
          findsOneWidget,
        );
        expect(_anchorFinder('agent.mcp'), findsNothing);
        await go(
          L10nKey.settingsSubtabAgentMcp,
          _anchorFinder('agent.mcp'),
          _anchorFinder('agent.persistent_mode'),
        );
        await tapSettled(t, find.text(s.t(L10nKey.settingsBack)));
        await go(
          L10nKey.settingsSubtabAgentMemory,
          find.byType(MemorySkillsSettingsView),
        );
        await openSettingsTab(t, c, SettingsTab.general);
        expect(
          find.byKey(const ValueKey<String>('setting_row_locale')),
          findsOneWidget,
        );
        await go(
          L10nKey.settingsTabShortcuts,
          find.byType(ShortcutsSettingsView),
        );
        await openSettingsTab(t, c, SettingsTab.appearance);
        expect(find.byType(AppearancePreviewCard), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('setting_row_locale')),
          findsNothing,
        );
        await openSettingsTab(t, c, SettingsTab.data);
        expect(
          find.text(s.t(L10nKey.settingsSubtabUpdatesStorageBackup)),
          findsOneWidget,
        );
        expect(_anchorFinder('updates.data_dir'), findsNothing);
        await go(
          L10nKey.settingsSubtabUpdatesStorageBackup,
          _anchorFinder('updates.data_dir'),
        );
        await tapSettled(t, find.text(s.t(L10nKey.settingsBack)));
      });
    },
  );

  testWidgets(
    'Agent hub exposes six single-job subpages and routes device anchors to Background',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        final proj = c.settingsProjection;
        expect(
          <String, String?>{
            for (final a in const [
              'agent.mcp',
              'agent.keep_awake',
              'agent.computer_use',
              'agent.phone_use',
              'agent.termux',
              'agent.memory',
              'agent.automations',
              'agent.skills',
            ])
              a: settingsSearchEntryByAnchor(proj, a)?.sectionKey,
          },
          const <String, String?>{
            'agent.mcp': 'mcp',
            'agent.keep_awake': 'sleep',
            'agent.computer_use': 'sleep',
            'agent.phone_use': 'sleep',
            'agent.termux': 'sleep',
            'agent.memory': 'memory',
            'agent.automations': 'schedules',
            'agent.skills': 'skills',
          },
        );

        await openSettingsTab(t, c, SettingsTab.agent);
        for (final key in const [
          L10nKey.settingsSubtabAgentWorkspaceTools,
          L10nKey.settingsSubtabAgentMcp,
          L10nKey.settingsSubtabAgentBackground,
          L10nKey.settingsSubtabAgentMemory,
          L10nKey.settingsSubtabAgentSchedules,
          L10nKey.skillsHubTitle,
        ]) {
          expect(find.text(s.t(key)), findsOneWidget);
        }
        expect(
          find.byKey(const ValueKey<String>('agent_hub_device')),
          findsNothing,
        );

        // Verify each anchor routes to its dedicated isolated subpage.
        Future<void> checkRoute(
          String anc,
          String present,
          String absent,
        ) async {
          c.openSettingsAt(SettingsTab.agent, anchorKey: anc);
          await t.pumpAndSettle();
          expect(_anchorFinder(present), findsOneWidget);
          expect(_anchorFinder(absent), findsNothing);
        }

        await checkRoute('agent.mcp', 'agent.mcp', 'agent.keep_awake');
        await checkRoute('agent.keep_awake', 'agent.keep_awake', 'agent.mcp');
        await checkRoute(
          'agent.computer_use',
          'agent.computer_use',
          'agent.mcp',
        );
        await checkRoute('agent.memory', 'agent.memory', 'agent.automations');
        await checkRoute(
          'agent.automations',
          'agent.automations',
          'agent.memory',
        );
        await checkRoute('agent.skills', 'agent.skills', 'agent.memory');
      });
    },
  );

  test('settingsPlatformMatches evaluates all 6 EngineSettingPlatform targets exhaustively', () {
    const linuxX11 = SettingsPlatformEnv(isLinux: true);
    const linuxWayland = SettingsPlatformEnv(isLinux: true, isWayland: true);
    const windows = SettingsPlatformEnv(isWindows: true);
    const android = SettingsPlatformEnv(isAndroid: true);
    const unknown = SettingsPlatformEnv();

    List<bool> matches(SettingsPlatformEnv env) => [
      for (final p in EngineSettingPlatform.values)
        settingsPlatformMatches(p, env: env),
    ];

    expect(matches(linuxX11), const [true, true, true, false, false, true]);
    expect(matches(linuxWayland), const [
      true,
      true,
      false,
      false,
      false,
      true,
    ]);
    expect(matches(windows), const [true, true, true, true, false, true]);
    expect(matches(android), const [true, false, false, false, true, true]);
    expect(matches(unknown), const [true, false, false, false, false, false]);
  });
}
