import 'dart:convert' show jsonEncode;
import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/timeline/committed_tool_steps.dart';
import 'package:bistre_app/features/chat/timeline/disclosure_activity_rows.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/settings/agent/memory_skills_settings_view.dart';
import 'package:bistre_app/features/settings/agent/shared_memory_section.dart';
import 'package:bistre_app/features/settings/agent/shared_schedule_section.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart';
import 'package:bistre_app/features/settings/shell/storage_reset_ledger.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

final DateTime _kNow = DateTime(2026, 12, 28, 10);

List<EngineMemoryEntry> _memories() => <EngineMemoryEntry>[
  EngineMemoryEntry(
    id: 'm1',
    scope: 'global',
    scopeId: 'default',
    key: 'pref_1',
    content: 'Keep prose full width at rest across the entire desktop memory ledger row without reserving hidden action gaps #design',
    pinned: true,
    updatedAtMs: _kNow.millisecondsSinceEpoch,
  ),
  EngineMemoryEntry(
    id: 'm2',
    scope: 'workspace',
    scopeId: 'bistre',
    key: 'pref_2',
    content: 'Use shared alignment helpers #layout',
    updatedAtMs: _kNow.millisecondsSinceEpoch - 3600000,
  ),
];

List<EngineCronJob> _cronJobs() => const <EngineCronJob>[
  EngineCronJob(
    id: 'c1',
    name: 'Daily Digest',
    scheduleExpr: '0 9 * * *',
    prompt: 'Summarize workspace updates',
  ),
];

void main() {
  testWidgets(
    'Desktop MemoryLedgerRow reserves 0 dp for hidden actions at rest and reveals actions on hover',
    (tester) async {
      final entry = _memories().first;
      final editCtrl = TextEditingController();
      final editFocus = FocusNode();
      addTearDown(() {
        editCtrl.dispose();
        editFocus.dispose();
      });

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 480,
            child: MemoryLedgerRow(
              key: const Key('mem_row_under_test'),
              entry: entry,
              rowPadding: const EdgeInsetsDirectional.symmetric(
                horizontal: 8,
                vertical: 10,
              ),
              isEditing: false,
              editController: editCtrl,
              editFocus: editFocus,
              placeholder: 'Edit',
              timestampLabel: '2m ago',
              onBeginEdit: () {},
              onCommitEdit: () async {},
              onCancelEdit: () {},
              onTogglePin: () async {},
              onDelete: () async {},
              onSelect: () {},
            ),
          ),
        ),
        size: const Size(1280, 720),
        settle: true,
      );

      final rowRect = tester.getRect(
        find.byKey(const Key('mem_row_under_test')),
      );
      final proseRect = tester.getRect(
        find.byKey(const ValueKey<String>('memory_select_m1')),
      );
      final hiddenActionsRect = tester.getRect(
        find.byType(RestAccessibleActions),
      );
      expect(hiddenActionsRect.width, closeTo(0.0, 0.1));
      expect(rowRect.right - proseRect.right, lessThanOrEqualTo(12.0));

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: rowRect.center);
      await tester.pumpAndSettle();

      final visibleActionsRect = tester.getRect(
        find.byType(RestAccessibleActions),
      );
      expect(visibleActionsRect.width, greaterThan(80.0));
      expect(
        find.byKey(const ValueKey<String>('memory_edit_m1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('memory_pin_m1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('memory_delete_m1')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Shortcuts, Memory, and Schedules filter dropdowns share bordered triggers and uniform width',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('filters');

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: Column(
            children: [
              ShortcutsSettingsView(controller: ctrl),
              SharedMemoryList(
                controller: ctrl,
                entries: _memories(),
                placeholder: 'Add memory',
                emptyMessage: 'Empty',
              ),
              SharedScheduleList(controller: ctrl, jobs: _cronJobs()),
            ],
          ),
        ),
        size: const Size(1280, 900),
        settle: true,
      );

      const shortcutsKey = ValueKey<String>(
        'shortcuts_settings_section_filter',
      );
      const memoryKey = Key('memory_filter_dropdown');
      const scheduleKey = Key('schedule_filter_dropdown');

      final shortcutsDd = tester.widget<BistreDropdown<Object?>>(
        find.byKey(shortcutsKey),
      );
      final memoryDd = tester.widget<BistreDropdown<String>>(
        find.byKey(memoryKey),
      );
      final scheduleDd = tester.widget<BistreDropdown<ScheduleLedgerFilter>>(
        find.byKey(scheduleKey),
      );
      expect(shortcutsDd.quiet, isFalse);
      expect(memoryDd.quiet, isFalse);
      expect(scheduleDd.quiet, isFalse);
      expect(shortcutsDd.searchable, isTrue);
      expect(memoryDd.searchable, isTrue);
      expect(scheduleDd.searchable, isTrue);

      final sRect = tester.getRect(find.byKey(shortcutsKey));
      final mRect = tester.getRect(find.byKey(memoryKey));
      final cRect = tester.getRect(find.byKey(scheduleKey));
      expect(sRect.width, closeTo(kSettingsTrailingDropdownWidth, 0.5));
      expect(mRect.width, closeTo(sRect.width, 0.5));
      expect(cRect.width, closeTo(sRect.width, 0.5));
    },
  );

  testWidgets(
    'WebSearchSettingsCard and StorageResetLedger align trailing controls to one column width',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.seedThread(title: 'Storage thread', updatedAtMs: 1000);
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('trailing');

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SizedBox(
            width: 720,
            child: Column(
              children: [
                WebSearchSettingsCard(controller: ctrl),
                StorageResetLedger(controller: ctrl),
              ],
            ),
          ),
        ),
        size: const Size(1280, 900),
        settle: true,
      );

      final wsRect = tester.getRect(
        find.byKey(const ValueKey<String>('web_search_provider_dropdown')),
      );
      final clearRect = tester.getRect(
        find.byKey(const Key('storage_delete_all_chats_btn')),
      );
      final resetRect = tester.getRect(
        find.byKey(const Key('storage_reset_settings_btn')),
      );
      final eraseRect = tester.getRect(
        find.byKey(const Key('storage_erase_all_btn')),
      );

      expect(wsRect.width, closeTo(kSettingsTrailingDropdownWidth, 0.5));
      expect(clearRect.width, closeTo(kSettingsTrailingDropdownWidth, 0.5));
      expect(resetRect.width, closeTo(clearRect.width, 0.5));
      expect(eraseRect.width, closeTo(clearRect.width, 0.5));
      expect(resetRect.left, closeTo(clearRect.left, 0.5));
      expect(eraseRect.left, closeTo(clearRect.left, 0.5));
      expect(resetRect.right, closeTo(clearRect.right, 0.5));
      expect(eraseRect.right, closeTo(clearRect.right, 0.5));
    },
  );

  testWidgets(
    'CollapsibleThoughtRow places VSyncDisclosureChevron on trailing edge matching GroupedActionRow in LTR and RTL',
    (tester) async {
      for (final dir in const <TextDirection>[
        TextDirection.ltr,
        TextDirection.rtl,
      ]) {
        await pumpFresh(
          tester,
          Directionality(
            textDirection: dir,
            child: SizedBox(
              width: 560,
              child: Column(
                children: [
                  CollapsibleThoughtRow(
                    key: const Key('thought_row'),
                    text: 'Inspecting alignment primitives.',
                    durationMs: 2400,
                    renderMath: false,
                    foldCodeBlocks: false,
                    onCopyCode: (_) {},
                  ),
                  const GroupedActionRow(
                    key: Key('grouped_row'),
                    icon: BistreUiIcon.document,
                    label: 'Read 2 files',
                    entries: <ToolActivityEntry>[],
                  ),
                ],
              ),
            ),
          ),
          size: const Size(1280, 720),
          settle: true,
        );

        final thoughtChevron = tester.getRect(
          find.descendant(
            of: find.byKey(const Key('thought_row')),
            matching: find.byType(VSyncDisclosureChevron),
          ),
        );
        final groupedChevron = tester.getRect(
          find.descendant(
            of: find.byKey(const Key('grouped_row')),
            matching: find.byType(VSyncDisclosureChevron),
          ),
        );
        final thoughtRowRect = tester.getRect(
          find.byKey(const Key('thought_row')),
        );
        expect(
          (thoughtChevron.center.dx - groupedChevron.center.dx).abs(),
          lessThanOrEqualTo(1.0),
        );
        if (dir == TextDirection.ltr) {
          expect(
            thoughtChevron.center.dx,
            greaterThan(thoughtRowRect.center.dx),
          );
        } else {
          expect(thoughtChevron.center.dx, lessThan(thoughtRowRect.center.dx));
        }
      }
    },
  );

  testWidgets(
    'AskUserCard renders vertical list for <= 6 options and searchable dropdown for > 6 options',
    (tester) async {
      String? picked;
      final sixOptions = List<String>.generate(6, (i) => 'Choice ${i + 1}');
      final eightOptions = List<String>.generate(8, (i) => 'Option ${i + 1}');

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SizedBox(
            width: 520,
            child: Column(
              children: [
                AskUserCard(
                  key: const Key('ask_six'),
                  question: (question: 'Pick one:', options: sixOptions),
                  onAnswer: (v) => picked = v,
                ),
                AskUserCard(
                  key: const Key('ask_eight'),
                  question: (question: 'Pick many:', options: eightOptions),
                  onAnswer: (v) => picked = v,
                ),
              ],
            ),
          ),
        ),
        size: const Size(1280, 900),
        settle: true,
      );

      expect(
        find.descendant(
          of: find.byKey(const Key('ask_six')),
          matching: find.byType(Wrap),
        ),
        findsNothing,
      );
      var prevTop = -1.0;
      for (final label in sixOptions) {
        final rect = tester.getRect(find.text(label));
        expect(rect.top, greaterThan(prevTop));
        prevTop = rect.top;
      }

      expect(
        find.descendant(
          of: find.byKey(const Key('ask_eight')),
          matching: find.byKey(
            const ValueKey<String>('ask_user_options_dropdown'),
          ),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Choice 2'));
      expect(picked, 'Choice 2');
    },
  );

  testWidgets(
    'User contextChips, queued steering attachments, and todo proofLinks stack vertically for 20+ items',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Vertical chat', updatedAtMs: 2000);
      final steeringAttsJson = jsonEncode(<Map<String, Object?>>[
        for (var i = 0; i < 20; i++)
          <String, Object?>{
            'name': 'attachment_$i.txt',
            'mime_type': 'text/plain',
            'size_bytes': 128,
            'blob_rel_path': 'blobs/a$i.txt',
          },
      ]);
      gw.on<List<EngineSteeringMessage>>(
        'listPendingSteering',
        (_) => <EngineSteeringMessage>[
          EngineSteeringMessage(
            id: 'steer_1',
            threadId: thread.id,
            content: 'Check files',
            attachmentsJson: steeringAttsJson,
            status: 'pending',
            lane: 'steer',
            createdAtMs: _kNow.millisecondsSinceEpoch,
          ),
        ],
      );
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('vertical_chat');

      final chips = List<EngineContextChip>.generate(
        20,
        (i) => EngineContextChip(
          kind: 'file',
          target: 'lib/file_$i.dart',
          label: 'lib/file_$i.dart',
        ),
      );
      final proofs = List<EngineTodoProofLink>.generate(
        20,
        (i) => EngineTodoProofLink(
          kind: 'test',
          target: 'proof_$i.dart',
          label: 'proof_$i.dart',
        ),
      );
      final userNode = EngineNode(
        id: 'u1',
        threadId: thread.id,
        role: 'user',
        content: 'Inspect all context files',
        createdAtMs: _kNow.millisecondsSinceEpoch,
        contextChips: chips,
      );
      final todos = <EngineTodoItemRecord>[
        EngineTodoItemRecord(
          id: 'td1',
          threadId: thread.id,
          title: 'Verify proofs',
          status: 'in_progress',
          proofLinks: proofs,
        ),
      ];

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SizedBox(
            width: 640,
            child: Column(
              children: [
                PassageItem(
                  node: userNode,
                  contextChips: chips,
                  onOpenAttachment: (_) {},
                  assistantName: 'Assistant',
                  activeProvider: null,
                  showTokenMetrics: false,
                  branchInfo: null,
                  showBottomDivider: false,
                  reduceMotionOverride: true,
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
                ),
                Builder(
                  builder: (ctx) =>
                      buildComposerSteeringBanner(ctx, ctrl, (_) {}),
                ),
                SharedTodoLedgerBar(todos: todos, reduceMotionOverride: true),
              ],
            ),
          ),
        ),
        size: const Size(1280, 2200),
        settle: true,
      );

      await tester.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
      await tester.pumpAndSettle();

      final chipList = find.byKey(
        const ValueKey<String>('passage_context_chips_list'),
      );
      final steerList = find.byKey(
        const ValueKey<String>('steering_attachments_steer_1'),
      );
      final proofList = find.byKey(
        const ValueKey<String>('todo_proof_links_td1'),
      );

      expect(
        find.descendant(of: chipList, matching: find.byType(Wrap)),
        findsNothing,
      );
      expect(
        find.descendant(of: steerList, matching: find.byType(Wrap)),
        findsNothing,
      );
      expect(
        find.descendant(of: proofList, matching: find.byType(Wrap)),
        findsNothing,
      );

      expect(
        tester.getRect(find.text('lib/file_1.dart')).top,
        greaterThan(tester.getRect(find.text('lib/file_0.dart')).top),
      );
      expect(
        tester.getRect(find.text('attachment_1.txt')).top,
        greaterThan(tester.getRect(find.text('attachment_0.txt')).top),
      );
      expect(
        tester.getRect(find.text('test: proof_1.dart')).top,
        greaterThan(tester.getRect(find.text('test: proof_0.dart')).top),
      );
    },
  );

  testWidgets(
    'MemorySkillsSettingsView skill rows align disclosure chevron and enable switch within 1.5 dp vertical center delta',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<List<EngineSkillIndex>>(
        'discoverSkills',
        (_) => const <EngineSkillIndex>[
          EngineSkillIndex(
            name: 'code-review',
            description: 'Audits diffs for correctness and geometric craft',
            path: '/skills/code-review/SKILL.md',
          ),
          EngineSkillIndex(
            name: 'sqlite-wal',
            description: 'Verifies single-writer WAL invariants',
            path: '/skills/sqlite-wal/SKILL.md',
          ),
        ],
      );
      final ctrl = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
        clock: () => _kNow,
      );
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('skills');
      await ctrl.memoryCronController.refreshDiscoveredSkills();

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: SizedBox(
            width: 720,
            child: MemorySkillsSettingsView(
              controller: ctrl,
              section: AgentLibrarySection.skills,
            ),
          ),
        ),
        size: const Size(1280, 900),
        settle: true,
      );

      final chevrons = find.byType(VSyncDisclosureChevron);
      final switches = find.byType(BistreSwitch);
      expect(chevrons, findsNWidgets(2));
      expect(switches, findsNWidgets(2));

      for (var i = 0; i < 2; i++) {
        final cRect = tester.getRect(chevrons.at(i));
        final sRect = tester.getRect(switches.at(i));
        expect(
          (cRect.center.dy - sRect.center.dy).abs(),
          lessThanOrEqualTo(1.5),
          reason:
              'Skill row $i chevron/switch vertical center delta exceeded 1.5 dp',
        );
      }
    },
  );
}
