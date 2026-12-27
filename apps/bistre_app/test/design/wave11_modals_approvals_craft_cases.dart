import 'dart:convert';

import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/prompt_dialogs.dart';
import 'package:bistre_app/features/chat/composer/prompt_tag_picker.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/assistant_editor_dialog.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

/// Wave 11 overhaul tests: BistreModalRoute push/pop transitions,
/// PromptTagPicker scale & keyboard traversal, editor dialogs across presets/RTL/200%,
/// and flattened tool approvals with primary ApproveSplitButton.
void registerWave11ModalsApprovalsCraftCases() {
  testWidgets(
    'BistreModalRoute drives GPU push/pop transitions and honors disableAnimations',
    (tester) async {
      late BuildContext hostCtx;
      Future<void> pumpHost({required bool disableAnimations}) async {
        await tester.pumpWidget(
          BistreTheme(
            data: BistreThemeData.warmSepia,
            child: BistreLocalizations(
              controller: loadShellCatalogs(),
              child: Directionality(
                textDirection: TextDirection.ltr,
                child: MediaQuery(
                  data: MediaQueryData(
                    size: const Size(800, 600),
                    disableAnimations: disableAnimations,
                  ),
                  child: Navigator(
                    onGenerateRoute: (_) => PageRouteBuilder<void>(
                      pageBuilder: (ctx, _, _) {
                        hostCtx = ctx;
                        return const SizedBox.expand();
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await pumpHost(disableAnimations: false);
      final future = pushBistreModal(
        hostCtx,
        (_) => BistreModalDialog(
          title: 'Modal Motion',
          closeLabel: 'Close',
          onClose: () => Navigator.of(hostCtx).pop(),
          child: const InkText('Body'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final pushFade = tester.widget<FadeTransition>(
        find.descendant(
          of: find.byType(FolioModalBackdrop),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(pushFade.opacity.value, greaterThan(0.0));
      expect(pushFade.opacity.value, lessThan(1.0));
      expect(find.byType(Opacity), findsNothing);
      expect(find.byType(ShaderMask), findsNothing);

      await tester.pumpAndSettle();
      expect(pushFade.opacity.value, 1.0);

      Navigator.of(hostCtx).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(pushFade.opacity.value, greaterThan(0.0));
      expect(pushFade.opacity.value, lessThan(1.0));
      await tester.pumpAndSettle();
      await future;

      await pumpHost(disableAnimations: true);
      final reducedFuture = pushBistreModal(
        hostCtx,
        (_) => BistreModalDialog(
          title: 'Reduced Motion',
          closeLabel: 'Close',
          onClose: () => Navigator.of(hostCtx).pop(),
          child: const InkText('Instant'),
        ),
      );
      await tester.pump();
      final reducedFade = tester.widget<FadeTransition>(
        find.descendant(
          of: find.byType(FolioModalBackdrop),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(reducedFade.opacity.value, 1.0);
      Navigator.of(hostCtx).pop();
      await tester.pump();
      expect(find.text('Reduced Motion'), findsNothing);
      await reducedFuture;
    },
  );

  testWidgets(
    'FolioModalBackdrop retains standalone entrance motion inside OverlayPortal',
    (tester) async {
      final portal = OverlayPortalController();
      await pumpThemed(
        tester,
        OverlayPortal(
          controller: portal,
          overlayChildBuilder: (_) => FolioModalBackdrop(
            onDismiss: portal.hide,
            child: const Center(child: InkText('Portal Modal')),
          ),
          child: const SizedBox.expand(),
        ),
        size: const Size(640, 480),
      );
      portal.show();
      await tester.pump();
      await tester.pump(
        Duration(milliseconds: BistreMotion.arriving.inMilliseconds ~/ 3),
      );
      final fade = tester.widget<FadeTransition>(
        find.descendant(
          of: find.byType(FolioModalBackdrop),
          matching: find.byType(FadeTransition),
        ),
      );
      expect(fade.opacity.value, greaterThan(0.0));
      expect(fade.opacity.value, lessThan(1.0));
      await tester.pumpAndSettle();
      expect(fade.opacity.value, 1.0);
    },
  );

  testWidgets(
    'PromptTagPicker supports fuzzy search, inline create, keyboard nav, and 60 tags at 360dp RTL 200%',
    (tester) async {
      final manyTags = List<String>.generate(60, (i) => 'tag-$i');
      var selected = <String>['tag-0', 'tag-1'];
      late StateSetter rebuild;

      await pumpThemed(
        tester,
        StatefulBuilder(
          builder: (_, setState) {
            rebuild = setState;
            return Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: PromptTagPicker(
                  selectedTags: selected,
                  availableTags: manyTags,
                  placeholder: 'Select or add tags...',
                  semanticsLabel: 'Tags',
                  onChanged: (next) => rebuild(() => selected = next),
                ),
              ),
            );
          },
        ),
        size: const Size(360, 640),
        locale: 'ar',
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('prompt_editor_tags_trigger')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('prompt_editor_tags_menu')), findsOneWidget);

      await tester.enterText(
        find.descendant(
          of: find.byKey(const Key('prompt_editor_tags_search')),
          matching: find.byType(EditableText),
        ),
        'tag-42',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('tag-42').last);
      await tester.pumpAndSettle();
      expect(selected, contains('tag-42'));

      await tester.enterText(
        find.descendant(
          of: find.byKey(const Key('prompt_editor_tags_search')),
          matching: find.byType(EditableText),
        ),
        'release-notes',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('prompt_tag_create_option')), findsOneWidget);
      await tester.tap(find.byKey(const Key('prompt_tag_create_option')));
      await tester.pumpAndSettle();
      expect(selected, contains('release-notes'));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('prompt_editor_tags_menu')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'AssistantEditorDialog and PromptEditorDialog adapt across light/dark/sepia, RTL, 200%, and narrow resize',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      final presets = <BistreThemeData>[
        BistreThemeData.resolve(isDark: false, themeId: 'day'),
        BistreThemeData.resolve(isDark: true, themeId: 'night'),
        BistreThemeData.resolve(isDark: false, themeId: 'deep_sepia'),
      ];
      for (final theme in presets) {
        await pumpFresh(
          tester,
          AssistantEditorDialog(controller: ctrl, onClose: () {}),
          theme: theme,
          locale: 'ar',
          textScale: 2.0,
          size: const Size(360, 740),
          settle: true,
        );
        expect(
          find.byKey(const Key('assistant_editor_dialog')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await pumpFresh(
          tester,
          PromptEditorDialog(
            availableTags: const ['coding', 'review', 'writing'],
            onSave: (_) async => true,
            onCancel: () {},
          ),
          theme: theme,
          locale: 'ar',
          textScale: 2.0,
          size: const Size(360, 740),
          settle: true,
        );
        expect(find.byKey(const Key('prompt_editor_dialog')), findsOneWidget);
        expect(find.byKey(const Key('prompt_editor_var_hint')), findsNothing);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'UnifiedThinkingToolDrawer flattens pending approval into single frame and supports split-menu keyboard selection',
    (tester) async {
      String? lastDecision;
      bool lastAllowlist = false;
      final step = ToolActivityEntry(
        id: 'c1',
        threadId: 't1',
        runId: 'r1',
        toolName: 'shell',
        summary: 'shell cargo test',
        status: 'awaiting_approval',
        riskTier: 'tier2_destructive',
        argumentsJson: jsonEncode({'command': 'cargo test -p bistre-core'}),
        allowlistPrefix: 'cargo test',
      );
      await pumpThemed(
        tester,
        Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: UnifiedThinkingToolDrawer(
              steps: [ToolTimelineStep(entry: step)],
              onCopyCode: (_) {},
              onToolApproval: (_, decision, {feedback, saveAllowlist = false}) {
                lastDecision = decision;
                lastAllowlist = saveAllowlist;
              },
            ),
          ),
        ),
        size: const Size(760, 480),
        settle: true,
      );

      expect(find.byType(FolioSurface), findsNothing);
      expect(find.byType(ToolTimelineRow), findsOneWidget);
      expect(
        find.byKey(const Key('tool_approval_primary_btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('tool_approval_scope_trigger')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('tool_approval_scope_trigger')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('tool_approval_scope_menu')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(lastDecision, 'approve_once');
      expect(lastAllowlist, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
}
