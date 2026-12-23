import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/feed/folio_passage_item.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/chat/timeline/tool_approval_controls.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/agent/mcp_server_row.dart';
import 'package:bistre_app/features/settings/shell/diagnostic_log_card.dart';
import 'package:bistre_app/features/settings/shell/settings_search_registry.dart';
import 'package:bistre_app/features/settings/shell/settings_workspace.dart';
import 'package:bistre_app/features/shell/chrome/model_picker_popover.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/studio/studio_overview_sections.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/chat_fixtures.dart';
import '../support/recording_stub_gateway.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Future<void> _withSem(WidgetTester t, Future<void> Function() body) async {
  final h = t.ensureSemantics();
  try {
    await body();
  } finally {
    h.dispose();
  }
}

SemanticsData _btnSem(WidgetTester t, Finder f) => t
    .getSemantics(
      find
          .descendant(
            of: f,
            matching: find.byWidgetPredicate(
              (w) => w is Semantics && (w.properties.button ?? false),
            ),
            matchRoot: true,
          )
          .first,
    )
    .getSemanticsData();

void registerToggleAndDisclosureSemanticsTests() {
  testWidgets(
    'BistreIconButton omits isToggled when active is paired with expanded or selected',
    (t) async {
      await _withSem(t, () async {
        await pumpFresh(
          t,
          Column(
            children: [
              BistreIconButton(
                key: const Key('active_expanded'),
                icon: BistreUiIcon.chevronDown,
                semanticsLabel: 'More',
                active: true,
                expanded: true,
                onPressed: () {},
              ),
              BistreIconButton(
                key: const Key('active_selected'),
                icon: BistreUiIcon.pin,
                semanticsLabel: 'Pin',
                active: true,
                selected: true,
                onPressed: () {},
              ),
            ],
          ),
        );
        final expFlags = _btnSem(
          t,
          find.byKey(const Key('active_expanded')),
        ).flagsCollection;
        expect(expFlags.isExpanded, Tristate.isTrue);
        expect(expFlags.isToggled, Tristate.none);
        final selFlags = _btnSem(
          t,
          find.byKey(const Key('active_selected')),
        ).flagsCollection;
        expect(selFlags.isSelected, Tristate.isTrue);
        expect(selFlags.isToggled, Tristate.none);
      });
    },
  );

  testWidgets(
    'PassageItem transient Copy and Regenerate confirm buttons omit isToggled',
    (t) async {
      await _withSem(t, () async {
        final l10n = await pumpFresh(
          t,
          PassageItem(
            node: const EngineNode(
              id: 'n1',
              threadId: 'th1',
              role: 'assistant',
              content: 'Hello world',
              createdAtMs: 100,
            ),
            onOpenAttachment: (_) {},
            assistantName: 'Bistre',
            activeProvider: null,
            layoutMode: FolioLayoutMode.bubbles,
            showTokenMetrics: false,
            prefs: const UiDisplayPrefs(confirmBeforeRegenerating: true),
            branchInfo: null,
            showBottomDivider: false,
            reduceMotionOverride: true,
            showActionsAtRest: true,
            onCopy: () {},
            onCopyCode: (_) {},
            onSaveCode: (_, _) async {},
            onReply: () {},
            onQuoteThinking: (_) {},
            onToggleContextPin: () {},
            onEditResend: null,
            onRegenerate: () {},
            onDelete: () {},
            onBranchDelta: null,
          ),
        );
        final copyBtn = iconButtonByLabel(l10n.t(L10nKey.chatActionCopy));
        expect(_btnSem(t, copyBtn).flagsCollection.isToggled, Tristate.none);
        await t.tap(copyBtn);
        await t.pump();
        final copiedBtn = iconButtonByLabel(l10n.t(L10nKey.chatActionCopied));
        expect(_btnSem(t, copiedBtn).flagsCollection.isToggled, Tristate.none);

        final regenBtn = iconButtonByLabel(
          l10n.t(L10nKey.chatActionRegenerate),
        );
        expect(_btnSem(t, regenBtn).flagsCollection.isToggled, Tristate.none);
        await t.tap(regenBtn);
        await t.pump();
        final confirmBtn = iconButtonByLabel(
          l10n.t(L10nKey.chatActionRegenerateConfirm),
        );
        expect(_btnSem(t, confirmBtn).flagsCollection.isToggled, Tristate.none);
        await t.pumpAndSettle();
      });
    },
  );

  testWidgets(
    'McpServerRow, StudioBackgroundTasksSection, and ToolApprovalControls expose expanded state',
    (t) async {
      await _withSem(t, () async {
        const srv = EngineMcpServerConfig(
          id: 'srv1',
          name: 'GitHub',
          transport: 'http',
          url: 'https://mcp.test',
        );
        final gw = RecordingStubGateway();
        await gw.setKvMeta('agent.mcp_servers', jsonEncode([srv.toJson()]));
        await gw.setKvMeta(
          'mcp.tools_cache:srv1',
          '[{"server_id":"srv1","name":"read_issue"}]',
        );
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: 'New chat',
        );
        addTearDown(ctrl.dispose);
        await ctrl.loadAgentWorkspaceConfig();

        final tasks = List.generate(
          4,
          (i) => EngineBackgroundTask(
            id: 'bg-$i',
            threadId: 'th1',
            command: 'echo $i',
            label: 'Task $i',
            status: 'completed',
            startedAtMs: 100 + i,
          ),
        );
        const approval = ToolActivityEntry(
          id: 'call-1',
          toolName: 'shell',
          summary: 'Run shell',
          argumentsJson: '{}',
          status: 'awaiting_approval',
        );

        final l10n = await pumpFresh(
          t,
          SingleChildScrollView(
            child: Column(
              children: [
                McpServerRow(
                  controller: ctrl,
                  server: srv,
                  report: null,
                  onDiscover: () {},
                ),
                StudioBackgroundTasksSection(
                  tasks: tasks,
                  onKillTask: (_) async {},
                ),
                ToolApprovalControls(
                  entry: approval,
                  onToolApproval: (_, _, {feedback, saveAllowlist = false}) {},
                ),
              ],
            ),
          ),
          size: const Size(800, 900),
          settle: true,
        );

        final mcpBtn = find.byKey(const ValueKey('mcp_tools_toggle_srv1'));
        expect(_btnSem(t, mcpBtn).flagsCollection.isExpanded, Tristate.isFalse);
        await t.tap(mcpBtn);
        await t.pumpAndSettle();
        expect(_btnSem(t, mcpBtn).flagsCollection.isExpanded, Tristate.isTrue);

        final seeAllBtn = find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.studioBgTasksSeeAll),
        );
        expect(
          _btnSem(t, seeAllBtn).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        await t.tap(seeAllBtn);
        await t.pumpAndSettle();
        final showLessBtn = find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.studioBgTasksShowLess),
        );
        expect(
          _btnSem(t, showLessBtn).flagsCollection.isExpanded,
          Tristate.isTrue,
        );

        final commentBtn = find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.toolComment),
        );
        expect(
          _btnSem(t, commentBtn).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        await t.tap(commentBtn);
        await t.pumpAndSettle();
        expect(
          _btnSem(t, commentBtn).flagsCollection.isExpanded,
          Tristate.isTrue,
        );
      });
    },
  );

  testWidgets(
    'ModelPickerPopover, QuickAskScreen, MobileSettingsCard, and SettingsWorkspace expose expanded state',
    (t) async {
      await _withSem(t, () async {
        final gw = seedHeaderPickerGateway();
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: 'New chat',
        );
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('memory');
        await ctrl.fetchModelsForProvider('openai');
        await ctrl.fetchModelsForProvider('extra_local');

        final link = LayerLink();
        final anchorKey = GlobalKey();
        await pumpFresh(
          t,
          Stack(
            children: [
              CompositedTransformTarget(
                link: link,
                child: SizedBox(key: anchorKey, width: 120, height: 32),
              ),
              ModelPickerPopover(
                controller: ctrl,
                link: link,
                anchorKey: anchorKey,
                onDismiss: () {},
              ),
            ],
          ),
          size: const Size(900, 700),
          settle: true,
        );
        final filterBtn = find.byKey(
          const ValueKey('model_picker_provider_filter'),
        );
        expect(
          _btnSem(t, filterBtn).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        await t.tap(filterBtn);
        await t.pumpAndSettle();
        expect(
          _btnSem(t, filterBtn).flagsCollection.isExpanded,
          Tristate.isTrue,
        );

        await pumpFresh(
          t,
          QuickAskScreen(controller: ctrl),
          size: const Size(520, 460),
          settle: true,
        );
        final pillFinder = find.byWidgetPredicate(
          (w) =>
              w is BistreInteractive &&
              w.semanticsLabel == ctrl.activeProviderModelDisplay,
        );
        expect(
          _btnSem(t, pillFinder).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        await t.tap(pillFinder);
        await t.pumpAndSettle();
        expect(
          _btnSem(t, pillFinder).flagsCollection.isExpanded,
          Tristate.isTrue,
        );

        var cardExpanded = false;
        final matches = List.generate(
          5,
          (i) => SettingsSearchMatch(
            entry: SettingsSearchEntry(
              SettingsTab.appearance,
              'sec',
              'a$i',
              L10nKey.settingsTabAppearance,
            ),
            label: 'Match $i',
            rank: 0,
          ),
        );
        final l10n = await pumpFresh(
          t,
          StatefulBuilder(
            builder: (_, setState) => MobileSettingsCard(
              icon: BistreUiIcon.palette,
              label: 'Appearance',
              summary: 'Theme',
              matches: matches,
              expanded: cardExpanded,
              onTap: () {},
              onMatchTap: (_) {},
              onToggleExpanded: () =>
                  setState(() => cardExpanded = !cardExpanded),
            ),
          ),
        );
        final moreChip = find.byWidgetPredicate(
          (w) =>
              w is PressableArea &&
              w.label == settingsSearchOverflowLabel(l10n, 5, expanded: false),
        );
        expect(
          _btnSem(t, moreChip).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        await t.tap(moreChip);
        await t.pumpAndSettle();
        final lessChip = find.byWidgetPredicate(
          (w) =>
              w is PressableArea &&
              w.label == settingsSearchOverflowLabel(l10n, 5, expanded: true),
        );
        expect(
          _btnSem(t, lessChip).flagsCollection.isExpanded,
          Tristate.isTrue,
        );

        await pumpFresh(
          t,
          SettingsWorkspace(controller: ctrl),
          size: const Size(1100, 800),
          settle: true,
        );
        await t.enterText(find.byType(EditableText).first, 'a');
        await t.pumpAndSettle();
        final wsOverflow = find.byWidgetPredicate(
          (w) => w is PressableArea && w.expanded == false,
        );
        expect(
          _btnSem(t, wsOverflow.first).flagsCollection.isExpanded,
          Tristate.isFalse,
        );
        await t.tap(wsOverflow.first);
        await t.pumpAndSettle();
        final wsExpanded = find.byWidgetPredicate(
          (w) => w is PressableArea && w.expanded == true,
        );
        expect(
          _btnSem(t, wsExpanded.first).flagsCollection.isExpanded,
          Tristate.isTrue,
        );
      });
    },
  );

  testWidgets(
    'TurnRewindOverlay conflict buttons expose selected group and BootFailedPage exposes link role',
    (t) async {
      await _withSem(t, () async {
        final gw = seedTripGateway(twoTurns: true)
          ..on<EngineRewindPreview>(
            'previewRewind',
            (_) => const EngineRewindPreview(
              files: <EngineRewindFilePreview>[
                EngineRewindFilePreview(
                  filePath: 'src/app.dart',
                  action: EngineRewindFileAction.restore,
                  diffText: '',
                  hasExternalConflict: true,
                ),
              ],
            ),
          );
        final ctrl = FolioController(
          gateway: gw,
          defaultThreadTitle: 'New chat',
        );
        addTearDown(ctrl.dispose);
        await ctrl.bootstrap('memory');

        final l10n = await pumpFresh(
          t,
          TurnRewindOverlay(controller: ctrl, onClose: () {}),
          size: const Size(900, 720),
          settle: true,
        );
        final skipBtn = find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.rewindConflictSkip),
        );
        final owBtn = find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.rewindConflictOverwrite),
        );
        final skipBefore = _btnSem(t, skipBtn).flagsCollection;
        final owBefore = _btnSem(t, owBtn).flagsCollection;
        expect(skipBefore.isSelected, Tristate.isTrue);
        expect(skipBefore.isInMutuallyExclusiveGroup, isTrue);
        expect(owBefore.isSelected, Tristate.isFalse);
        expect(owBefore.isInMutuallyExclusiveGroup, isTrue);

        await t.tap(owBtn);
        await t.pumpAndSettle();
        expect(
          _btnSem(t, skipBtn).flagsCollection.isSelected,
          Tristate.isFalse,
        );
        expect(_btnSem(t, owBtn).flagsCollection.isSelected, Tristate.isTrue);

        await pumpFresh(
          t,
          BootFailedPage(onRetry: () {}, isDesktopOverride: true),
          size: const Size(700, 500),
          settle: true,
        );
        final linkNode = t
            .getSemantics(
              find.byWidgetPredicate((w) => w is BistreInteractive && w.link),
            )
            .getSemanticsData();
        expect(linkNode.flagsCollection.isLink, isTrue);
        expect(linkNode.flagsCollection.isButton, isFalse);
      });
    },
  );
}
