import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/prompt_dialogs.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/assistant_editor_dialog.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  return (math.max(l1, l2) + 0.05) / (math.min(l1, l2) + 0.05);
}

void registerWave6DialogsOverlaysCraftCases() {
  testWidgets(
    'AssistantEditorDialog harmonizes selectors and collapses sampling until toggled',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      await pumpFresh(
        tester,
        AssistantEditorDialog(controller: ctrl, onClose: () {}),
        size: const Size(900, 760),
        settle: true,
      );

      final providerH = tester
          .getSize(find.byKey(const Key('assistant_editor_provider_dropdown')))
          .height;
      final modelH = tester
          .getSize(find.byKey(const Key('assistant_editor_model_input')))
          .height;
      expect((providerH - modelH).abs(), lessThanOrEqualTo(1.5));
      expect(
        find.byKey(const Key('assistant_editor_temp_input')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('assistant_editor_sampling_summary')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const Key('assistant_editor_sampling_toggle')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_editor_temp_input')),
        findsOneWidget,
      );

      await tester.enterText(
        find.descendant(
          of: find.byKey(const Key('assistant_editor_temp_input')),
          matching: find.byType(EditableText),
        ),
        '0.7',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('assistant_editor_sampling_summary')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'PromptEditorDialog shows insert-variable action, live chips, and WCAG AA disabled buttons across presets',
    (tester) async {
      await pumpFresh(
        tester,
        PromptEditorDialog(onSave: (_) async => true, onCancel: () {}),
        size: const Size(900, 720),
        settle: true,
      );

      expect(find.byKey(const Key('prompt_editor_var_hint')), findsNothing);
      expect(
        find.byKey(const Key('prompt_editor_insert_var_btn')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('prompt_editor_var_chips')), findsNothing);
      await tester.enterText(
        find.descendant(
          of: find.byKey(const Key('prompt_editor_body_input')),
          matching: find.byType(EditableText),
        ),
        'Audit {{file}} for {{focus}} and re-check {{file}}.',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('prompt_editor_var_chips')), findsOneWidget);
      expect(find.text('{{file}}'), findsOneWidget);
      expect(find.text('{{focus}}'), findsOneWidget);

      for (final presetId in const [
        'day',
        'deep_sepia',
        'night',
        'pure_black',
      ]) {
        final isDark = presetId == 'night' || presetId == 'pure_black';
        for (final hc in const [false, true]) {
          final theme = BistreThemeData.resolve(
            isDark: isDark,
            themeId: presetId,
            highContrast: hc,
          );
          await pumpFresh(
            tester,
            const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                EngravedButton(label: 'Save', primary: true, onPressed: null),
                EngravedButton(label: 'Restore', onPressed: null),
              ],
            ),
            theme: theme,
            settle: true,
          );
          for (final label in const ['Save', 'Restore']) {
            final btn = find.widgetWithText(EngravedButton, label);
            final deco =
                tester
                        .widget<EaseDecoration>(
                          find.descendant(
                            of: btn,
                            matching: find.byType(EaseDecoration),
                          ),
                        )
                        .decoration
                    as BoxDecoration;
            final txt = tester.widget<Text>(
              find.descendant(of: btn, matching: find.byType(Text)),
            );
            expect(
              _contrastRatio(txt.style!.color!, deco.color!),
              greaterThanOrEqualTo(4.5),
              reason: '$label disabled contrast failed on $presetId hc=$hc',
            );
          }
        }
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Side question keeps title larger than prose and PinnedRepliesModal renders crafted empty state',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.session.chatState
        ..sideQuestion = 'Why keep WAL synchronous = FULL?'
        ..sideAnswer = 'FULL prevents silent frame loss on abrupt power loss.';
      final l10n = loadShellCatalogs();

      await pumpFresh(
        tester,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ComposerAsides(controller: ctrl),
            SizedBox(
              height: 320,
              child: PinnedRepliesModal(controller: ctrl, onClose: () {}),
            ),
          ],
        ),
        size: const Size(800, 760),
        settle: true,
      );

      final titleStyle = tester
          .widget<Text>(find.text(l10n.t(L10nKey.composerSideTitle)))
          .style!;
      final questionStyle = tester
          .widget<Text>(find.text('Why keep WAL synchronous = FULL?'))
          .style!;
      expect(titleStyle.fontSize, greaterThan(questionStyle.fontSize!));
      expect(
        find.byKey(const Key('pinned_replies_empty_state')),
        findsOneWidget,
      );
      expect(find.text(l10n.t(L10nKey.chatPinnedEmptyHint)), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'TurnRewindOverlay unifies selected turn count with empty preview and renders empty state',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineCheckpoint>>(
          'listCheckpoints',
          (_) => const <EngineCheckpoint>[
            EngineCheckpoint(
              id: 'cp-1',
              threadId: 'thread-1',
              filePath: 'src/wal.rs',
              preHashBlake3: 'aaa',
              postHashBlake3: 'bbb',
              createdAtMs: 1000,
              preImageBytes: 128,
              nodeId: 'n-2',
            ),
          ],
        )
        ..on<EngineRewindPreview>(
          'previewRewind',
          (_) => const EngineRewindPreview(),
        );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      final l10n = loadShellCatalogs();

      await pumpFresh(
        tester,
        TurnRewindOverlay(controller: ctrl, onClose: () {}),
        size: const Size(1024, 720),
        settle: true,
      );

      expect(
        find.byKey(const ValueKey('rewind_empty_preview_state')),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.rewindNoFileChangesHint)),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.rewindFilesCount, {'count': '1'})),
        findsNothing,
      );
      final codeOnlyBtn = tester.widget<EngravedButton>(
        find.byKey(const ValueKey('rewind_action_code_only')),
      );
      expect(codeOnlyBtn.onPressed, isNull);
      expect(tester.takeException(), isNull);
    },
  );
}
