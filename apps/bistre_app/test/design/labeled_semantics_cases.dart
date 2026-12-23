import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/layout/vertical_fuzzy_picker.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/provider_quick_setup_parts.dart';
import 'package:bistre_app/features/chat/markdown/markdown_cards.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<void> withSemantics(
  WidgetTester tester,
  Future<void> Function() body,
) async {
  final handle = tester.ensureSemantics();
  try {
    await body();
  } finally {
    handle.dispose();
  }
}

List<String> labelsOf(WidgetTester tester, Finder finder) {
  final out = <String>[];
  void visit(SemanticsNode n) {
    if (n.label.isNotEmpty) out.add(n.label);
    n.visitChildren((c) {
      visit(c);
      return true;
    });
  }

  visit(tester.getSemantics(finder));
  return out;
}

void registerLabeledSemanticsTests() {
  testWidgets(
    'BistreInteractive and PressableArea exclude child semantics by default when labeled and honor excludeSemantics: false',
    (tester) async {
      await withSemantics(tester, () async {
        await pumpFresh(
          tester,
          Column(
            children: [
              BistreInteractive(
                key: const Key('bi_labeled'),
                semanticsLabel: 'Primary action',
                onTap: () {},
                builder: (_, _, _) => const Text('Primary action'),
              ),
              BistreInteractive(
                key: const Key('bi_unlabeled'),
                onTap: () {},
                builder: (_, _, _) => const Text('Unlabeled child'),
              ),
              BistreInteractive(
                key: const Key('bi_opt_out'),
                semanticsLabel: 'Outer label',
                excludeSemantics: false,
                onTap: () {},
                builder: (_, _, _) => const Text('Inner detail'),
              ),
              PressableArea(
                key: const Key('pa_labeled'),
                label: 'Disclosure header',
                onPressed: () {},
                child: const Text('Disclosure header'),
              ),
              PressableArea(
                key: const Key('pa_opt_out'),
                label: 'Header outer',
                excludeSemantics: false,
                onPressed: () {},
                child: const Text('Header inner'),
              ),
            ],
          ),
        );

        expect(labelsOf(tester, find.byKey(const Key('bi_labeled'))), [
          'Primary action',
        ]);
        expect(labelsOf(tester, find.byKey(const Key('bi_unlabeled'))), [
          'Unlabeled child',
        ]);
        final biOptOut = labelsOf(
          tester,
          find.byKey(const Key('bi_opt_out')),
        ).join(' ');
        expect(biOptOut, contains('Outer label'));
        expect(biOptOut, contains('Inner detail'));

        expect(labelsOf(tester, find.byKey(const Key('pa_labeled'))), [
          'Disclosure header',
        ]);
        final paOptOut = labelsOf(
          tester,
          find.byKey(const Key('pa_opt_out')),
        ).join(' ');
        expect(paOptOut, contains('Header outer'));
        expect(paOptOut, contains('Header inner'));
      });
    },
  );

  testWidgets(
    'Labeled rows in cards, boot page, setup footer, voice pill, fuzzy picker, and search hit emit single non-duplicated labels',
    (tester) async {
      await withSemantics(tester, () async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Design Notes');
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('memory');
        await tester.runAsync(ctrl.pauseDictation);

        final hit = EngineSearchHit(
          nodeId: 'n1',
          threadId: thread.id,
          threadTitle: 'Design Notes',
          role: 'assistant',
          snippet: 'Accessible focus rings',
          createdAtMs: DateTime(2026, 6, 15, 10, 30).millisecondsSinceEpoch,
        );

        final l10n = await pumpFresh(
          tester,
          SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const MdDetailsCard(
                  summary: 'More details',
                  child: Text('Body text'),
                ),
                Builder(
                  builder: (ctx) => buildQuickSetupFooterLink(
                    BistreTheme.of(ctx),
                    const Key('setup_link'),
                    'Manual setup',
                    () {},
                  ),
                ),
                FloatingVoicePill(controller: ctrl),
                GlobalSearchHitCard(
                  controller: ctrl,
                  hit: hit,
                  isSelected: false,
                  use24Hour: true,
                  onHoverEnter: () {},
                  onTap: () {},
                ),
                VerticalFuzzyPicker<String>(
                  items: const ['Alpha'],
                  isSelected: (_) => false,
                  labelOf: (s) => s,
                  searchFieldsOf: (s) => [s],
                  subtitleOf: (_) => 'Secondary hint',
                  onSelected: (_) {},
                  searchPlaceholder: 'Filter',
                ),
              ],
            ),
          ),
          size: const Size(720, 900),
        );

        expect(
          labelsOf(
            tester,
            find.descendant(
              of: find.byType(MdDetailsCard),
              matching: find.byType(BistreInteractive),
            ),
          ),
          ['More details'],
        );
        expect(labelsOf(tester, find.byKey(const Key('setup_link'))), [
          'Manual setup',
        ]);

        final resumeLabel = l10n.t(L10nKey.voicePillResumeMic);
        expect(
          labelsOf(
            tester,
            find.ancestor(
              of: find.text(resumeLabel),
              matching: find.byType(BistreInteractive),
            ),
          ),
          [resumeLabel],
        );

        final searchLabels = labelsOf(
          tester,
          find.descendant(
            of: find.byType(GlobalSearchHitCard),
            matching: find.byType(BistreInteractive),
          ),
        );
        expect(searchLabels, hasLength(1));
        expect(searchLabels.single, contains('Design Notes'));
        expect(searchLabels.single, contains('Accessible focus rings'));

        expect(
          labelsOf(
            tester,
            find.descendant(
              of: find.byType(VerticalFuzzyPicker<String>),
              matching: find.byType(PressableArea),
            ),
          ),
          ['Alpha, Secondary hint'],
        );

        await pumpFresh(
          tester,
          BootFailedPage(
            diagnosticKey: 'diag.storage.migration_failed',
            onRetry: () {},
          ),
        );
        final supportText = l10n.t(L10nKey.bootSupportLink);
        expect(
          labelsOf(
            tester,
            find.ancestor(
              of: find.text(supportText),
              matching: find.byType(BistreInteractive),
            ),
          ),
          [supportText],
        );
      });
    },
  );

  testWidgets(
    'SubagentLiveDrawer and TurnRewindOverlay rows emit single labels with file count metadata',
    (tester) async {
      await withSemantics(tester, () async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final thread = gw.seedThread(title: 'Work');
        final u1 = gw.seedNode(
          threadId: thread.id,
          role: 'user',
          content: 'Refactor parser',
        );
        final a1 = gw.seedNode(
          threadId: thread.id,
          parentId: u1.id,
          role: 'assistant',
          content: 'Updated parser',
        );
        final run = EngineAgentRun(
          id: 'sub-1',
          threadId: thread.id,
          rootNodeId: u1.id,
          parentRunId: 'run-1',
          subRunId: 'sub-1',
          mode: 'worker',
          status: 'completed',
          stepIndex: 1,
          maxSteps: 10,
          unattendedPolicy: 'ask',
          lastHeartbeatMs: 2000,
          costMicros: 1000,
          spawnDepth: 1,
          createdAtMs: 1000,
          updatedAtMs: 2000,
        );
        gw
          ..on<List<EngineAgentRun>>('listAgentRuns', (_) => [run])
          ..on<List<EngineCheckpoint>>(
            'listCheckpoints',
            (_) => [
              EngineCheckpoint(
                id: 'cp-1',
                threadId: thread.id,
                filePath: 'lib/parser.dart',
                preHashBlake3: 'aaa',
                postHashBlake3: 'bbb',
                createdAtMs: 1500,
                nodeId: a1.id,
              ),
            ],
          )
          ..on<EngineSubagentTranscriptSlice>(
            'listSubagentTranscript',
            (_) => const EngineSubagentTranscriptSlice(
              subRunId: 'sub-1',
              mode: 'index',
              totalEntries: 1,
              indexRows: [
                EngineSubagentTranscriptIndexRow(
                  step: 1,
                  eventType: 'tool_call',
                  toolName: 'read_file',
                  status: 'ok',
                  charLen: 120,
                  errorFlag: false,
                ),
              ],
            ),
          )
          ..on<EngineRewindPreview>(
            'previewRewind',
            (_) => const EngineRewindPreview(),
          );
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('memory');
        await ctrl.selectThread(thread.id);

        final l10n = await pumpFresh(
          tester,
          SubagentLiveDrawer(controller: ctrl, run: run, onClose: () {}),
          size: const Size(640, 760),
        );
        await pumpFrames(tester, 4);
        final stepLabels = labelsOf(
          tester,
          find
              .descendant(
                of: find.byType(SubagentLiveDrawer),
                matching: find.byType(PressableArea),
              )
              .first,
        );
        expect(stepLabels, hasLength(1));
        expect(stepLabels.single, contains('read_file'));

        await pumpFresh(
          tester,
          TurnRewindOverlay(controller: ctrl, onClose: () {}),
          size: const Size(760, 620),
        );
        await pumpFrames(tester, 4);
        final turnLabels = labelsOf(
          tester,
          find.ancestor(
            of: find.text('Refactor parser'),
            matching: find.byType(BistreInteractive),
          ),
        );
        expect(turnLabels, hasLength(1));
        expect(turnLabels.single, contains('Refactor parser'));
        expect(
          turnLabels.single,
          contains(l10n.t(L10nKey.rewindFilesCount, {'count': '1'})),
        );
      });
    },
  );
}
