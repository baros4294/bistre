import 'dart:ui' show Tristate;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_skills_section.dart';
import 'package:bistre_app/features/chat/feed/cost_unavailable_button.dart';
import 'package:bistre_app/features/chat/overlays/chat_overlays.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/boot_failed_page.dart';
import 'package:bistre_app/features/studio/chat_inspector_parts.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer_parts.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

void registerPanelHeaderSemanticsTests() {
  testWidgets(
    'BistreModalDialog and InspectorDisclosureSection expose single-node header semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        bool isHeader(String text) => tester
            .getSemantics(find.text(text))
            .getSemanticsData()
            .flagsCollection
            .isHeader;
        int headerAncestors(String text) => tester
            .widgetList<Semantics>(
              find.ancestor(
                of: find.text(text),
                matching: find.byType(Semantics),
              ),
            )
            .where((s) => s.properties.header ?? false)
            .length;
        await pumpFresh(
          tester,
          BistreModalDialog(
            title: 'Dialog Heading',
            closeLabel: 'Close',
            onClose: () {},
            reduceMotionOverride: true,
            child: const InkText('Body copy'),
          ),
          size: const Size(900, 760),
        );
        expect(isHeader('Dialog Heading'), isTrue);
        expect(headerAncestors('Dialog Heading'), 1);

        var open = false;
        await pumpFresh(
          tester,
          StatefulBuilder(
            builder: (ctx, setState) => buildInspectorDisclosure(
              BistreTheme.of(ctx),
              label: 'Inspector Group',
              open: open,
              reduceMotionOverride: true,
              onToggle: () => setState(() => open = !open),
              child: const InkText('Body'),
            ),
          ),
          size: const Size(480, 320),
        );
        final btn = find.descendant(
          of: find.byType(StatefulBuilder),
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && (w.properties.button ?? false),
          ),
        );
        final beforeFlags = tester
            .getSemantics(btn)
            .getSemanticsData()
            .flagsCollection;
        expect(beforeFlags.isButton, isTrue);
        expect(beforeFlags.isExpanded, Tristate.isFalse);
        expect(isHeader('Inspector Group'), isTrue);
        await tester.tap(find.text('Inspector Group'));
        await tester.pumpAndSettle();
        final afterFlags = tester
            .getSemantics(btn)
            .getSemanticsData()
            .flagsCollection;
        expect(afterFlags.isExpanded, Tristate.isTrue);
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'TurnDetailsModal and AttachmentViewerModal emit single-node header semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        bool isHeader(String text) => tester
            .getSemantics(find.text(text))
            .getSemanticsData()
            .flagsCollection
            .isHeader;
        int headerAncestors(String text) => tester
            .widgetList<Semantics>(
              find.ancestor(
                of: find.text(text),
                matching: find.byType(Semantics),
              ),
            )
            .where((s) => s.properties.header ?? false)
            .length;
        await withShell(tester, (shell) async {
          final l10n = await pumpFresh(
            tester,
            TurnDetailsModal(
              node: const EngineNode(
                id: 'n1',
                threadId: 't1',
                role: 'assistant',
                content: 'Reply',
                createdAtMs: 0,
                providerMetaJson: '{"model":"test-chat-model"}',
              ),
              controller: shell.controller,
              onClose: () {},
            ),
            size: const Size(900, 760),
          );
          final detailsTitle = l10n.t(L10nKey.chatTurnDetails);
          expect(isHeader(detailsTitle), isTrue);
          expect(headerAncestors(detailsTitle), 1);
          expect(isHeader(l10n.t(L10nKey.chatTurnRawMetadata)), isTrue);

          await pumpFresh(
            tester,
            AttachmentViewerModal(
              attachment: const ComposerAttachment(
                id: 'att-1',
                name: 'notes.txt',
                mimeType: 'text/plain',
                path: '',
                sizeBytes: 128,
                inlineReference: 'hello',
              ),
              reduceMotionOverride: true,
              onClose: () {},
            ),
            size: const Size(900, 760),
          );
          expect(isHeader('notes.txt'), isTrue);
          expect(headerAncestors('notes.txt'), 1);
        });
      } finally {
        handle.dispose();
      }
    },
  );

  testWidgets(
    'Migrated popovers, subagent drawer header, and boot page expose header semantics',
    (tester) async {
      final handle = tester.ensureSemantics();
      try {
        bool isHeader(String text) => tester
            .getSemantics(
              find.byWidgetPredicate((w) => w is InkText && w.data == text),
            )
            .getSemanticsData()
            .flagsCollection
            .isHeader;
        await withShell(tester, (shell) async {
          final l10n = await pumpFresh(
            tester,
            SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ContextBreakdownPanel(
                    breakdown: const EngineContextBreakdown(
                      totalSent: 1000,
                      limitTokens: 10000,
                      categories: [
                        EngineContextCategory(
                          kind: 'mcp_tools_not_sent',
                          tokens: 200,
                          sent: false,
                        ),
                      ],
                    ),
                    limitTokens: 10000,
                    sessionSpendMicros: 0,
                    uploadedFilesCount: 0,
                    onClose: () {},
                  ),
                  Builder(
                    builder: (ctx) => buildContextNotSentSkillsSection(ctx, [
                      const EngineSkillStateEntry(
                        slug: 'alpha',
                        name: 'alpha',
                        description: 'Alpha skill',
                        source: 'workspace',
                        enabledGlobal: false,
                        effectiveEnabled: false,
                        loaded: false,
                        notSent: true,
                        readOnly: false,
                        disableModelInvocation: false,
                      ),
                    ]),
                  ),
                  Builder(
                    builder: (ctx) => buildSubagentDrawerHeader(
                      BistreTheme.of(ctx),
                      BistreLocalizations.of(ctx),
                      run: const EngineAgentRun(
                        id: 'r1',
                        threadId: 't1',
                        mode: 'act',
                        status: 'running',
                        stepIndex: 0,
                        maxSteps: 4,
                        unattendedPolicy: 'ask',
                        lastHeartbeatMs: 0,
                        costMicros: 0,
                        createdAtMs: 0,
                        updatedAtMs: 0,
                      ),
                      sendingControl: false,
                      onControl: (_) async {},
                      onClose: () {},
                    ),
                  ),
                  BootFailedPage(
                    onRetry: () {},
                    bootDataDir: 'memory',
                    isDesktopOverride: false,
                  ),
                  ComposerToolsControl(controller: shell.controller),
                  const CostUnavailableButton(
                    usage: NodeUsageMeta(modelId: 'test-chat-model'),
                  ),
                ],
              ),
            ),
            size: const Size(1280, 900),
          );
          expect(isHeader(l10n.t(L10nKey.chatContextTitle)), isTrue);
          expect(isHeader(l10n.t(L10nKey.chatContextNotSent)), isTrue);
          expect(
            isHeader(l10n.t(L10nKey.chatContextNotSentSkills, {'count': 1})),
            isTrue,
          );
          expect(isHeader(l10n.t(L10nKey.subagentDrawerTitle)), isTrue);
          expect(isHeader(l10n.t(L10nKey.bootFailed)), isTrue);
        });
      } finally {
        handle.dispose();
      }
    },
  );
}
