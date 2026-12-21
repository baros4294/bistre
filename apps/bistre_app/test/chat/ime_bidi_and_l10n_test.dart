import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/composer_notice.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/prompt_library_ops.dart';
import 'package:bistre_app/features/chat/composer/prompt_template_variables.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/feed/usage_details_pill.dart';
import 'package:bistre_app/features/chat/markdown/code_wrap_scope.dart';
import 'package:bistre_app/features/chat/markdown/markdown_code_card.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/mermaid_canvas_view.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'IME helper ignores collapsed ranges and QuillInput blocks post-confirm double-submit',
    (tester) async {
      expect(isImeComposing(TextEditingValue.empty), isFalse);
      expect(
        isImeComposing(
          const TextEditingValue(
            text: 'việt',
            composing: TextRange.collapsed(4),
          ),
        ),
        isFalse,
      );
      expect(
        isImeComposing(
          const TextEditingValue(
            text: 'việt',
            composing: TextRange(start: 0, end: 4),
          ),
        ),
        isTrue,
      );

      var fakeNow = 1000;
      final guard = ImeSubmitGuard(nowMs: () => fakeNow);
      guard
        ..observeComposing(true)
        ..observeComposing(false);
      expect(guard.recentlyEndedComposing(), isTrue);
      fakeNow += 80;
      expect(guard.recentlyEndedComposing(), isFalse);
      guard.armStaleClear('việt');
      expect(guard.consumeStaleClearedText('việt'), isTrue);
      expect(guard.consumeStaleClearedText('việt'), isFalse);

      final ctrl = TextEditingController();
      final focus = FocusNode();
      var submits = 0;
      addTearDown(() {
        ctrl.dispose();
        focus.dispose();
      });

      await pumpFresh(
        tester,
        QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: 'Message',
          semanticsLabel: 'Message',
          onSubmitted: () => submits++,
        ),
      );
      focus.requestFocus();
      await tester.pump();

      ctrl.value = const TextEditingValue(
        text: 'việt',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 0, end: 4),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(submits, 0);

      // Simulate Linux ibus/fcitx5 or Windows TSF collapsing composing right before Enter.
      ctrl.value = const TextEditingValue(
        text: 'việt',
        selection: TextSelection.collapsed(offset: 4),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(submits, 0);

      // After the brief commit window passes, deliberate Enter submits normally.
      await tester.pump(const Duration(milliseconds: 90));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(submits, 1);
    },
  );

  testWidgets(
    'FolioComposer Send-tap flushes active IME composition and discards stale re-insertion',
    (tester) async {
      await withShell(tester, (s) async {
        final editable = tester.widget<EditableText>(
          find.descendant(
            of: find.byKey(const Key('composer_input')),
            matching: find.byType(EditableText),
          ),
        );
        editable.controller.value = const TextEditingValue(
          text: 'việt',
          selection: TextSelection.collapsed(offset: 4),
          composing: TextRange(start: 0, end: 4),
        );
        await tester.pump();

        final sendBtn = find.byWidgetPredicate(
          (w) =>
              w is ComposerCircleAction &&
              w.semanticsLabel == s.t(L10nKey.shellComposerSend),
        );
        await tester.tap(sendBtn);
        await pumpFrames(tester, 4);

        final sent = s.gateway.callsTo('sendAndStreamReply');
        expect(sent, hasLength(1));
        expect(sent.single.args['userContent'], 'việt');
        expect(editable.controller.text, isEmpty);

        // Stale post-clear IME delta re-inserting the exact sent text is discarded.
        editable.controller.value = const TextEditingValue(
          text: 'việt',
          selection: TextSelection.collapsed(offset: 4),
          composing: TextRange(start: 0, end: 4),
        );
        await tester.pump();
        expect(editable.controller.text, isEmpty);

        // Fresh user typing right after send is preserved.
        editable.controller.value = const TextEditingValue(
          text: 'xin chào',
          selection: TextSelection.collapsed(offset: 8),
        );
        await tester.pump();
        expect(editable.controller.text, 'xin chào');
      });
    },
  );

  testWidgets(
    'Arabic RTL BiDi isolation covers UsageDetailsPill, FencedCodeCard, and Markdown links',
    (tester) async {
      final l10n = await pumpFresh(
        tester,
        const Center(
          child: UsageDetailsPill(
            usage: NodeUsageMeta(
              providerName: 'OpenAI',
              modelId: kTestChatModel,
              inputTokens: 418,
              outputTokens: 246,
              costMicros: 3100,
            ),
            summaryText: '↑418 ↓246 \$0.0031',
            reduceMotionOverride: true,
          ),
        ),
        locale: 'ar',
      );
      final pillText = tester
          .widget<InkText>(
            find.descendant(
              of: find.byType(UsageDetailsPill),
              matching: find.byType(InkText),
            ),
          )
          .data;
      expect(pillText, contains('\u2066↑418\u2069'));
      expect(pillText, contains('\u2066↓246\u2069'));
      expect(pillText, contains('\u2066\$0.0031\u2069'));
      await tester.tap(find.byType(UsageDetailsPill));
      await pumpFrames(tester);
      expect(find.text('\u2066\$0.0031\u2069'), findsOneWidget);

      await pumpFresh(
        tester,
        FencedCodeCard(
          language: 'rust',
          code: 'fn a() {}\nfn b() {}\nfn c() {}',
          onCopyCode: (_) {},
        ),
        locale: 'ar',
      );
      final headerEl = tester.element(find.byType(CodeLangLabel));
      expect(Directionality.of(headerEl), TextDirection.rtl);
      final headerLabel = tester
          .widget<InkText>(
            find.descendant(
              of: find.byType(CodeLangLabel),
              matching: find.byType(InkText),
            ),
          )
          .data;
      expect(headerLabel, contains(l10n.isolateLtr('rust')));
      final bodyText = tester.widget<RichText>(
        find.descendant(
          of: find.byType(CodeChunkRichText),
          matching: find.byType(RichText),
        ),
      );
      expect(bodyText.textDirection, TextDirection.ltr);

      await pumpFresh(
        tester,
        MarkdownFolioView(
          markdown: 'اقرأ [رابط عربي](https://example.test) و https://example.test/api و `src/main.rs` و ![وصف الصورة](https://example.test/a.png) و ![](https://example.test/b.png)',
          onCopyCode: (_) {},
        ),
        locale: 'ar',
      );
      final plain = tester
          .widgetList<RichText>(
            find.descendant(
              of: find.byType(MarkdownFolioView),
              matching: find.byType(RichText),
            ),
          )
          .map((w) => w.text.toPlainText())
          .join(' ');
      expect(plain, contains('\u2068رابط عربي\u2069'));
      expect(plain, isNot(contains('\u2066رابط عربي\u2069')));
      expect(plain, contains('\u2066https://example.test/api\u2069'));
      expect(plain, contains('\u2066src/main.rs\u2069'));
      expect(plain, contains('\u2068وصف الصورة\u2069'));
      expect(plain, contains('\u2066https://example.test/b.png\u2069'));
    },
  );

  testWidgets(
    'MermaidCanvasView adapts node height for Arabic, Vietnamese diacritics, and text scale',
    (tester) async {
      const asciiSeq = 'sequenceDiagram\nA->>B: Hi';
      const tallSeq =
          'sequenceDiagram\n'
          'participant A as Nguyễn Tiến Dũng — Phê duyệt kế hoạch triển khai\n'
          'participant B as مراجعة معمارية النظام وتدقيق الأمان\n'
          'A->>B: Xác nhận hoàn tất kiểm thử';
      final asciiLayout = MermaidCanvasView.debugMeasureLayout(asciiSeq);
      final tallLayout = MermaidCanvasView.debugMeasureLayout(tallSeq);
      final scaledLayout = MermaidCanvasView.debugMeasureLayout(
        tallSeq,
        textScale: 1.6,
      );

      expect(asciiLayout.seqBoxHeight, greaterThan(34.0));
      expect(tallLayout.seqBoxHeight, greaterThan(asciiLayout.seqBoxHeight));
      expect(scaledLayout.seqBoxHeight, greaterThan(tallLayout.seqBoxHeight));
      expect(
        scaledLayout.canvasSize.height,
        lessThanOrEqualTo(MermaidCanvasView.maxCanvasExtent),
      );

      await pumpFresh(
        tester,
        MermaidCanvasView(source: tallSeq, onCopySource: (_) {}),
        locale: 'ar',
        textScale: 1.5,
      );
      expect(MermaidCanvasView.debugActiveTextPainters, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'RTL icon mirroring table includes directional glyphs with zero chevron double-flip',
    (tester) async {
      const mirrored = <BistreUiIcon>[
        BistreUiIcon.arrowBack,
        BistreUiIcon.chevronStart,
        BistreUiIcon.chevronEnd,
        BistreUiIcon.send,
        BistreUiIcon.wrap,
        BistreUiIcon.volume,
        BistreUiIcon.sidebar,
        BistreUiIcon.reply,
        BistreUiIcon.rewind,
        BistreUiIcon.exportIcon,
      ];
      for (final icon in mirrored) {
        expect(icon.mirrorsInRtl, isTrue, reason: icon.name);
      }
      expect(BistreUiIcon.check.mirrorsInRtl, isFalse);
      expect(BistreUiIcon.settings.mirrorsInRtl, isFalse);

      await pumpFresh(
        tester,
        const BistreIcon(BistreUiIcon.send),
        locale: 'ar',
      );
      expect(
        find.descendant(
          of: find.byType(BistreIcon),
          matching: find.byType(Transform),
        ),
        findsOneWidget,
      );
      await pumpFresh(tester, const BistreIcon(BistreUiIcon.send));
      expect(
        find.descendant(
          of: find.byType(BistreIcon),
          matching: find.byType(Transform),
        ),
        findsNothing,
      );

      await withShell(tester, locale: 'ar', (s) async {
        await pumpFresh(
          tester,
          AppearanceSettingsView(controller: s.controller),
          locale: 'ar',
        );
        final moreFinder = find.text(
          s.t(L10nKey.settingsAppearanceMoreOptions),
        );
        await tester.scrollUntilVisible(
          moreFinder,
          300,
          scrollable: find.byType(Scrollable).first,
        );
        final moreRow = find.ancestor(
          of: moreFinder,
          matching: find.byType(Row),
        );
        final moreChevron = tester.widget<BistreIcon>(
          find.descendant(of: moreRow.first, matching: find.byType(BistreIcon)),
        );
        expect(moreChevron.icon, BistreUiIcon.chevronEnd);

        await pumpFresh(
          tester,
          RunsDockPanel(controller: s.controller),
          locale: 'ar',
        );
        final dockChevrons = tester
            .widgetList<BistreIcon>(
              find.descendant(
                of: find.byType(RunsDockPanel),
                matching: find.byType(BistreIcon),
              ),
            )
            .where(
              (w) =>
                  w.icon == BistreUiIcon.chevronStart ||
                  w.icon == BistreUiIcon.chevronEnd,
            );
        expect(dockChevrons, isNotEmpty);
        expect(
          dockChevrons.every((w) => w.icon == BistreUiIcon.chevronEnd),
          isTrue,
        );
      });
    },
  );

  testWidgets(
    'AssistantPresetIcon uses localized keys and ComposerNotice localizes and isolates reasons',
    (tester) async {
      final l10n = loadShellCatalogs();
      expect(
        AssistantPresetIcon.values.map((p) => p.labelKey).toSet(),
        hasLength(12),
      );
      for (final loc in const ['en', 'ar', 'vi']) {
        l10n.setLocale(loc);
        for (final preset in AssistantPresetIcon.values) {
          expect(l10n.t(preset.labelKey), isNot(preset.labelKey.key));
        }
      }

      await withShell(tester, locale: 'ar', (s) async {
        s.gateway.emit(
          const DiagnosticRaisedEvent(
            key: 'diag.unknown.sample',
            detailCode: 'reason=http_502',
          ),
        );
        await pumpFrames(tester, 2);
        expect(find.byType(ComposerNotice), findsOneWidget);
        expect(
          find.text(
            s.t(L10nKey.chatDiagUnknownCode, {
              'detail': s.l10n.isolateLtr('diag.unknown.sample'),
            }),
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            s.t(L10nKey.chatDiagUnknownCode, {
              'detail': s.l10n.isolateLtr('http_502'),
            }),
          ),
          findsOneWidget,
        );

        s.gateway.emit(
          const DiagnosticRaisedEvent(
            key: 'diag.provider.request_failed',
            detailCode: 'reason=diag.provider.rate_limited',
          ),
        );
        await pumpFrames(tester, 2);
        expect(
          find.text(s.l10n.tRawKey('diag.provider.rate_limited')),
          findsOneWidget,
        );

        s.gateway.emit(
          const DiagnosticRaisedEvent(
            key: 'diag.provider.request_failed',
            detailCode: 'reason=Upstream timeout',
          ),
        );
        await pumpFrames(tester, 2);
        expect(
          find.text(
            s.t(L10nKey.chatDiagProviderReason, {
              'reason': s.l10n.isolate('Upstream timeout'),
            }),
          ),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'money sign, compactCount, NaN plurals, underscore locales, and cold-start RTL',
    (tester) async {
      expect(formatMicrosUsd(-50000), r'-$0.05');
      expect(
        formatMicrosUsd(-3100, showSubCent: true, isolateLtr: true),
        '\u2066-\$0.0031\u2069',
      );

      final l10n = loadShellCatalogs();
      expect(l10n.compactCount(420), '420');
      expect(
        l10n.compactCount(1500),
        l10n.t(L10nKey.appCompactThousands, const {'value': '1.5'}),
      );
      expect(
        l10n.compactCount(2400000),
        l10n.t(L10nKey.appCompactMillions, const {'value': '2.4'}),
      );

      expect(resolveCldrPlural('ar_EG', double.nan), PluralCategory.other);
      expect(resolveCldrPlural('en_US', double.infinity), PluralCategory.other);
      expect(
        evaluateIcuMessage(
          '{c, plural, =0{zero} one{one} other{# items}}',
          'ar_EG',
          const {'c': double.nan},
        ),
        '0 items',
      );

      expect(normalizeLocaleCode('ar_EG'), 'ar');
      expect(normalizeLocaleCode('vi_VN'), 'vi');
      l10n.setLocale('ar_EG');
      expect(l10n.activeLocale, 'ar');
      expect(l10n.textDirection, TextDirection.rtl);
      l10n.setLocale('vi_VN');
      expect(l10n.activeLocale, 'vi');
      expect(l10n.textDirection, TextDirection.ltr);

      final coldRtl = BistreLocalizationController.deferred(
        initialLocale: 'ar_EG',
      );
      addTearDown(coldRtl.dispose);
      expect(coldRtl.textDirection, TextDirection.rtl);

      l10n.setLocale('en');
      expect(
        l10n.t(L10nKey.agentNotifReadyBackground),
        isNot(L10nKey.agentNotifReadyBackground.key),
      );
    },
  );

  testWidgets(
    'formatClockTime and PassageItem honor 12-hour vs 24-hour preference',
    (tester) async {
      final l10n = loadShellCatalogs();
      final afternoon = DateTime(2026, 1, 2, 15, 5);
      expect(l10n.formatClockTime(afternoon, use24Hour: true), '15:05');
      expect(
        l10n.formatClockTime(afternoon, use24Hour: false),
        '3:05 ${l10n.t(L10nKey.appTimePm)}',
      );
      expect(
        l10n.formatClockTime(DateTime(2026, 1, 2, 0, 7), use24Hour: false),
        '12:07 ${l10n.t(L10nKey.appTimeAm)}',
      );

      final node = EngineNode(
        id: 'n1',
        threadId: 't1',
        role: 'user',
        content: 'hello',
        createdAtMs: afternoon.millisecondsSinceEpoch,
      );
      Widget buildPassage(bool use24h) => Builder(
        builder: (ctx) => MediaQuery(
          data: MediaQuery.of(ctx).copyWith(alwaysUse24HourFormat: use24h),
          child: PassageItem(
            node: node,
            assistantName: 'Bistre',
            activeProvider: null,
            layoutMode: FolioLayoutMode.openFolio,
            showTokenMetrics: false,
            prefs: const UiDisplayPrefs(showUserTimestamp: true),
            branchInfo: null,
            showBottomDivider: false,
            reduceMotionOverride: true,
            onOpenAttachment: (_) {},
            onCopy: () {},
            onCopyCode: (_) {},
            onSaveCode: (_, _) async {},
            onReply: () {},
            onQuoteThinking: (_) {},
            onToggleContextPin: null,
            onEditResend: null,
            onRegenerate: null,
            onDelete: null,
            onBranchDelta: null,
          ),
        ),
      );

      await pumpFresh(tester, buildPassage(true));
      expect(find.textContaining('15:05', findRichText: true), findsOneWidget);
      await pumpFresh(tester, buildPassage(false));
      expect(
        find.textContaining(
          '3:05 ${l10n.t(L10nKey.appTimePm)}',
          findRichText: true,
        ),
        findsOneWidget,
      );
    },
  );

  test('extractPromptVariables and renderPromptTemplate handle defaults', () {
    const body =
        'Explain {{topic}} to {{audience|general readers}} about {{ topic }}.';
    final vars = extractPromptVariables(body);
    expect(vars.map((v) => v.name).toList(), <String>['topic', 'audience']);
    expect(vars[0].defaultValue, isEmpty);
    expect(vars[1].defaultValue, 'general readers');
    expect(
      renderPromptTemplate(body, const <String, String>{'topic': 'SQLite'}),
      'Explain SQLite to general readers about SQLite.',
    );
    expect(
      renderPromptTemplate(body, const <String, String>{
        'topic': 'WAL',
        'audience': 'engineers',
      }),
      'Explain WAL to engineers about WAL.',
    );
    expect(extractPromptVariables('Plain prompt without vars'), isEmpty);
    const sample = EnginePromptTemplate(
      id: 'p1',
      title: 'Architecture Review',
      body: 'Audit lock contention and tail latency',
      tags: <String>['rust', 'perf'],
    );
    expect(promptMatchesQuery(sample, ''), isTrue);
    expect(promptMatchesQuery(sample, 'arch'), isTrue);
    expect(promptMatchesQuery(sample, 'rust'), isTrue);
    expect(promptMatchesQuery(sample, 'latency'), isTrue);
    expect(promptMatchesQuery(sample, 'python'), isFalse);
  });

  testWidgets('variable fill dialog previews, substitutes, and honors IME', (
    t,
  ) async {
    final composerEd = find.descendant(
      of: find.byKey(const Key('composer_input')),
      matching: find.byType(EditableText),
    );
    await withShell(t, (s) async {
      await s.controller.savePromptTemplate(
        const EnginePromptTemplate(
          title: 'Explain Topic',
          body: 'Explain {{topic}} for {{audience|beginners}} clearly.',
          tags: <String>['learn'],
        ),
        showSavedToast: false,
      );
      await t.tap(composerEd);
      await t.enterText(composerEd, '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();
      expect(
        find.byKey(const Key('prompt_variable_fill_dialog')),
        findsOneWidget,
      );
      expect(find.text('Explain  for beginners clearly.'), findsOneWidget);

      final topicField = find.descendant(
        of: find.byKey(const Key('prompt_var_input_topic')),
        matching: find.byType(EditableText),
      );
      await t.enterText(topicField, 'B-trees');
      await t.pump();
      expect(
        find.text('Explain B-trees for beginners clearly.'),
        findsOneWidget,
      );

      final composerCtrl = t.widget<EditableText>(composerEd).controller;
      composerCtrl.value = const TextEditingValue(
        text: '/explain',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 0, end: 8),
      );
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();
      expect(composerCtrl.text, '/explain');

      composerCtrl.value = const TextEditingValue(
        text: '/ex',
        selection: TextSelection.collapsed(offset: 3),
      );
      await t.enterText(composerEd, '/explain');
      await t.pumpAndSettle();
      await t.tap(find.text('Explain Topic'));
      await t.pumpAndSettle();
      await t.enterText(topicField, 'B-trees');
      await t.tap(find.byKey(const Key('prompt_variable_insert_btn')));
      await t.pumpAndSettle();
      expect(
        t.widget<EditableText>(composerEd).controller.text,
        'Explain B-trees for beginners clearly.',
      );
    });
  });

  testWidgets('Studio file cards omit BLAKE3 hashes and show timestamps', (
    t,
  ) async {
    final createdDt = DateTime(2026, 6, 15, 14, 30);
    for (final locale in const <String>['en', 'vi', 'ar']) {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final cps = <EngineCheckpoint>[];
      gw.on<List<EngineCheckpoint>>('listCheckpoints', (_) => cps);
      await withShell(t, gw: gw, locale: locale, (h) async {
        final tid = h.controller.activeThread!.id;
        cps.addAll(<EngineCheckpoint>[
          EngineCheckpoint(
            id: 'cp-created',
            threadId: tid,
            filePath: 'lib/new_widget.dart',
            preHashBlake3: kAbsentFileDigest,
            postHashBlake3: '1122334455667788',
            createdAtMs: createdDt.millisecondsSinceEpoch,
          ),
          EngineCheckpoint(
            id: 'cp-edited',
            threadId: tid,
            filePath: 'lib/existing.dart',
            preHashBlake3: 'aabbccdd11223344',
            postHashBlake3: '9988776655443322',
            createdAtMs: 0,
          ),
        ]);
        final expectedTime = h.l10n.formatClockTime(
          createdDt,
          use24Hour: false,
        );
        await pumpFresh(
          t,
          SizedBox(
            width: 312,
            height: 600,
            child: ListenableBuilder(
              listenable: h.controller,
              builder: (_, _) => ChatFilesTab(controller: h.controller),
            ),
          ),
          textScale: 2.0,
          locale: locale,
          settle: true,
        );
        expect(find.textContaining('11223344'), findsNothing);
        expect(find.textContaining('aabbccdd'), findsNothing);
        expect(find.textContaining('99887766'), findsNothing);
        expect(find.textContaining(expectedTime), findsOneWidget);
        expect(find.text(h.t(L10nKey.studioCommentAdd)), findsNWidgets(2));
        expect(find.text(h.t(L10nKey.toolRewind)), findsNWidgets(2));
        expect(t.takeException(), isNull);
      });
    }
  });
}
