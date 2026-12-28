import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/design/controls/bistre_switch.dart';
import 'package:bistre_app/design/primitives/user_avatar_thumb.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/assistants/assistant_capability_picker.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/markdown/markdown_container_blocks.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_controls.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/agent/shared_memory_section.dart';
import 'package:bistre_app/features/settings/general/general_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import '../support/recording_stub_gateway.dart';
import '../support/shell_harness.dart' show pumpThemed;

void main() {
  setUpAll(loadBundledFonts);

  testWidgets(
    'AssistantCapabilityPicker paints off state with muted ink and High Contrast rail, never statusErr',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_cap_off');

      final hcTheme = BistreThemeData.resolve(
        isDark: true,
        highContrast: true,
        reducedEffects: true,
      );
      await pumpThemed(
        tester,
        SizedBox(
          width: 480,
          child: AssistantCapabilityPicker(
            controller: ctrl,
            config: const AssistantToolConfig(
              toolPermissions: <String, String>{'read_file': 'off'},
            ),
            onChanged: (_) {},
          ),
        ),
        theme: hcTheme,
        withOverlay: false,
        settle: true,
      );

      final offFinder = find.text('Off');
      expect(offFinder, findsOneWidget);
      final offText = tester.widget<Text>(offFinder);
      expect(offText.style?.color, equals(hcTheme.inkMuted));
      expect(offText.style?.color, isNot(equals(hcTheme.statusErr)));

      final rails = tester.widgetList<ColoredBox>(
        find.descendant(
          of: find.byType(PositionedDirectional),
          matching: find.byType(ColoredBox),
        ),
      );
      final railColors = <Color>[for (final r in rails) r.color];
      expect(railColors, contains(hcTheme.borderControl));
      expect(railColors, isNot(contains(hcTheme.statusErr)));
    },
  );

  testWidgets(
    'Markdown callouts render opaque surface and AAA contrast in High Contrast mode',
    (tester) async {
      final l10n = loadDiskCatalogs();
      for (final isDark in const <bool>[false, true]) {
        final hcTheme = BistreThemeData.resolve(
          isDark: isDark,
          highContrast: true,
          reducedEffects: true,
        );
        for (final kind in const <CalloutKind>[
          CalloutKind.note,
          CalloutKind.tip,
          CalloutKind.important,
          CalloutKind.warning,
          CalloutKind.caution,
        ]) {
          await pumpThemed(
            tester,
            Builder(
              builder: (ctx) => buildMarkdownBlockQuote(
                ctx,
                hcTheme,
                l10n,
                callout: kind,
                blocks: const <DisplayBlock>[],
                baseStyle: TextStyle(color: hcTheme.inkPrimary),
                gap: 8,
                blockBuilder: (_, _, _, _, _, {required gap}) => null,
              ),
            ),
            theme: hcTheme,
            withOverlay: false,
            settle: true,
          );
          final decorated = tester.widgetList<DecoratedBox>(
            find.byType(DecoratedBox),
          );
          final fill = decorated
              .map((b) => b.decoration)
              .whereType<BoxDecoration>()
              .firstWhere((d) => d.color == hcTheme.bgSurface)
              .color!;
          expect(fill.a, equals(1.0));
          final label = tester.widget<Text>(find.byType(Text).first);
          final ratio = BistreAccentOption.contrastRatio(
            label.style!.color!,
            fill,
          );
          expect(ratio, greaterThanOrEqualTo(7.0));
        }
      }
    },
  );

  testWidgets(
    'Tool and Helper output boxes render opaque fills and AAA contrast in High Contrast mode',
    (tester) async {
      for (final isDark in const <bool>[false, true]) {
        final hcTheme = BistreThemeData.resolve(
          isDark: isDark,
          highContrast: true,
          reducedEffects: true,
        );
        await pumpThemed(
          tester,
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SubagentStepRow(
                  row: const EngineSubagentTranscriptIndexRow(
                    step: 1,
                    eventType: 'tool',
                    status: 'done',
                    errorFlag: false,
                    charLen: 18,
                    toolName: 'read_file',
                    targetSummary: 'README.md',
                  ),
                  open: true,
                  entries: const <EngineSubagentTranscriptEntry>[
                    EngineSubagentTranscriptEntry(
                      id: 'e1',
                      step: 1,
                      role: 'tool',
                      status: 'done',
                      content: 'helper output text',
                      createdAtMs: 1,
                      truncated: false,
                      toolName: 'read_file',
                    ),
                  ],
                  onToggle: () {},
                ),
                const ToolDiffViewer(
                  diffText: '@@ -1,1 +1,1 @@\n-old\n+final ok = true;',
                  frameless: true,
                ),
                toolMonoScrollBox(
                  hcTheme,
                  'stdout line',
                  headerLabel: 'Request',
                  frameless: true,
                ),
                toolMonoScrollBox(hcTheme, 'framed stdout', headerLabel: 'Out'),
              ],
            ),
          ),
          theme: hcTheme,
          withOverlay: false,
          settle: true,
        );

        final helperText = find.text('helper output text');
        final helperBox =
            tester
                    .widget<DecoratedBox>(
                      find
                          .ancestor(
                            of: helperText,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect(helperBox.color!.a, equals(1.0));
        expect(
          BistreAccentOption.contrastRatio(
            tester.widget<Text>(helperText).style!.color!,
            helperBox.color!,
          ),
          greaterThanOrEqualTo(7.0),
        );

        final diffBox =
            tester
                    .widget<DecoratedBox>(
                      find
                          .descendant(
                            of: find.byType(ToolDiffViewer),
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect(diffBox.color!.a, equals(1.0));

        final reqHeader = find.text('Request');
        final monoBox =
            tester
                    .widget<DecoratedBox>(
                      find
                          .ancestor(
                            of: reqHeader,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        expect(monoBox.color!.a, equals(1.0));
        expect(
          BistreAccentOption.contrastRatio(
            tester.widget<Text>(reqHeader).style!.color!,
            monoBox.color!,
          ),
          greaterThanOrEqualTo(7.0),
        );
      }
    },
  );

  testWidgets(
    'SharedMemoryList empty state renders one concise line above Add Memory',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_mem_empty');
      final l10n = loadDiskCatalogs();

      await pumpThemed(
        tester,
        SharedMemoryList(
          controller: ctrl,
          entries: const <EngineMemoryEntry>[],
          placeholder: l10n.t(L10nKey.memoryAddPlaceholder),
          emptyMessage: l10n.t(L10nKey.memoryEmpty),
          withDividers: true,
          divideInput: true,
        ),
        withOverlay: false,
        settle: true,
      );

      final emptyState = find.byKey(const Key('memory_empty_state'));
      final texts = tester
          .widgetList<Text>(
            find.descendant(of: emptyState, matching: find.byType(Text)),
          )
          .map((t) => t.data)
          .whereType<String>()
          .toList();
      expect(
        texts,
        equals(<String>[
          l10n.t(L10nKey.memoryEmpty),
          l10n.t(L10nKey.memoryAddAction),
        ]),
      );
    },
  );

  test('Localization catalogs remove SOUL.md, jargon, and em dashes', () {
    const banned = <String>[
      '& SOUL.md',
      'worktree',
      'Payload',
      'Telemetry',
      'Probing endpoint...',
      'Resize subagent drawer',
      '\u2014',
    ];
    for (final loc in const <String>['en', 'ar', 'vi']) {
      final raw = File('../../l10n/catalog/$loc.bistre-l10n.json')
          .readAsStringSync();
      final entries =
          (jsonDecode(raw) as Map<String, Object?>)['entries']!
              as Map<String, Object?>;
      expect(entries.containsKey('memory.empty_hint'), isFalse);
      expect(entries.containsKey('settings.profile.show_avatar'), isTrue);
      for (final entry in entries.entries) {
        final msg =
            (entry.value! as Map<String, Object?>)['message']! as String;
        for (final needle in banned) {
          expect(
            msg.contains(needle),
            isFalse,
            reason: '$loc:${entry.key} contains forbidden "$needle"',
          );
        }
      }
    }
  });

  testWidgets(
    'GeneralSettingsView toggles show_user_avatar and PassageItem hides or shows avatar',
    (tester) async {
      final gw = RecordingStubGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_avatar_toggle');
      await ctrl.refreshSettingsProjection();

      expect(ctrl.uiPrefs.showUserAvatar, isTrue);
      await pumpThemed(
        tester,
        GeneralSettingsView(controller: ctrl),
        withOverlay: false,
        settle: true,
      );

      final toggleLabel = find.text('Show user avatar');
      expect(toggleLabel, findsOneWidget);
      final avatarSwitch = find.descendant(
        of: find.ancestor(
          of: toggleLabel,
          matching: find.byWidgetPredicate(
            (w) => w.key?.toString().contains('show_user_avatar') ?? false,
          ),
        ),
        matching: find.byType(BistreSwitch),
      );
      final targetSwitch = avatarSwitch.evaluate().isNotEmpty
          ? avatarSwitch.first
          : find.byType(BistreSwitch).first;
      await tester.tap(targetSwitch);
      await tester.pumpAndSettle();
      expect(ctrl.uiPrefs.showUserAvatar, isFalse);

      const userNode = EngineNode(
        id: 'u1',
        threadId: 't1',
        role: 'user',
        content: 'Hello',
        createdAtMs: 1700000000000,
      );
      Widget buildPassage(bool showAvatar) => PassageItem(
        node: userNode,
        userName: 'Ada',
        userAvatarPath: '/tmp/avatar.png',
        assistantName: 'Bistre',
        activeProvider: null,
        showTokenMetrics: false,
        prefs: UiDisplayPrefs(showUserAvatar: showAvatar),
        branchInfo: null,
        showBottomDivider: false,
        reduceMotionOverride: true,
        onOpenAttachment: (_) {},
        onCopy: () {},
        onCopyCode: (_) {},
        onSaveCode: (_, _) async {},
        onReply: () {},
        onQuoteThinking: (_) {},
        onToggleContextPin: () {},
        onEditResend: (_) async => true,
        onRegenerate: () {},
        onDelete: () {},
        onBranchDelta: (_) {},
      );

      await pumpThemed(
        tester,
        buildPassage(true),
        withOverlay: false,
        settle: true,
      );
      expect(find.byType(UserAvatarThumb), findsOneWidget);

      await pumpThemed(
        tester,
        buildPassage(false),
        withOverlay: false,
        settle: true,
      );
      expect(find.byType(UserAvatarThumb), findsNothing);
    },
  );
}
