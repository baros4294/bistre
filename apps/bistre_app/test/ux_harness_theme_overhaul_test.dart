import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/bistre_color_picker.dart';
import 'package:bistre_app/design/bistre_icons.dart';
import 'package:bistre_app/design/bistre_theme.dart';
import 'package:bistre_app/design/fuzzy_search.dart';
import 'package:bistre_app/design/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/turn_timeline.dart';
import 'package:bistre_app/features/chat/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/studio/chat_files_tab.dart';
import 'package:bistre_app/features/studio/runs_dock_panel.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine_gateway.dart';
import 'support/gallery_harness.dart';
import 'support/shell_harness.dart';

class _DynamicOverlayHost extends StatefulWidget {
  const _DynamicOverlayHost({required this.child});

  final Widget child;

  @override
  State<_DynamicOverlayHost> createState() => _DynamicOverlayHostState();
}

class _DynamicOverlayHostState extends State<_DynamicOverlayHost> {
  late final OverlayEntry _entry = OverlayEntry(
    builder: (_) => Center(child: widget.child),
  );

  @override
  void didUpdateWidget(_DynamicOverlayHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    _entry.markNeedsBuild();
  }

  @override
  Widget build(BuildContext context) =>
      Overlay(initialEntries: <OverlayEntry>[_entry]);
}

void main() {
  Widget wrapHost(
    BistreLocalizationController l10n,
    Widget child, {
    BistreThemeData theme = BistreThemeData.warmSepia,
    TextDirection textDirection = TextDirection.ltr,
  }) => BistreLocalizations(
    controller: l10n,
    child: Directionality(
      textDirection: textDirection,
      child: BistreTheme(
        data: theme,
        child: _DynamicOverlayHost(child: child),
      ),
    ),
  );

  testWidgets(
    'EngravedIcon switching assetPath clears stale picture instead of poisoning cache',
    (tester) async {
      final l10n = loadDiskCatalogs();
      EngravedIcon.clearRasterCache();
      await tester.pumpWidget(
        wrapHost(
          l10n,
          EngravedIcon(
            assetPath: BistreUiIcon.send.assetPath,
            semanticsLabel: '',
            size: 16,
            color: BistreThemeData.warmSepia.inkPrimary,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.pumpWidget(
        wrapHost(
          l10n,
          EngravedIcon(
            assetPath: BistreUiIcon.stop.assetPath,
            semanticsLabel: '',
            size: 16,
            color: BistreThemeData.warmSepia.statusErr,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final icon = tester.widget<EngravedIcon>(find.byType(EngravedIcon));
      expect(icon.assetPath, BistreUiIcon.stop.assetPath);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ComposerDesktopTrailingActions while streaming shows Queue, primary Send now, and danger Stop',
    (tester) async {
      final l10n = loadDiskCatalogs();
      final ctrl = TextEditingController(text: 'follow up');
      addTearDown(ctrl.dispose);
      var queued = 0;
      var steered = 0;
      var stopped = 0;

      await tester.pumpWidget(
        wrapHost(
          l10n,
          ComposerDesktopTrailingActions(
            textController: ctrl,
            hasAttachments: false,
            streaming: true,
            dictating: false,
            canCaptureMic: false,
            liveVoiceActive: false,
            onSend: () => queued++,
            onSteerNow: () => steered++,
            onStop: () => stopped++,
            onDictate: () {},
            onToggleLive: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final queueAction = tester.widget<ComposerCircleAction>(
        find.byKey(const ValueKey<String>('composer_queue')),
      );
      final steerBtn = tester.widget<EngravedButton>(
        find.byKey(const ValueKey<String>('composer_steer_now')),
      );
      final stopAction = tester.widget<ComposerCircleAction>(
        find.byKey(const ValueKey<String>('composer_stop')),
      );

      expect(queueAction.icon, BistreUiIcon.queue);
      expect(steerBtn.primary, isTrue);
      expect(stopAction.icon, BistreUiIcon.stop);
      expect(stopAction.danger, isTrue);
      expect(
        find.byWidgetPredicate(
          (w) => w is ComposerCircleAction && w.icon == BistreUiIcon.send,
        ),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey<String>('composer_queue')));
      await tester.tap(
        find.byKey(const ValueKey<String>('composer_steer_now')),
      );
      await tester.tap(find.byKey(const ValueKey<String>('composer_stop')));
      expect((queued, steered, stopped), (1, 1, 1));
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer renders edit diff counts, line range, ToolDiffViewer, and full shell command',
    (tester) async {
      final l10n = loadDiskCatalogs();
      const diff =
          '--- a/src/app.dart\n+++ b/src/app.dart\n@@ -120,4 +120,6 @@\n line0\n-oldLine\n+newLine1\n+newLine2\n+newLine3\n tail';
      const longCmd =
          'cargo nextest run -p bistre-core --verbose --status-level all '
          '--final-status-level all --no-fail-fast '
          'a_very_long_command_with_over_two_hundred_characters_that_must_never_be_truncated_inside_the_expanded_shell_card_body';
      expect(longCmd.length, greaterThan(180));

      final steps = <TurnTimelineStep>[
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'edit-1',
            toolName: 'edit',
            summary: 'edit src/app.dart',
            status: 'completed',
            diffText: diff,
            durationMs: 420,
          ),
        ),
        const ToolTimelineStep(
          entry: ToolActivityEntry(
            id: 'shell-1',
            toolName: 'shell',
            summary: 'shell (exit 0) cargo nextest run...',
            status: 'completed',
            argumentsJson: '{"command":"$longCmd"}',
            outputText: '2 passed',
            durationMs: 1200,
          ),
        ),
      ];

      await tester.pumpWidget(
        wrapHost(
          l10n,
          SizedBox(
            width: 780,
            child: SingleChildScrollView(
              child: UnifiedThinkingToolDrawer(
                steps: steps,
                totalDurationMs: 1620,
                onCopyCode: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open drawer.
      await tester.tap(find.byType(UnifiedThinkingToolDrawer).first);
      await tester.pumpAndSettle();

      expect(find.textContaining('L120-125'), findsOneWidget);
      expect(find.text('+3'), findsOneWidget);
      expect(find.text('-1'), findsOneWidget);

      // Expand edit step -> colorized ToolDiffViewer renders.
      await tester.tap(find.textContaining('L120-125'));
      await tester.pumpAndSettle();
      expect(find.byType(ToolDiffViewer), findsOneWidget);
      expect(find.text('+newLine1'), findsOneWidget);
      expect(find.text('-oldLine'), findsOneWidget);

      // Expand shell step -> full untruncated command renders.
      await tester.tap(find.textContaining('cargo nextest run'));
      await tester.pumpAndSettle();
      expect(find.text(longCmd), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatFilesTab splits newly created checkpoints into Made by AI and refreshes live',
    (tester) async {
      final gw = FakeEngineGateway(seedConnectedOpenAi: true);
      final h = await ShellHarness.pump(tester, gateway: gw);
      final tid = h.controller.activeThread!.id;

      gw.checkpoints.addAll(<EngineCheckpoint>[
        EngineCheckpoint(
          id: 'cp-created',
          threadId: tid,
          filePath: 'lib/new_widget.dart',
          preHashBlake3: kAbsentFileDigest,
          postHashBlake3: '1122334455667788',
          createdAtMs: 1000,
        ),
        EngineCheckpoint(
          id: 'cp-edited',
          threadId: tid,
          filePath: 'lib/existing.dart',
          preHashBlake3: 'aabbccdd11223344',
          postHashBlake3: '9988776655443322',
          createdAtMs: 2000,
        ),
      ]);

      await tester.pumpWidget(
        wrapHost(
          h.l10n,
          SizedBox(
            width: 328,
            height: 600,
            child: ListenableBuilder(
              listenable: h.controller,
              builder: (_, _) => ChatFilesTab(controller: h.controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to Made by AI: only created checkpoint shows.
      await tester.tap(find.text(h.t(L10nKey.studioFilesMade)).first);
      await tester.pumpAndSettle();
      expect(find.text('lib/new_widget.dart'), findsOneWidget);
      expect(find.text('lib/existing.dart'), findsNothing);

      // Switch to Edited: only edited checkpoint shows.
      await tester.tap(find.text(h.t(L10nKey.studioFilesEdited)));
      await tester.pumpAndSettle();
      expect(find.text('lib/existing.dart'), findsOneWidget);
      expect(find.text('lib/new_widget.dart'), findsNothing);

      // Live ToolExecutionUpdatedEvent with new checkpoint triggers refresh.
      gw.checkpoints.add(
        EngineCheckpoint(
          id: 'cp-live',
          threadId: tid,
          filePath: 'lib/live_created.dart',
          preHashBlake3: kAbsentFileDigest,
          postHashBlake3: 'ffeeddccbbaa9988',
          createdAtMs: 3000,
        ),
      );
      gw.emit(
        ToolExecutionUpdatedEvent(
          threadId: tid,
          runId: 'run-live',
          callId: 'call-1',
          toolName: 'fs_write',
          riskTier: 'tier1_workspace_write',
          status: 'completed',
          summary: 'fs_write lib/live_created.dart',
          outputText: 'ok',
          checkpointId: 'cp-live',
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text(h.t(L10nKey.studioFilesMade)).first);
      await tester.pumpAndSettle();
      expect(find.text('lib/live_created.dart'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test('BistreThemeData.resolve applies custom surface overrides and updates isDark', () {
    const overrides = BistreCustomThemeOverrides(
      bgCanvas: '#101418',
      bgSurface: '#181E24',
      inkPrimary: '#F0F4F8',
      accentWax: '#3B82F6',
      autoContrast: false,
    );
    final resolved = BistreThemeData.resolve(
      isDark: false,
      customTheme: overrides,
    );
    expect(resolved.isDark, isTrue);
    expect(BistreHsv.colorToHex(resolved.bgCanvas), '#101418');
    expect(BistreHsv.colorToHex(resolved.bgSurface), '#181E24');
    expect(BistreHsv.colorToHex(resolved.accentWax), '#3B82F6');

    final roundTrip = BistreCustomThemeOverrides.fromJson(overrides.toJson());
    expect(roundTrip, overrides);
  });

  testWidgets(
    'BistreColorPicker updates hex via pointer drag and keyboard arrows',
    (tester) async {
      final l10n = loadDiskCatalogs();
      final emitted = <String>[];
      await tester.pumpWidget(
        wrapHost(
          l10n,
          SizedBox(
            width: 340,
            child: BistreColorPicker(
              color: BistreThemeData.warmSepia.accentWax,
              contrastAgainst: BistreThemeData.warmSepia.bgCanvas,
              onChanged: emitted.add,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Drag inside SV square.
      final svPad = find.bySemanticsLabel(
        l10n.t(L10nKey.settingsAppearanceColorSv),
      );
      await tester.tapAt(tester.getTopRight(svPad) - const Offset(10, -10));
      await tester.pump();
      expect(emitted, isNotEmpty);

      // Keyboard arrow step on focused hue bar.
      final countBefore = emitted.length;
      final hueBar = find.bySemanticsLabel(
        l10n.t(L10nKey.settingsAppearanceColorHue),
      );
      final focus = tester.widget<FocusableActionDetector>(
        find
            .descendant(
              of: hueBar,
              matching: find.byType(FocusableActionDetector),
            )
            .first,
      );
      expect(focus.shortcuts, isNotEmpty);
      await tester.tapAt(tester.getCenter(hueBar));
      await tester.pump();
      expect(emitted.length, greaterThan(countBefore));
      expect(tester.takeException(), isNull);
    },
  );

  test('fuzzyMatchScore and fuzzyFilter rank prefix and subsequence hits accurately', () {
    expect(fuzzyMatchScore('', 'Anthropic'), 0);
    expect(fuzzyMatchScore('xyz', 'Anthropic'), isNull);
    final ranked = fuzzyFilter<String>(
      const <String>['OpenRouter', 'OpenAI', 'Anthropic', 'DeepSeek'],
      'oai',
      (s) => <String>[s],
    );
    expect(ranked, const <String>['OpenAI']);

    final prefixRanked = fuzzyFilter<String>(
      const <String>['My Anthropic Proxy', 'Anthropic'],
      'anth',
      (s) => <String>[s],
    );
    expect(prefixRanked.first, 'Anthropic');
  });

  testWidgets(
    'VerticalFuzzyPicker filters cleanly across desktop, phone, 200% text, and Arabic RTL',
    (tester) async {
      for (final cfg in <(Size, double, String, TextDirection)>[
        (const Size(1280, 820), 1.0, 'en', TextDirection.ltr),
        (const Size(360, 740), 2.0, 'en', TextDirection.ltr),
        (const Size(360, 740), 2.0, 'ar', TextDirection.rtl),
      ]) {
        tester.view.physicalSize = cfg.$1;
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = cfg.$2;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        final l10n = loadDiskCatalogs()..setLocale(cfg.$3);
        String? picked;
        await tester.pumpWidget(
          wrapHost(
            l10n,
            SizedBox(
              width: cfg.$1.width - 32,
              child: VerticalFuzzyPicker<LabIconEntry>(
                searchFieldKey: const ValueKey<String>('test_fuzzy_search'),
                items: LabIconCatalog.all,
                searchPlaceholder: l10n.t(L10nKey.settingsProvidersSearchIcons),
                labelOf: (e) => e.displayName,
                searchFieldsOf: (e) => <String>[e.displayName, e.slug],
                isSelected: (e) => e.slug == picked,
                onSelected: (e) => picked = e.slug,
              ),
            ),
            textDirection: cfg.$4,
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey<String>('test_fuzzy_search')),
          'anth',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Anthropic'));
        await tester.pumpAndSettle();
        expect(picked, 'anthropic');
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Studio task list icon aligns within 1.5 px of line-1 text center at 100% and 200% text scale',
    (tester) async {
      for (final scale in const <double>[1.0, 2.0]) {
        final gw = FakeEngineGateway(seedConnectedOpenAi: true);
        final h = await ShellHarness.pump(
          tester,
          gateway: gw,
          textScale: scale,
        );
        final tid = h.controller.activeThread!.id;
        gw.threadTodos[tid] = const <EngineThreadTodoItem>[
          EngineThreadTodoItem(
            id: 't1',
            content: 'Verify Studio task icon optical alignment on line one',
            status: 'in_progress',
          ),
        ];
        gw.emit(
          ToolExecutionUpdatedEvent(
            threadId: tid,
            runId: 'run-todo',
            callId: 'todo-1',
            toolName: 'todo_write',
            riskTier: 'tier0_read_only',
            status: 'completed',
            summary: 'todo_write',
            outputText: 'ok',
          ),
        );
        await tester.pumpAndSettle();

        await tester.pumpWidget(
          wrapHost(
            h.l10n,
            SizedBox(
              width: 328,
              height: 640,
              child: RunsDockPanel(controller: h.controller),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final textFinder = find.text(
          'Verify Studio task icon optical alignment on line one',
        );
        expect(textFinder, findsOneWidget);
        final rowFinder = find
            .ancestor(of: textFinder, matching: find.byType(Row))
            .first;
        final iconFinder = find
            .descendant(of: rowFinder, matching: find.byType(BistreIcon))
            .first;

        final iconCenterY = tester.getCenter(iconFinder).dy;
        final textTopY = tester.getTopLeft(textFinder).dy;
        final compactStyle = BistreTypography.bodyCompact(
          BistreThemeData.warmSepia.inkPrimary,
        );
        final line1Height =
            (compactStyle.fontSize! * scale) * (compactStyle.height ?? 1.44);
        final line1CenterY = textTopY + line1Height / 2.0;

        expect(
          (iconCenterY - line1CenterY).abs(),
          lessThanOrEqualTo(1.5),
          reason:
              'scale=$scale iconCenterY=$iconCenterY line1CenterY=$line1CenterY',
        );
        expect(tester.takeException(), isNull);
      }
    },
  );
}
