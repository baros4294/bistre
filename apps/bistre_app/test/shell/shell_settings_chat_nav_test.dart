import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

RecordingStubGateway _seedNavigationGateway() {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  final t1 = gw.seedThread(title: 'Alpha Thread', updatedAtMs: 2000);
  final t2 = gw.seedThread(title: 'Beta Thread', updatedAtMs: 1000);
  gw
    ..seedNode(threadId: t1.id, role: 'user', content: 'Alpha lantern note')
    ..seedNode(
      threadId: t2.id,
      role: 'assistant',
      content: 'Beta lantern reply',
    )
    ..assistants.add(
      const EngineAssistant(
        id: 'assistant-writer',
        name: 'Copy Editor',
        roleSubtitle: 'Prose review',
        systemPrompt: 'Edit prose.',
        defaultMode: 'act',
        badgeCode: 'CE',
        isBuiltin: false,
        createdAtMs: 1000,
      ),
    );
  return gw;
}

Future<void> _openPaletteViaShortcut(WidgetTester t) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await t.sendKeyEvent(LogicalKeyboardKey.keyK);
  await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await pumpFrames(t, 4);
}

Future<void> _runPaletteLabel(WidgetTester t, String label) async {
  final input = find.descendant(
    of: find.byType(CommandPalette),
    matching: find.byType(EditableText),
  );
  await t.enterText(input, label);
  await pumpFrames(t, 2);
  final row = find.descendant(
    of: find.byType(CommandPalette),
    matching: find.text(label),
  );
  await t.tap(row.last);
  await pumpFrames(t, 6);
}

Finder _inlineFindEditable(ShellHarness s) => find.descendant(
  of: find.byWidgetPredicate(
    (w) => w is QuillInput && w.placeholder == s.t(L10nKey.chatFindPlaceholder),
  ),
  matching: find.byType(EditableText),
);

Finder _globalSearchEditable(ShellHarness s) => find.descendant(
  of: find.byWidgetPredicate(
    (w) =>
        w is QuillInput &&
        w.placeholder == s.t(L10nKey.searchGlobalPlaceholder),
  ),
  matching: find.byType(EditableText),
);

void main() {
  testWidgets(
    'CommandPalette chat, assistant, and workspace actions close Settings and restore focus',
    (t) async {
      await withShell(t, gw: _seedNavigationGateway(), (s) async {
        final ctrl = s.controller;

        Future<void> openSettingsAndRun(String label) async {
          ctrl.openSettings();
          await pumpFrames(t);
          await _openPaletteViaShortcut(t);
          await _runPaletteLabel(t, label);
        }

        final initialCount = ctrl.threads.length;
        await openSettingsAndRun(s.t(L10nKey.shortcutNewFolio));
        expect(ctrl.settingsOpen, isFalse);
        expect(find.byType(SettingsWorkspace), findsNothing);
        expect(ctrl.threads.length, initialCount + 1);
        expect(FocusManager.instance.primaryFocus, isNotNull);

        await openSettingsAndRun('Beta Thread');
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.activeThread?.title, 'Beta Thread');

        await openSettingsAndRun('Copy Editor');
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.activeAssistantId, 'assistant-writer');

        await openSettingsAndRun(s.t(L10nKey.shortcutFindInChat));
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.searchPanelOpen, isTrue);
        expect(find.byType(InlineFindBar), findsOneWidget);
        expect(
          t.widget<EditableText>(_inlineFindEditable(s)).focusNode.hasFocus,
          isTrue,
        );

        await openSettingsAndRun(s.t(L10nKey.shortcutFindInChat));
        expect(ctrl.settingsOpen, isFalse);

        await openSettingsAndRun(s.t(L10nKey.studioTitle));
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.workbenchOpen, isTrue);

        final wasSidebarOpen = ctrl.sidebarOpen;
        await openSettingsAndRun(s.t(L10nKey.shortcutSidebar));
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.sidebarOpen, !wasSidebarOpen);
      });
    },
  );

  testWidgets(
    'CommandPalette Toggle sidebar on narrow viewport closes Settings and opens mobile drawer',
    (t) async {
      await withShell(
        t,
        layout: ShellLayout.phone,
        gw: _seedNavigationGateway(),
        (s) async {
          final ctrl = s.controller;
          ctrl.openSettings();
          await pumpFrames(t);
          expect(find.byType(SettingsWorkspace), findsOneWidget);

          await _openPaletteViaShortcut(t);
          await _runPaletteLabel(t, s.t(L10nKey.shortcutSidebar));
          await t.pumpAndSettle();

          expect(ctrl.settingsOpen, isFalse);
          expect(find.byType(SettingsWorkspace), findsNothing);
          expect(find.byType(FolioSidebar), findsOneWidget);
        },
      );
    },
  );

  testWidgets(
    'CommandPalette Settings-targeted entries keep Settings open on the selected tab',
    (t) async {
      await withShell(t, gw: _seedNavigationGateway(), (s) async {
        final ctrl = s.controller;
        ctrl.openSettings(SettingsTab.providers);
        await pumpFrames(t);

        await _openPaletteViaShortcut(t);
        await _runPaletteLabel(t, s.t(L10nKey.settingsTabDefaultModels));
        expect(ctrl.settingsOpen, isTrue);
        expect(ctrl.settingsTab, SettingsTab.defaultModels);

        await _openPaletteViaShortcut(t);
        await _runPaletteLabel(t, s.t(L10nKey.shortcutShortcuts));
        expect(ctrl.shortcutsOverlayOpen, isTrue);
        expect(ctrl.settingsOpen, isTrue);
        ctrl.closeShortcutsOverlay();
        await pumpFrames(t);

        await _openPaletteViaShortcut(t);
        await _runPaletteLabel(t, s.t(L10nKey.settingsSubtabUpdatesUpdates));
        expect(ctrl.settingsOpen, isTrue);
        expect(ctrl.settingsTab, SettingsTab.data);
        expect(find.byType(SettingsWorkspace), findsOneWidget);
      });
    },
  );

  testWidgets(
    'GlobalSearchModal hit selection from Settings closes Settings for other and active threads',
    (t) async {
      await withShell(t, gw: _seedNavigationGateway(), (s) async {
        final ctrl = s.controller;
        expect(ctrl.activeThread?.title, 'Alpha Thread');

        ctrl.openSettings();
        ctrl.openGlobalSearch();
        await pumpFrames(t, 4);
        await t.enterText(_globalSearchEditable(s), 'lantern');
        await t.pump(const Duration(milliseconds: 300));
        await pumpFrames(t, 4);

        final betaCard = find.ancestor(
          of: find.textContaining('Beta lantern reply'),
          matching: find.byType(GlobalSearchHitCard),
        );
        expect(find.byType(GlobalSearchModal), findsOneWidget);
        await t.tap(betaCard.first);
        await pumpFrames(t, 6);
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.threadSearchController.globalSearchOpen, isFalse);
        expect(ctrl.activeThread?.title, 'Beta Thread');
        expect(find.byType(SettingsWorkspace), findsNothing);

        ctrl.openSettings();
        ctrl.openGlobalSearch();
        await pumpFrames(t, 4);
        await t.enterText(_globalSearchEditable(s), 'Beta lantern');
        await t.pump(const Duration(milliseconds: 300));
        await pumpFrames(t, 4);

        await t.tap(find.byType(GlobalSearchHitCard).first);
        await t.pump(const Duration(milliseconds: 200));
        await pumpFrames(t, 6);
        expect(ctrl.settingsOpen, isFalse);
        expect(ctrl.activeThread?.title, 'Beta Thread');
      });
    },
  );

  test('controller navigation skips spurious Settings close notifications and pre-boot closes', () async {
    final gw = _seedNavigationGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    ctrl.prefs.settingsOpen = true;
    ctrl.toggleSidebar();
    ctrl.toggleSearchPanel();
    ctrl.toggleWorkbench();
    ctrl.openWorkbenchTab(WorkbenchTab.files);
    expect(ctrl.settingsOpen, isTrue);

    ctrl
      ..closeWorkbench()
      ..prefs.settingsOpen = false;
    await ctrl.lifecycleController.bootstrap('memory');
    expect(ctrl.bootState, BootState.ready);

    var panelBumps = 0;
    void onPanel() => panelBumps++;
    ctrl.prefs.panelRevision.addListener(onPanel);
    addTearDown(() => ctrl.prefs.panelRevision.removeListener(onPanel));

    final otherId = ctrl.threads.last.id;
    await ctrl.selectThread(otherId);
    await ctrl.createNewFolio();
    await ctrl.assistantCatalogController.selectAssistant('assistant-writer');
    ctrl.toggleSidebar();
    ctrl.toggleSearchPanel();
    await ctrl.threadSearchController.seedInlineFindFromGlobalHit(
      query: 'lantern',
      threadId: otherId,
      nodeId: gw.nodes.last.id,
    );
    expect(panelBumps, 0);

    ctrl.toggleWorkbench();
    expect(panelBumps, 1);
    ctrl.openWorkbenchTab(WorkbenchTab.files);
    expect(panelBumps, 2);
  });

  testWidgets(
    'CommandPalette navigation from Settings works cleanly in dark sepia, RTL, and 200% text scale',
    (t) async {
      for (final (dark, locale, scale) in const [
        (false, 'en', 1.0),
        (true, 'en', 1.0),
        (false, 'ar', 1.0),
        (true, 'en', 2.0),
      ]) {
        await withShell(
          t,
          gw: _seedNavigationGateway(),
          locale: locale,
          scale: scale,
          (s) async {
            final ctrl = s.controller;
            if (dark) {
              ctrl.toggleTheme();
              await pumpFrames(t, 2);
            }
            ctrl.openSettings();
            await pumpFrames(t);
            await _openPaletteViaShortcut(t);
            await _runPaletteLabel(t, 'Beta Thread');

            expect(ctrl.settingsOpen, isFalse);
            expect(ctrl.activeThread?.title, 'Beta Thread');
            expect(find.byType(SettingsWorkspace), findsNothing);
            expect(t.takeException(), isNull);
          },
        );
      }
    },
  );
}
