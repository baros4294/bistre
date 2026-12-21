import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/layout/label_control_layout.dart';
import 'package:bistre_app/design/primitives/bistre_live_status.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/media_options_control.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/library/assistants_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _rich(String x) => find.textContaining(x, findRichText: true);
Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _inFeed(Finder f) => _in(find.byType(FolioMessageFeed), f);
Finder _quillWithLabel(String label) => find.byWidgetPredicate(
  (w) => w is QuillInput && w.semanticsLabel == label,
  description: 'QuillInput(semanticsLabel: "$label")',
);
bool _hasLiveRegion(Finder textFinder) => find
    .ancestor(
      of: textFinder,
      matching: find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.liveRegion == true,
      ),
    )
    .evaluate()
    .isNotEmpty;

void main() {
  testWidgets(
    'cards hide and header/footer shows model+provider across layouts',
    (t) async {
      final s = await pumpRichPrefsChat(t, const UiDisplayPrefs());
      Future<void> apply(UiDisplayPrefs d) async {
        await s.controller.saveUiPrefs(d, quiet: true);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
      }

      for (final lo in ShellLayout.values) {
        t.view.physicalSize = lo.size;
        await apply(const UiDisplayPrefs());
        expect(find.byType(UnifiedThinkingToolDrawer), findsOneWidget);
        await apply(
          const UiDisplayPrefs(
            showThinkingCards: false,
            showToolCards: false,
            showModelName: false,
          ),
        );
        expect(find.byType(UnifiedThinkingToolDrawer), findsNothing);
        final wp = s.t(L10nKey.shellModelOnProvider, {
          'model': s.l10n.isolate(kTestChatModel),
          'provider': s.l10n.isolate('OpenAI'),
        });
        final base = t.widgetList(_rich(wp)).length;
        final bare = t.widgetList(_rich(kTestChatModel)).length;
        await apply(const UiDisplayPrefs());
        expect(t.widgetList(_rich(wp)).length, base + 1);
        await apply(const UiDisplayPrefs(showProviderAfterModel: false));
        expect(
          (
            t.widgetList(_rich(wp)).length,
            t.widgetList(_rich(kTestChatModel)).length,
          ),
          (base, bare + 1),
        );
        final more = iconButtonByLabel(s.t(L10nKey.chatActionMore)).last;
        if (lo == ShellLayout.desktop) {
          final hdr = find
              .ancestor(of: more, matching: find.byType(LabelControlLayout))
              .first;
          expect(t.getTopRight(more).dx, closeTo(t.getTopRight(hdr).dx, 1));
        } else {
          final lbl = find.byType(LabelControlLayout).last;
          expect(t.getTopLeft(more).dy, greaterThan(t.getBottomLeft(lbl).dy));
        }
      }
      await s.dispose();
    },
  );

  testWidgets(
    'display prefs toggle markdown, math, collapse, dates, delete confirm, Arabic RTL, files',
    (t) async {
      final s = await pumpRichPrefsChat(t, const UiDisplayPrefs());
      Future<void> apply(UiDisplayPrefs d, {String? lc}) async {
        if (lc != null) s.l10n.setLocale(lc);
        await s.controller.saveUiPrefs(d, quiet: true);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
      }

      final today = s.t(L10nKey.sidebarGroupToday);
      for (final f in [
        _rich('**side**'),
        _rich(r'$x^2$'),
        _rich(kPrefsThinking),
      ]) {
        expect(f, findsNothing);
      }
      expect(_rich(kPrefsCode).hitTestable(), findsOneWidget);
      expect(find.text(today), findsOneWidget);

      await apply(
        const UiDisplayPrefs(
          renderUserMarkdown: false,
          renderMathFormulas: false,
          autoCollapseCodeBlocks: true,
          autoCollapseThinking: false,
          showChatListDates: false,
        ),
      );
      for (final f in [
        _rich('What is **side** squared?'),
        _rich(r'$x^2$'),
        _rich(kPrefsThinking),
      ]) {
        expect(f, findsOneWidget);
      }
      expect(_rich(kPrefsCode).hitTestable(), findsNothing);
      expect(find.text(today), findsNothing);

      await apply(const UiDisplayPrefs(), lc: 'ar');
      final spk = s.controller.activeAssistant!.name;
      TextBox box(String part) =>
          findRichHeaderBox(t, spk, kTestChatModel, part);
      expect(box(kTestChatModel).right, lessThan(box(spk).left));
      expect(box('OpenAI').right, lessThan(box(kTestChatModel).left));

      final mouse = await createHoverMouse(t);
      await apply(
        const UiDisplayPrefs(confirmBeforeDeletingChat: true),
        lc: 'en',
      );
      await hoverAndClickThreadDelete(t, mouse, s, 'Squares');
      expect(find.text('Squares'), findsWidgets);
      final cDel = find.text(s.t(L10nKey.threadConfirmDelete));
      expect(cDel, findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      final s2 = await pumpRichPrefsChat(
        t,
        const UiDisplayPrefs(),
        previous: s,
      );
      await hoverAndClickThreadDelete(t, mouse, s2, 'Squares');
      expect(cDel, findsNothing);
      await s2.dispose();

      final f = await pumpFilesChat(
        t,
        const UiDisplayPrefs(),
        layout: ShellLayout.desktop,
        locale: 'en',
      );
      for (final (lo, lc) in const [
        (ShellLayout.desktop, 'en'),
        (ShellLayout.phone, 'ar'),
      ]) {
        t.view.physicalSize = lo.size;
        f.l10n.setLocale(lc);
        await f.controller.saveUiPrefs(const UiDisplayPrefs(), quiet: true);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        final you = f.t(L10nKey.shellRoleUser);
        expect(_inFeed(_rich(you)), findsWidgets);
        expect(_inFeed(find.textContaining('notes.pdf')), findsOneWidget);
        await f.controller.saveUiPrefs(
          const UiDisplayPrefs(showUserName: false, showSentFiles: false),
          quiet: true,
        );
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(_inFeed(_rich(you)), findsNothing);
        expect(_inFeed(find.textContaining('notes.pdf')), findsNothing);
        expect(_inFeed(find.textContaining('summary.pdf')), findsOneWidget);
        expect(_inFeed(find.text('Sum this up')), findsOneWidget);
      }
      await f.dispose();
    },
  );

  testWidgets(
    'shortcut conflict, avatar, 9 presets, phone RTL/200%, and delete-all storage action',
    (t) async {
      final avatar = createTempAvatarPng();
      await withShell(t, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        final delAll = f(L10nKey.settingsStorageDeleteAllChats);
        expect(delAll, findsNothing);
        await c.setProfileAvatarPath(avatar.path);
        await c.submitPassage('Hello with avatar');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(
          find.byWidgetPredicate((w) => w is Image && w.image is ResizeImage),
          findsAtLeastNWidgets(2),
        );
        expect(c.uiPrefs.showUserTimestamp, isFalse);

        await openSettingsTab(
          t,
          c,
          SettingsTab.appearance,
          sectionKey: 'shortcuts',
        );
        await tapScrolled(
          t,
          find.bySemanticsLabel(s.t(L10nKey.shortcutSidebar)),
        );
        await sendKeyChord(t, const [
          LogicalKeyboardKey.controlLeft,
        ], LogicalKeyboardKey.keyK);
        expect(c.shortcutFor('sidebar'), 'Ctrl+B');
        final taken = s.t(L10nKey.shortcutsTaken, {
          'action': s.t(L10nKey.shortcutPalette),
        });
        expect(find.text(taken), findsOneWidget);
        await t.sendKeyEvent(LogicalKeyboardKey.f6);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(c.shortcutFor('sidebar'), 'F6');

        await openSettingsTab(
          t,
          c,
          SettingsTab.appearance,
          sectionKey: 'appearance',
        );
        final night = f(L10nKey.settingsAppearancePresetNightBlue);
        await scrollSettingsTo(t, night);
        for (final k in kAllAppearancePresetKeys) {
          expect(f(k), findsOneWidget);
        }
        await tapSettled(t, night);
        expect(
          (c.settings.theme, c.settings.accentPreset, c.isDark),
          ('night_blue', 'preset', true),
        );
        await tapScrolled(t, f(L10nKey.settingsAppearanceMoreOptions));
        await tapScrolled(
          t,
          switchByLabel(s.t(L10nKey.settingsPrefsShowTimestamps)),
        );
        expect(c.uiPrefs.showUserTimestamp, isTrue);

        t.view.physicalSize = const Size(390, 844);
        t.platformDispatcher.textScaleFactorTestValue = 2.0;
        s.l10n.setLocale('ar');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(t.takeException(), isNull);
        s.l10n.setLocale('en');
        t.platformDispatcher.textScaleFactorTestValue = 1.0;
        t.view.physicalSize = const Size(1280, 820);
        await openSettingsTab(t, c, SettingsTab.updates, sectionKey: 'storage');
        await scrollSettingsTo(t, delAll);
        expect(delAll, findsOneWidget);
      });
    },
  );

  test('KV settings rollback and show error toast for default models, UI prefs, history limit, and media options', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    await ctrl.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    final initialModels = ctrl.defaultModels;
    final initialUi = ctrl.uiPrefs;
    final initialLimit = ctrl.historyMessageLimit;
    final initialMedia = ctrl.mediaOptions;
    gw.on<void>('setKvMeta', (_) => throw StateError('diag.storage.disk_full'));

    await ctrl.saveDefaultModels(
      initialModels.copyWith(titleModelId: 'test-chat-model'),
    );
    expect(ctrl.defaultModels, initialModels);
    expect(ctrl.toast.value?.key, L10nKey.diagStorageDiskFull);
    expect(ctrl.toast.value?.tone, ToastTone.error);

    ctrl.dismissToast();
    await ctrl.saveUiPrefs(
      initialUi.copyWith(showUserTimestamp: !initialUi.showUserTimestamp),
    );
    expect(ctrl.uiPrefs, initialUi);
    expect(ctrl.toast.value?.key, L10nKey.diagStorageDiskFull);

    ctrl.dismissToast();
    await ctrl.saveUiPrefs(
      initialUi.copyWith(showUserName: !initialUi.showUserName),
      quiet: true,
    );
    expect(ctrl.uiPrefs, initialUi);
    expect(ctrl.toast.value?.key, L10nKey.diagStorageDiskFull);
    expect(ctrl.toast.value?.tone, ToastTone.error);

    ctrl.dismissToast();
    await ctrl.setHistoryMessageLimit(20);
    expect(ctrl.historyMessageLimit, initialLimit);
    expect(ctrl.toast.value?.key, L10nKey.diagStorageDiskFull);

    ctrl.dismissToast();
    await ctrl.setMediaOptions(
      const MediaOptions(image: ImageMediaOptions(aspectRatio: '16:9')),
    );
    expect(ctrl.mediaOptions, initialMedia);
    expect(ctrl.toast.value?.key, L10nKey.diagStorageDiskFull);
    expect(ctrl.lastDiagnosticKey, 'diag.storage.disk_full');
  });

  test('KV settings rollback and show error toast for provider advanced, assistant tools, spend limit, and tool permissions', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    await ctrl.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    final providerId = ctrl.providers.first.id;
    final assistantId = ctrl.assistants.first.id;
    await ctrl.setToolPermission('shell', 'allow');
    await ctrl.setActiveChatSpendLimitMicros(1500000);
    await ctrl.saveAssistantTools(
      assistantId,
      const AssistantToolConfig(trustPreset: 'strict'),
    );
    ctrl.catalog.contextLimitModel = 'test-chat-model';
    ctrl.dismissToast();

    gw.on<void>('setKvMeta', (_) => throw StateError('diag.storage.io_error'));

    final advOk = await ctrl.saveProviderAdvanced(
      providerId,
      const ProviderAdvancedConfig(endpointPathOverride: '/v1/custom'),
    );
    expect(advOk, isFalse);
    expect(ctrl.catalog.contextLimitModel, 'test-chat-model');
    expect(ctrl.toast.value?.key, L10nKey.diagStorageIoError);
    expect(ctrl.toast.value?.tone, ToastTone.error);

    ctrl.dismissToast();
    await ctrl.saveAssistantTools(
      assistantId,
      const AssistantToolConfig(trustPreset: 'guided_craft'),
    );
    expect(ctrl.assistantToolsFor(assistantId).trustPreset, 'strict');
    expect(ctrl.toast.value?.key, L10nKey.diagStorageIoError);

    ctrl.dismissToast();
    await ctrl.setActiveChatSpendLimitMicros(5000000);
    expect(ctrl.activeChatSpendLimitMicros, 1500000);
    expect(ctrl.toast.value?.key, L10nKey.diagStorageIoError);

    ctrl.dismissToast();
    await ctrl.setToolPermission('shell', 'off');
    expect(ctrl.toolPermissionFor('shell'), 'allow');
    expect(ctrl.toast.value?.key, L10nKey.diagStorageIoError);
  });

  test('setProfileAvatarPath confirms via saveSettings and reverts on persistence failure', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: 'New chat',
      isDevEnvironment: true,
    );
    await ctrl.bootstrap('memory');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await ctrl.setProfileAvatarPath('/tmp/good_avatar.png');
    expect(ctrl.profileAvatarPath, '/tmp/good_avatar.png');
    expect(ctrl.toast.value?.key, L10nKey.toastSettingsSaved);

    ctrl.dismissToast();
    gw.on<EngineSettings>(
      'saveSettings',
      (_) => throw StateError('diag.storage.io_error'),
    );
    await ctrl.setProfileAvatarPath('/tmp/failed_avatar.png');
    expect(ctrl.profileAvatarPath, '/tmp/good_avatar.png');
    expect(ctrl.settings.userAvatarPath, '/tmp/good_avatar.png');
    expect(ctrl.toast.value?.key, L10nKey.diagStorageIoError);
    expect(ctrl.toast.value?.tone, ToastTone.error);
  });

  testWidgets(
    'SettingsWorkspace, SettingsMobile, MobileSettingsCard, and ModelPickerField expose live regions',
    (t) async {
      final sem = t.ensureSemantics();
      try {
        (bool, String) liveState(Finder f) {
          final n = t.getSemantics(f);
          return (n.getSemanticsData().flagsCollection.isLiveRegion, n.label);
        }

        await withShell(t, (s) async {
          final c = s.controller;
          final searchBox = find.descendant(
            of: find.byWidgetPredicate(
              (w) =>
                  w is QuillInput &&
                  w.placeholder == s.t(L10nKey.settingsSearchPlaceholder),
            ),
            matching: find.byType(EditableText),
          );
          await openSettingsTab(t, c, SettingsTab.appearance);
          await t.enterText(searchBox, 'zzzz_no_match');
          await t.pump(BistreLiveStatus.defaultDebounce);
          expect(
            liveState(
              find.descendant(
                of: find.byType(SettingsWorkspace),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, s.t(L10nKey.settingsSearchEmpty)),
          );

          c.closeSettings();
          await t.pump();
          t.view.physicalSize = const Size(390, 844);
          c.openSettings();
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          await t.enterText(searchBox, 'zzzz_no_match');
          await t.pump(BistreLiveStatus.defaultDebounce);
          expect(
            liveState(
              find.ancestor(
                of: find.text(s.t(L10nKey.settingsSearchEmpty)),
                matching: find.byType(BistreLiveStatus),
              ),
            ),
            (true, s.t(L10nKey.settingsSearchEmpty)),
          );

          await t.enterText(searchBox, 'theme');
          await t.pump(BistreLiveStatus.defaultDebounce);
          final cardState = liveState(
            find
                .descendant(
                  of: find.byType(MobileSettingsCard),
                  matching: find.byType(BistreLiveStatus),
                )
                .first,
          );
          expect(cardState.$1, isTrue);
          expect(cardState.$2, isNotEmpty);
          t.view.physicalSize = const Size(1280, 820);

          final ctrl = TextEditingController();
          final focus = FocusNode();
          addTearDown(() {
            ctrl.dispose();
            focus.dispose();
          });
          await pumpThemed(
            t,
            Center(
              child: SizedBox(
                width: 320,
                child: ModelPickerField(
                  controller: c,
                  providerId: 'missing-provider',
                  textController: ctrl,
                  focusNode: focus,
                  placeholder: 'Select model',
                  onSelectedModel: (_) {},
                ),
              ),
            ),
          );
          await tapSettled(t, find.byType(EditableText));
          await t.enterText(find.byType(EditableText), 'zzzz_no_match');
          await pumpFrames(t, 4);
          await t.pump(BistreLiveStatus.defaultDebounce);
          expect(liveState(find.byType(BistreLiveStatus)), (
            true,
            s.t(L10nKey.settingsModelNoLoaded),
          ));
        });
      } finally {
        sem.dispose();
      }
    },
  );

  testWidgets(
    'QuillInput enforces non-empty semanticsLabel and renders live-region errorText',
    (t) async {
      final ctrl = TextEditingController();
      final focus = FocusNode();
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });

      expect(
        () => QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: 'Type here',
          semanticsLabel: '',
          onSubmitted: () {},
        ),
        throwsAssertionError,
      );

      final handle = t.ensureSemantics();
      try {
        await t.pumpWidget(
          motionHost(
            QuillInput(
              controller: ctrl,
              focusNode: focus,
              placeholder: 'Enter key',
              semanticsLabel: 'API key',
              errorText: 'Invalid key format',
              onSubmitted: () {},
            ),
          ),
        );

        final input = _quillWithLabel('API key');
        expect(input, findsOneWidget);
        final box = t.widget<DecoratedBox>(
          _in(input, find.byType(DecoratedBox)).first,
        );
        expect(
          (box.decoration as BoxDecoration).border?.top.color,
          equals(BistreThemeData.warmSepia.statusErr),
        );
        final errText = find.text('Invalid key format');
        expect(errText, findsOneWidget);
        expect(_hasLiveRegion(errText), isTrue);
        expect(find.bySemanticsLabel('API key'), findsOneWidget);
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'AppearanceSettingsView and BistreColorPicker expose semantics labels and live-region hex errors',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.appearance);

        expect(
          _quillWithLabel(s.t(L10nKey.settingsAppearanceFontSize)),
          findsOneWidget,
        );
        await openSettingsTab(
          t,
          c,
          SettingsTab.appearance,
          sectionKey: 'profile',
        );
        expect(
          _quillWithLabel(s.t(L10nKey.settingsProfileName)),
          findsOneWidget,
        );
        await openSettingsTab(
          t,
          c,
          SettingsTab.appearance,
          sectionKey: 'appearance',
        );

        final hexInput = _quillWithLabel(
          s.t(L10nKey.settingsAppearanceCustomAccentHex),
        );
        final hexErr = s.t(L10nKey.settingsAppearanceInvalidHexColor);
        final applyBtn = find.widgetWithText(
          EngravedButton,
          s.t(L10nKey.settingsBudgetApplyAmount),
        );
        await scrollSettingsTo(t, hexInput);
        final editable = _in(hexInput, find.byType(EditableText));
        await t.enterText(editable, 'bad-hex');
        await t.pump();
        await tapScrolled(t, applyBtn);
        expect(t.widget<QuillInput>(hexInput).errorText, hexErr);
        expect(_hasLiveRegion(find.text(hexErr)), isTrue);

        await t.enterText(editable, '#8B5014');
        await t.pump();
        expect(t.widget<QuillInput>(hexInput).errorText, isNull);
        expect(find.text(hexErr), findsNothing);
        await tapScrolled(t, applyBtn);
        expect(c.settings.customAccentHex, equals('#8B5014'));
      });

      final l10n = loadShellCatalogs();
      String? pickedHex;
      await t.pumpWidget(
        WidgetsApp(
          color: const Color(0xFF000000),
          builder: (_, _) => BistreTheme(
            data: BistreThemeData.warmSepia,
            child: BistreLocalizations(
              controller: l10n,
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => BistreColorPicker(
                      color: BistreThemeData.warmSepia.accentWax,
                      onChanged: (hex) => pickedHex = hex,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final pickerHex = _quillWithLabel(
        l10n.t(L10nKey.settingsAppearanceHexColorLabel),
      );
      final pickerErr = l10n.t(L10nKey.settingsAppearanceInvalidHexColor);
      expect(pickerHex, findsOneWidget);
      final pickerEditable = _in(pickerHex, find.byType(EditableText));
      await t.enterText(pickerEditable, '#123');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(t.widget<QuillInput>(pickerHex).hasError, isTrue);
      expect(_hasLiveRegion(find.text(pickerErr)), isTrue);

      await t.enterText(pickerEditable, '#224466');
      await t.pump();
      expect(t.widget<QuillInput>(pickerHex).hasError, isFalse);
      expect(pickedHex, equals('#224466'));
    },
  );

  testWidgets(
    'Inline delete confirmation protects assistants and MCP servers',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..assistants.add(
          const EngineAssistant(
            id: 'helper',
            name: 'Helper',
            roleSubtitle: '',
            systemPrompt: '',
            defaultMode: 'chat',
            badgeCode: 'HP',
            isBuiltin: false,
            createdAtMs: 2,
          ),
        );
      gw.on<void>(
        'deleteAssistant',
        (c) => gw.assistants.removeWhere((a) => a.id == c.arg(0)),
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        Finder btn(Finder root, L10nKey k) =>
            _in(root, find.widgetWithText(EngravedButton, s.t(k)));
        await c.addMcpServer(kStdioLocalFilesMcp);
        await openSettingsTab(t, c, SettingsTab.assistants);
        final n = c.assistants.length, av = find.byType(AssistantsSettingsView);
        final del = btn(av, L10nKey.settingsAssistantsDeleteAction);
        await t.ensureVisible(del);
        await t.pumpAndSettle();
        final r1 = await exerciseEscapeAndConfirm(
          t,
          del,
          btn(av, L10nKey.settingsAssistantsDeleteConfirm),
          () => expect(c.assistants.length, n),
        );
        expect((r1, c.assistants.length), ((true, false), n - 1));
        await openSettingsTab(t, c, SettingsTab.agent, sectionKey: 'mcp');
        final ag = find.byType(AgentToolsSettingsView);
        final mcpDel = _in(
          ag,
          iconButtonByLabel(
            s.l10n.t(L10nKey.settingsAgentMcpRemove, {
              'name': kStdioLocalFilesMcp.name,
            }),
          ),
        );
        await scrollSettingsTo(t, mcpDel);
        final r2 = await exerciseEscapeAndConfirm(
          t,
          mcpDel,
          btn(ag, L10nKey.settingsAgentMcpRemoveConfirm),
          () => expect(c.mcpServers.length, 1),
        );
        expect((r2, c.mcpServers.length), ((true, false), 0));
      });
    },
  );
}
