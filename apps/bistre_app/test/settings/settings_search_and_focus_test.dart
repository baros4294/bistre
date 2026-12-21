import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/memory_skills_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/language_settings_view.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/settings/library/projects_settings_view.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_master_detail.dart';
import 'package:bistre_app/features/settings/shell/settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_search_registry.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/settings/shell/snapshot_sync_section.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Future<void> _tapSubTab(WidgetTester t, Finder f) async {
  await t.tap(f);
  await t.pumpAndSettle(const Duration(milliseconds: 250));
}

Finder _inputPlaceholder(String p) => find.descendant(
  of: find.byWidgetPredicate((w) => w is QuillInput && w.placeholder == p),
  matching: find.byType(EditableText),
);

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
  test(
    'kSettingsSearchRegistry covers all 7 Settings tabs and subsections',
    () {
      final l10n = loadShellCatalogs();
      expect(kSettingsTabs, hasLength(7));
      final probes = <SettingsTab, List<L10nKey>>{
        SettingsTab.providers: [
          L10nKey.settingsDefaultModelsThinkingLevelsHeading,
          L10nKey.settingsHistoryLimit,
        ],
        SettingsTab.assistants: [
          L10nKey.settingsPresetsLabel,
          L10nKey.settingsAssistantsGreeting,
        ],
        SettingsTab.projects: [L10nKey.settingsProjectsInstructions],
        SettingsTab.appearance: [
          L10nKey.settingsTabShortcuts,
          L10nKey.settingsLanguageHeading,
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
        SettingsTab.updates: [
          L10nKey.settingsStorageAppLogTitle,
          L10nKey.settingsOtaFeedUrl,
          L10nKey.settingsSyncTitle,
        ],
      };
      for (final entry in kSettingsTabs) {
        expect(
          kSettingsSearchRegistry.where((e) => e.tab == entry.$1),
          isNotEmpty,
        );
        for (final key in probes[entry.$1]!) {
          final q = l10n.t(key).toLowerCase();
          expect(
            settingsTabMatches(l10n, entry, q),
            isTrue,
            reason: '${entry.$1.name} should match ${key.key}',
          );
        }
      }
    },
  );

  test('settingsMatchingEntries ranks prefix > substring > description and includes long labels', () {
    final l10n = loadShellCatalogs();
    final anchors = <String>{};
    expect(
      kSettingsSearchRegistry.where((e) => !anchors.add(e.anchorKey)),
      isEmpty,
    );
    final longEntries = kSettingsSearchRegistry.where(
      (e) =>
          e.platform.isVisibleOnCurrentPlatform &&
          l10n.t(e.labelKey).length > 36,
    );
    expect(longEntries, isNotEmpty);
    for (final entry in longEntries) {
      final matches = settingsMatchingEntries(
        l10n,
        entry.tab,
        l10n.t(entry.labelKey),
      );
      expect(matches.map((m) => m.entry.anchorKey), contains(entry.anchorKey));
    }
    final fontMatches = settingsMatchingEntries(
      l10n,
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
        await t.enterText(_searchInput(), 'show');
        await t.pumpAndSettle();
        final allShow = settingsMatchingEntries(
          s.l10n,
          SettingsTab.appearance,
          'show',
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
          SettingsTab.appearance,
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
      await withShell(t, (s) async {
        t.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          () => t.platformDispatcher.clearAccessibilityFeaturesTestValue(),
        );
        s.controller.openSettingsAt(
          SettingsTab.appearance,
          sectionKey: 'language',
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
                SettingsTab.appearance,
                'more_display',
                'appearance.prefs.show_model_icon',
                SettingsDisclosureIds.moreDisplay,
              ),
              (
                SettingsTab.agent,
                'mcp',
                'agent.mcp.registry',
                SettingsDisclosureIds.mcpRegistry,
              ),
              (
                SettingsTab.updates,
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
        for (final entry in kSettingsSearchRegistry) {
          if (!entry.platform.isVisibleOnCurrentPlatform) continue;
          s.controller.openSettingsAt(
            entry.tab,
            sectionKey: entry.sectionKey,
            anchorKey: entry.anchorKey,
            disclosureId: entry.disclosureId,
          );
          await t.pumpAndSettle();
          if (_anchorFinder(entry.anchorKey).evaluate().isEmpty) {
            missing.add('${entry.tab.name}:${entry.anchorKey}');
          }
        }
        expect(missing, isEmpty, reason: 'Unmounted anchors: $missing');
      });

      await withShell(t, layout: ShellLayout.phone, (s) async {
        s.controller.openSettings();
        await t.pumpAndSettle();
        await t.enterText(_searchInput(), 'show');
        await t.pumpAndSettle();
        final matches = settingsMatchingEntries(
          s.l10n,
          SettingsTab.appearance,
          'show',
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
      await ctrl.bootstrap('/tmp/bistre_a11y_headers');

      for (final page in <Widget>[
        AssistantsSettingsView(controller: ctrl),
        ProjectsSettingsView(controller: ctrl),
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
    'Scoped sub-tabs isolate content across Agent, Appearance, and Updates',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        await openSettingsTab(t, c, SettingsTab.agent);
        expect(_anchorFinder('agent.persistent_mode'), findsOneWidget);
        expect(_anchorFinder('agent.mcp'), findsNothing);
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentMcpRuntime));
        expect(_anchorFinder('agent.mcp'), findsOneWidget);
        expect(_anchorFinder('agent.persistent_mode'), findsNothing);
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentMemorySchedules));
        expect(find.byType(MemorySkillsSettingsView), findsOneWidget);

        await openSettingsTab(t, c, SettingsTab.appearance);
        expect(find.byType(AppearancePreviewCard), findsOneWidget);
        expect(find.byType(LanguageSettingsView), findsNothing);
        await _tapSubTab(t, f(L10nKey.settingsSubtabAppearanceProfileLanguage));
        expect(find.byType(LanguageSettingsView), findsOneWidget);
        await _tapSubTab(t, f(L10nKey.settingsTabShortcuts));
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);

        await openSettingsTab(t, c, SettingsTab.updates);
        expect(_anchorFinder('updates.current_version'), findsOneWidget);
        expect(_anchorFinder('updates.data_dir'), findsNothing);
        await _tapSubTab(t, f(L10nKey.settingsSubtabUpdatesStorageBackup));
        expect(_anchorFinder('updates.data_dir'), findsOneWidget);
        await _tapSubTab(t, f(L10nKey.settingsSubtabUpdatesSync));
        expect(find.byType(SnapshotSyncSection), findsOneWidget);
      });
    },
  );

  testWidgets(
    'Sub-tab switches reset scroll, preserve edits, route palette/anchors, and adapt at 200%',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        await openSettingsTab(t, c, SettingsTab.agent);
        expect(
          find.byKey(const ValueKey<String>('agent_subtab_segmented')),
          findsOneWidget,
        );
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentMcpRuntime));
        await t.enterText(
          _inputPlaceholder(s.t(L10nKey.settingsAgentMcpServerPlaceholder)),
          'Draft MCP',
        );
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentWorkspaceTools));
        final sc = find
            .descendant(
              of: find.byType(AgentToolsSettingsView),
              matching: find.byType(Scrollable),
            )
            .first;
        await t.drag(sc, const Offset(0, -40));
        await t.pumpAndSettle();
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentMcpRuntime));
        expect(t.state<ScrollableState>(sc).position.pixels, 0.0);
        expect(find.text('Draft MCP'), findsOneWidget);

        await openSettingsTab(t, c, SettingsTab.updates);
        final feed = _inputPlaceholder(s.t(L10nKey.placeholderOwnerRepo));
        await scrollSettingsTo(t, feed);
        await t.enterText(feed, 'custom/draft-repo');
        await _tapSubTab(t, f(L10nKey.settingsSubtabUpdatesStorageBackup));
        await _tapSubTab(t, f(L10nKey.settingsSubtabUpdatesUpdates));
        expect(find.text('custom/draft-repo'), findsOneWidget);

        c.closeSettings();
        await t.pumpAndSettle();
        c.toggleCommandPalette();
        await t.pumpAndSettle();
        await t.enterText(find.byType(EditableText).last, 'shortcuts');
        await t.pumpAndSettle();
        await _tapSubTab(t, find.text(s.t(L10nKey.shortcutShortcuts)).last);
        expect(c.settingsTab, SettingsTab.appearance);
        expect(c.pendingSettingsSectionKey, isNull);
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);

        c.openSettingsAt(
          SettingsTab.updates,
          sectionKey: 'storage',
          anchorKey: 'updates.sync',
        );
        await t.pumpAndSettle();
        expect(find.byType(SnapshotSyncSection), findsOneWidget);
      });

      await withShell(t, layout: ShellLayout.phone, scale: 2.0, (s) async {
        await openSettingsTab(t, s.controller, SettingsTab.appearance);
        final dd = find.byKey(
          const ValueKey<String>('appearance_subtab_dropdown'),
        );
        expect(dd, findsOneWidget);
        await pickDropdownOption(t, dd, s.t(L10nKey.settingsTabShortcuts));
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
        expect(t.takeException(), isNull);
        await _tapSubTab(t, find.text(s.t(L10nKey.settingsTitle)).first);
        expect(find.byType(AppearanceSettingsView), findsNothing);
      });
    },
  );
}
