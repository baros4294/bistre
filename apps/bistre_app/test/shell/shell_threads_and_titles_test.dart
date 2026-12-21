import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/content_direction.dart';
import 'package:bistre_app/features/chat/feed/provider_quick_setup_card.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart'
    show ProviderModelsList;
import 'package:bistre_app/features/shell/chrome/chat_header_actions.dart';
import 'package:bistre_app/features/shell/chrome/inline_title_editor.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/settings_fixtures.dart' show sendKeyChord;
import '../support/shell_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart' show tapSettled, tapVisible;
import '../support/test_helpers.dart';

Finder _headerSem(String label) => find.descendant(
  of: find.byType(ChatHeaderActions),
  matching: find.bySemanticsLabel(label),
);

BistreIconButton _headerIconBtn(WidgetTester t, String label) => t.widget(
  find
      .ancestor(of: _headerSem(label), matching: find.byType(BistreIconButton))
      .first,
);

void main() {
  testWidgets(
    'unseen completed reply stays marked unread after restart until opened',
    (t) async {
      final (gw, unseen, never, seen) = await seedUnreadRunsGateway();
      await withShell(t, gw: gw, (s) async {
        final c = s.controller, rs = c.threadRunState;
        const idle = ThreadRunState.idle;
        expect(
          (c.activeThread?.id, rs(unseen.id), rs(seen.id), rs(never.id)),
          (seen.id, ThreadRunState.doneUnread, idle, idle),
        );
        await pumpAct(t, () => c.selectThread(unseen.id), false);
        expect(
          (
            rs(unseen.id),
            await gw.getKvMeta('thread.last_viewed_rev:${unseen.id}'),
          ),
          (idle, '1'),
        );
      });
    },
  );

  testWidgets(
    'title generation dispatches, surfaces failures, follows direction, and uses locale',
    (t) async {
      const det = FolioController.extractDiagnosticDetail;
      const p = 'diag.provider.request_failed:http_400;reason=';
      expect(
        det(StateError('AnyhowException(${p}Step list required)')),
        'http_400;reason=Step list required',
      );
      expect(
        FolioController.extractDiagnosticReason(
          det('Exception: ${p}Field (x) invalid'),
        ),
        'Field (x) invalid',
      );
      expect(
        det('AnyhowException(diag.ota.verify_failed:sig_mismatch)'),
        'sig_mismatch',
      );

      final gw1 = seedTitleGen(
        title: 'Freshly Generated Title',
        msgs: const [
          'Tell me about Rust traits',
          'Traits define shared behavior.',
        ],
      );
      await withShell(t, gw: gw1, (s) async {
        final regen = iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle));
        expect(regen, findsAtLeastNWidgets(1));
        await tapVisible(t, regen.first);
        expect(gw1.callsTo('generateThreadTitle'), hasLength(1));
        expect(s.controller.activeThread?.title, 'Freshly Generated Title');
        expect(find.text('Freshly Generated Title'), findsWidgets);
      });
      final gw2 = seedTitleGen(title: 'Auto First Turn Title');
      await withShell(t, gw: gw2, (s) async {
        final ok = await s.controller.submitPassage(
          'How does Rust ownership prevent data races?',
        );
        await t.pumpAndSettle();
        expect(
          (ok, s.controller.activeThread?.title),
          (true, 'Auto First Turn Title'),
        );
        expect(gw2.callsTo('generateThreadTitle'), hasLength(1));
      });
      const why = 'Model rejected title request';
      final gw3 = seedTitleGen(
        err: 'AnyhowException($p$why)',
        msgs: const ['Explain Raft consensus'],
      );
      await withShell(t, gw: gw3, (s) async {
        await tapVisible(
          t,
          iconButtonByLabel(s.t(L10nKey.threadRegenerateTitle)).first,
        );
        expect(find.byType(ComposerNotice), findsOne);
        expect(s.controller.lastDiagnosticReason, why);
        expect(find.textContaining(why), findsOne);
      });
      const ar = 'مرحبا بالعالم';
      await pumpThemed(
        t,
        const OwnDirection(text: ar, child: Text(ar)),
        withOverlay: false,
      );
      final dir = find
          .ancestor(
            of: find.byType(Text),
            matching: find.byType(Directionality),
          )
          .first;
      expect(t.widget<Directionality>(dir).textDirection, TextDirection.rtl);
      await withShell(t, (s) async {
        s.controller.defaultThreadTitle = 'محادثة جديدة';
        await pumpAct(t, s.controller.createNewFolio);
        expect(s.controller.activeThread?.title, 'محادثة جديدة');
      });
    },
  );

  testWidgets(
    'BistreApp CTA, Settings, provider CRUD, streaming DAG, Unlimited budget, OTA, and RTL',
    (t) async {
      final gw = seedTitleGen(
        title: 'Bistre Chat',
        connected: false,
        thread: false,
      );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        void has(List<String> xs) {
          for (final x in xs) expect(find.text(x), findsOne);
        }

        Future<void> tapAll(List<String> xs) async {
          for (final x in xs) await tapVisible(t, find.text(x));
        }

        Finder edIn(String k) => find.descendant(
          of: find.byKey(Key(k)),
          matching: find.byType(EditableText),
        );

        expect(find.bySemanticsLabel('Send'), findsNothing);
        has(const [
          'Connect an AI provider',
          'Connect and start chatting',
          'Open full provider settings',
        ]);
        await tapVisible(t, find.text('Open full provider settings'));
        expect(find.text('Back to chat'), findsOne);
        for (final n in 'OpenAI,Google Gemini,Anthropic,OpenRouter'.split(','))
          expect(find.text(n), findsWidgets);
        await t.enterText(
          edIn('provider_api_key_input'),
          'sk-test-demo-key-9988',
        );
        await tapAll(const ['Save key', 'Load models']);
        await tapVisible(
          t,
          find.descendant(
            of: find.byType(ProviderModelsList),
            matching: find.text(kTestChatModel),
          ),
        );
        await pumpAct(t, c.dismissToast);
        await tapVisible(t, find.text('Anthropic').first);
        await tapAll(const ['Delete provider', 'Click again to delete']);
        expect(find.text('Anthropic'), findsNothing);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.trust));
        final sw = find.byType(BistreSwitch).first;
        await tapVisible(t, sw);
        expect(t.widget<BistreSwitch>(sw).value, isTrue);
        await pumpAct(t, () => c.setSettingsTab(SettingsTab.updates));
        await tapVisible(t, find.text('Check for updates'));
        has(const ['Update available: v2.6.0', 'Verified']);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        await t.enterText(edIn('composer_input'), 'Xin chào từ Bistre: مرحبا');
        await t.pump();
        await tapVisible(t, find.bySemanticsLabel('Send'));
        has(const ['Reply draft #1', 'fn main() {}']);
        await tapVisible(t, find.bySemanticsLabel('Try again').last);
        has(const ['Reply draft #2', '2 / 2']);
        await tapVisible(t, find.bySemanticsLabel('Previous version'));
        has(const ['Reply draft #1', '1 / 2']);
        await pumpAct(t, c.toggleInspector);
        expect(find.text('Export Markdown'), findsOne);
        await pumpAct(t, c.toggleInspector);
        const mods = [LogicalKeyboardKey.controlLeft];
        await sendKeyChord(t, mods, LogicalKeyboardKey.keyK);
        expect(find.text('Quick actions'), findsOne);
        await pumpAct(t, () => t.sendKeyEvent(LogicalKeyboardKey.escape));
        c.dismissToast();
        await openSettingsOn(s, SettingsTab.appearance);
        await scrollSettingsTo(t, find.text('Tiếng Việt'));
        await tapVisible(t, find.text('Tiếng Việt'));
        expect(find.text('Quay lại trò chuyện'), findsOne);
        await scrollSettingsTo(t, find.text('العربية'));
        await tapVisible(t, find.text('العربية'));
        final ar = find.text('العودة إلى المحادثة');
        expect(ar, findsOne);
        expect(Directionality.of(t.element(ar)), TextDirection.rtl);
        c.closeSettings();
      });
    },
  );

  testWidgets(
    'branch mutations guard stale switches, regen undo cancels target thread, and delete cleans split pane',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final a = gw.seedThread(title: 'Alpha', updatedAtMs: 2000);
      final b = gw.seedThread(title: 'Beta', updatedAtMs: 1000);
      final uA = gw.seedNode(threadId: a.id, role: 'user', content: 'Q-A');
      final rA = gw.seedNode(
        threadId: a.id,
        parentId: uA.id,
        role: 'assistant',
        content: 'R-A',
      );
      gw.seedNode(threadId: b.id, role: 'user', content: 'Q-B');
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        expect(c.activeThread?.id, a.id);

        // Stale edit completing after switching to Beta must not overwrite Beta's nodes.
        gw.gate('editUserNodeAndStream');
        final editFut = c.editUserMessageAndResend(uA.id, 'Edited Q-A');
        await c.selectThread(b.id);
        await pumpFrames(t);
        gw.release('editUserNodeAndStream');
        await editFut;
        await pumpFrames(t);
        expect(c.activeThread?.id, b.id);
        expect(c.visibleBranchNodes.single.content, 'Q-B');

        // Regenerate on Alpha, switch to Beta, tap Undo toast: cancels Alpha, never Beta.
        await c.selectThread(a.id);
        await pumpFrames(t);
        await c.regenerateFromAssistantNode(rA);
        gw.emit(RunStartedEvent(threadId: a.id, nodeId: 'r-new'));
        gw.emit(RunStartedEvent(threadId: b.id, nodeId: 'b-live'));
        await c.selectThread(b.id);
        await pumpFrames(t);
        c.toast.value?.onAction?.call();
        await pumpFrames(t);
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          contains(a.id),
        );
        expect(
          gw.callsTo('cancelActiveRun').map((x) => x.arg(0)),
          isNot(contains(b.id)),
        );

        // Deleting a thread open in SplitSecondaryPane clears its maps and closes split view.
        c.toggleSplitView(secondaryThreadId: a.id);
        c.attachLocalFile('/tmp/alpha.txt', threadId: a.id);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (true, a.id));
        await c.deleteThread(a.id);
        await pumpFrames(t);
        expect((c.splitViewOpen, c.splitSecondaryThreadId), (false, null));
        expect(c.isThreadStreaming(a.id), isFalse);
      });
    },
  );

  Finder editableIn(String key) => find.descendant(
    of: find.byKey(Key(key)),
    matching: find.byType(EditableText),
  );

  testWidgets(
    'inline quick-setup connects starter provider, hides card, and focuses composer',
    (t) async {
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, (s) async {
        expect(find.byType(FolioComposer), findsNothing);
        expect(find.byType(ProviderQuickSetupCard), findsOneWidget);
        for (final label in const [
          'OpenAI',
          'Google Gemini',
          'Anthropic',
          'OpenRouter',
          'Local or custom server',
        ]) {
          expect(find.text(label), findsOneWidget);
        }
        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_chip_anthropic')),
        );
        expect(find.text('Paste your Anthropic API key'), findsOneWidget);
        final editable = editableIn('quick_setup_api_key_input');
        expect(t.widget<EditableText>(editable).obscureText, isTrue);
        await tapVisible(t, find.byKey(const Key('quick_setup_toggle_key')));
        expect(t.widget<EditableText>(editable).obscureText, isFalse);

        await t.enterText(editable, 'sk-ant-inline-test-1234');
        await t.pump();
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        await t.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(find.byType(ProviderQuickSetupCard), findsNothing);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(
          t
              .widget<EditableText>(editableIn('composer_input'))
              .focusNode
              .hasFocus,
          isTrue,
        );
      });
    },
  );

  testWidgets(
    'inline quick-setup connects local server, preserves errors, and adapts to 200% RTL',
    (t) async {
      final gw = RecordingStubGateway();
      await withShell(t, gw: gw, (s) async {
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        expect(find.text('Paste an API key to continue.'), findsOneWidget);
        await tapVisible(
          t,
          find.byKey(const ValueKey('quick_setup_chip_custom')),
        );
        await t.enterText(
          editableIn('quick_setup_server_url_input'),
          'not-a-url',
        );
        await t.pump();
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        expect(
          find.text(
            'Enter a valid server URL starting with http:// or https://.',
          ),
          findsOneWidget,
        );
        expect(
          t
              .widget<EditableText>(editableIn('quick_setup_server_url_input'))
              .controller
              .text,
          'not-a-url',
        );
        await t.enterText(
          editableIn('quick_setup_server_url_input'),
          'http://127.0.0.1:11434/v1',
        );
        await t.enterText(
          editableIn('quick_setup_model_input'),
          kTestLocalModel,
        );
        await t.pump();
        await tapVisible(t, find.byKey(const Key('quick_setup_submit')));
        await t.pumpAndSettle();

        expect(s.controller.hasConfiguredProvider, isTrue);
        expect(find.byType(FolioComposer), findsOneWidget);
        expect(s.controller.providers.last.dialect, 'custom_openai');
        expect(s.controller.providers.last.defaultModel, kTestLocalModel);
        expect(
          t
              .widget<EditableText>(editableIn('composer_input'))
              .focusNode
              .hasFocus,
          isTrue,
        );
      });

      for (final (layout, locale) in const [
        (ShellLayout.phone, 'en'),
        (ShellLayout.phone, 'ar'),
        (ShellLayout.desktop, 'ar'),
      ]) {
        await withShell(
          t,
          gw: RecordingStubGateway(),
          layout: layout,
          scale: 2.0,
          locale: locale,
          (s) async {
            expect(find.byType(ProviderQuickSetupCard), findsOneWidget);
            expect(t.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'ContextGaugeRing omits bare 0 label when limit is null or zero and used is 0',
    (t) async {
      await pumpFresh(
        t,
        const ContextGaugeRing(usage: EngineContextBreakdown.empty),
      );
      expect(find.text('0'), findsNothing);
      await pumpFresh(
        t,
        const ContextGaugeRing(
          usage: EngineContextBreakdown.empty,
          limitTokens: 0,
        ),
      );
      expect(find.text('0'), findsNothing);
      await pumpFresh(
        t,
        const ContextGaugeRing(
          usage: EngineContextBreakdown(
            categories: <EngineContextCategory>[
              EngineContextCategory(kind: 'messages', tokens: 240, count: 2),
            ],
            totalSent: 240,
          ),
        ),
      );
      expect(find.text('240'), findsOneWidget);
    },
  );

  testWidgets(
    'Desktop header exposes search, inspector, split view, and shortcut tooltips',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        final searchLabel = s.t(L10nKey.shellHeaderSearchMessages);
        final inspectorLabel = s.t(L10nKey.chatInspectorTitle);
        final splitLabel = s.t(L10nKey.paletteSplitView);
        final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
        final searchTooltip = formatHeaderTooltip(
          s.l10n,
          searchLabel,
          c.shortcutFor('search'),
        );
        final actionsTooltip = formatHeaderTooltip(
          s.l10n,
          actionsLabel,
          c.shortcutFor('palette'),
        );

        expect(_headerSem(searchLabel), findsOneWidget);
        expect(_headerSem(inspectorLabel), findsOneWidget);
        expect(_headerSem(splitLabel), findsOneWidget);
        expect(_headerSem(actionsLabel), findsOneWidget);
        expect(_headerIconBtn(t, searchLabel).tooltip, searchTooltip);
        expect(searchTooltip, contains(c.shortcutFor('search')));
        expect(
          find.descendant(
            of: find.byType(ChatHeaderActions),
            matching: find.byWidgetPredicate(
              (w) => w is HoverHint && w.message == actionsTooltip,
            ),
          ),
          findsOneWidget,
        );
        expect(_headerIconBtn(t, searchLabel).active, isFalse);

        await tapSettled(t, _headerSem(searchLabel));
        expect(c.searchPanelOpen, isTrue);
        expect(_headerIconBtn(t, searchLabel).active, isTrue);
        await tapSettled(t, _headerSem(searchLabel));
        expect(c.searchPanelOpen, isFalse);

        await tapSettled(t, _headerSem(inspectorLabel));
        expect(c.inspectorOpen, isTrue);
        expect(_headerIconBtn(t, inspectorLabel).active, isTrue);
        await tapSettled(t, _headerSem(inspectorLabel));
        expect(c.inspectorOpen, isFalse);

        await tapSettled(t, _headerSem(splitLabel));
        expect(c.splitViewOpen, isTrue);
        expect(_headerIconBtn(t, splitLabel).active, isTrue);
        await tapSettled(t, _headerSem(splitLabel));
        expect(c.splitViewOpen, isFalse);
      });
    },
  );

  testWidgets(
    'Narrow desktop (< 960 dp) hides split view while keeping search and inspector',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        t.view.physicalSize = const Size(840, 820);
        if (c.sidebarOpen) c.toggleSidebar();
        await t.pumpAndSettle();

        final searchLabel = s.t(L10nKey.shellHeaderSearchMessages);
        final inspectorLabel = s.t(L10nKey.chatInspectorTitle);
        expect(_headerSem(s.t(L10nKey.paletteSplitView)), findsNothing);
        expect(_headerSem(searchLabel), findsOneWidget);
        expect(_headerSem(inspectorLabel), findsOneWidget);

        await tapSettled(t, _headerSem(inspectorLabel));
        expect(c.inspectorOpen, isTrue);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Phone header keeps compact controls and overflow menu triggers all chat actions',
    (t) async {
      await withShell(t, layout: ShellLayout.phone, (s) async {
        final c = s.controller;
        final actionsLabel = s.t(L10nKey.shellHeaderChatActions);
        final actions = find.byType(ChatHeaderActions);
        expect(_headerSem(s.t(L10nKey.studioTitle)), findsNothing);
        expect(_headerSem(s.t(L10nKey.sidebarSettings)), findsNothing);
        expect(
          find.descendant(of: actions, matching: find.byType(HoverHint)),
          findsNWidgets(2),
        );

        await tapSettled(t, _headerSem(actionsLabel));
        expect(
          find.text(s.t(L10nKey.shellHeaderSearchMessages)),
          findsOneWidget,
        );
        expect(find.text(s.t(L10nKey.chatInspectorTitle)), findsOneWidget);
        expect(find.text(s.t(L10nKey.shortcutPalette)), findsOneWidget);
        expect(find.text(s.t(L10nKey.threadRegenerateTitle)), findsNothing);

        await tapSettled(t, find.text(s.t(L10nKey.shortcutPalette)));
        expect(c.commandPaletteOpen, isTrue);
        await popRoute(t);
        expect(c.commandPaletteOpen, isFalse);

        await c.submitPassage('Hello from phone');
        await t.pumpAndSettle();

        await tapSettled(t, _headerSem(actionsLabel));
        expect(find.text(s.t(L10nKey.threadPin)), findsOneWidget);
        expect(find.text(s.t(L10nKey.threadRegenerateTitle)), findsOneWidget);
        await tapSettled(t, find.text(s.t(L10nKey.threadPin)));
        expect(c.activeThread?.isPinned, isTrue);

        await tapSettled(t, _headerSem(actionsLabel));
        expect(find.text(s.t(L10nKey.threadUnpin)), findsOneWidget);
        await tapSettled(t, find.text(s.t(L10nKey.chatInspectorTitle)));
        expect(c.inspectorOpen, isTrue);
      });
    },
  );

  testWidgets(
    'InlineTitleEditor and FolioSidebar restore focus after rename commit and cancel without stealing blur focus',
    (t) async {
      await withShell(t, (s) async {
        Finder inWidget<W>(Finder m) =>
            find.descendant(of: find.byType(W), matching: m);
        final headerBtn = inWidget<InlineTitleEditor>(
          find.byType(HeaderPressable),
        );
        bool? headerFocused() =>
            t.widget<HeaderPressable>(headerBtn).focusNode?.hasFocus;
        await tapSettled(t, headerBtn);
        await t.enterText(
          inWidget<InlineTitleEditor>(find.byType(EditableText)),
          'Renamed Header',
        );
        await t.testTextInput.receiveAction(TextInputAction.done);
        await t.pumpAndSettle();
        expect(
          (s.controller.activeThread?.title, headerFocused()),
          ('Renamed Header', true),
        );

        await tapSettled(t, headerBtn);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(headerFocused(), isTrue);

        await tapSettled(t, headerBtn);
        final composer = editableIn('composer_input');
        await tapSettled(t, composer);
        expect(
          (
            t.widget<EditableText>(composer).focusNode.hasFocus,
            headerFocused(),
          ),
          (true, false),
        );

        final sidebarTile = inWidget<FolioSidebar>(find.byType(ThreadListTile));
        bool? tileFocused() =>
            t.widget<ThreadListTile>(sidebarTile.first).focusNode?.hasFocus;
        t.widget<ThreadListTile>(sidebarTile.first).focusNode?.requestFocus();
        await t.pumpAndSettle();
        final renameBtn = find.descendant(
          of: sidebarTile.first,
          matching: iconButtonByLabel(s.t(L10nKey.threadRename)),
        );
        await tapSettled(t, renameBtn);
        await t.enterText(
          inWidget<FolioSidebar>(find.byType(EditableText)).last,
          'Sidebar Renamed',
        );
        await tapSettled(
          t,
          inWidget<FolioSidebar>(iconButtonByLabel(s.t(L10nKey.threadSave))),
        );
        expect(
          (s.controller.activeThread?.title, tileFocused()),
          ('Sidebar Renamed', true),
        );

        await tapSettled(t, renameBtn);
        await tapSettled(
          t,
          inWidget<FolioSidebar>(iconButtonByLabel(s.t(L10nKey.threadCancel))),
        );
        expect(tileFocused(), isTrue);
      });
    },
  );

  testWidgets(
    'ProviderQuickSetupCard binds inline errorText, clears on edit/switch, and shows backend error',
    (t) async {
      final gw = RecordingStubGateway()
        ..on<EngineProvider>(
          'setProviderApiKey',
          (_) => throw StateError('diag.provider.auth_failed'),
        );
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.bootstrap('/tmp/bistre_quick_setup_err');
      final l = await pumpFresh(
        t,
        SingleChildScrollView(
          child: ProviderQuickSetupCard(controller: c, onOpenProviders: () {}),
        ),
        size: const Size(640, 720),
        settle: true,
      );
      final submit = find.byKey(const Key('quick_setup_submit'));
      final keyField = find.byKey(const Key('quick_setup_api_key_input'));

      // Empty API key binds inline errorText directly on the input.
      await tapSettled(t, submit);
      expect(
        t.widget<QuillInput>(keyField).errorText,
        l.t(L10nKey.providerSetupErrorKey),
      );
      // Typing clears inline error.
      await t.enterText(
        find.descendant(of: keyField, matching: find.byType(EditableText)),
        'sk-test',
      );
      await t.pump();
      expect(t.widget<QuillInput>(keyField).errorText, isNull);

      // Re-trigger error then switch to custom/local option -> clears error.
      await t.enterText(
        find.descendant(of: keyField, matching: find.byType(EditableText)),
        '',
      );
      await tapSettled(t, submit);
      expect(t.widget<QuillInput>(keyField).errorText, isNotNull);
      await tapSettled(
        t,
        find.byKey(const ValueKey('quick_setup_chip_custom')),
      );
      final urlField = find.byKey(const Key('quick_setup_server_url_input'));
      expect(t.widget<QuillInput>(urlField).errorText, isNull);

      // Invalid server URL binds inline errorText and clears on edit.
      await tapSettled(t, submit);
      expect(
        t.widget<QuillInput>(urlField).errorText,
        l.t(L10nKey.providerSetupErrorUrl),
      );
      await t.enterText(
        find.descendant(of: urlField, matching: find.byType(EditableText)),
        'http://localhost:11434/v1',
      );
      await t.pump();
      expect(t.widget<QuillInput>(urlField).errorText, isNull);

      // Backend save failure renders form-level error without field errorText.
      await tapSettled(
        t,
        find.byKey(const ValueKey('quick_setup_chip_openai')),
      );
      await t.enterText(
        find.descendant(of: keyField, matching: find.byType(EditableText)),
        'sk-fail',
      );
      await tapSettled(t, submit);
      expect(t.widget<QuillInput>(keyField).errorText, isNull);
      expect(find.byType(QuillInlineError), findsOneWidget);
    },
  );
}
