import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart'
    show FolioProgressBar;
import 'package:bistre_app/design/motion/folio_toast_banner.dart';
import 'package:bistre_app/design/motion/folio_top_banner.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_asides.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/shared_todo_ledger_bar.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_header.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_views.dart';
import 'package:bistre_app/features/chat/feed/folio_message_cards.dart'
    show BranchFoldBannerCard, ReadingColumn;
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/overlays/floating_voice_pill.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_cards.dart';
import 'package:bistre_app/features/chat/overlays/turn_rewind_overlay.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/subagents/chat_inline_helper_strip.dart';
import 'package:bistre_app/features/subagents/subagent_live_drawer.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

final RegExp _kSlopCopyPattern = RegExp(
  r'\b(?:'
  r'ai[- ]powered|'
  r'supercharg(?:e|es|ed|ing)|'
  r'unlock(?:s|ed|ing)?\s+(?:the\s+power|your|full|new|endless|limitless)|'
  r'get\s+started\s+with|'
  r'elevat(?:e|es|ing)\s+your|'
  r'revolutioniz(?:e|es|ed|ing)|'
  r'effortless(?:ly)?|'
  r'seamless(?:ly)?|'
  r'everything\s+you\s+need|'
  r'click\s+here\s+to|'
  r'tap\s+here\s+to'
  r')\b',
  caseSensitive: false,
);

bool _hasDecorativeEmoji(String text) {
  for (final rune in text.runes) {
    if ((rune >= 0x1F300 && rune <= 0x1FAFF) ||
        (rune >= 0x1F000 && rune <= 0x1F2FF) ||
        (rune >= 0x2600 && rune <= 0x26FF) ||
        (rune >= 0x2700 && rune <= 0x27BF) ||
        rune == 0xFE0F) {
      return true;
    }
  }
  return false;
}

bool _sideVisible(BorderSide side) =>
    side.style != BorderStyle.none && side.width > 0 && side.color.a > 0;

bool _hasAllFourBorders(BoxBorder? border) {
  if (border is Border) {
    return _sideVisible(border.top) &&
        _sideVisible(border.bottom) &&
        _sideVisible(border.left) &&
        _sideVisible(border.right);
  }
  if (border is BorderDirectional) {
    return _sideVisible(border.top) &&
        _sideVisible(border.bottom) &&
        _sideVisible(border.start) &&
        _sideVisible(border.end);
  }
  return false;
}

bool _hasAnyBorder(BoxBorder? border) {
  if (border is Border) {
    return _sideVisible(border.top) ||
        _sideVisible(border.bottom) ||
        _sideVisible(border.left) ||
        _sideVisible(border.right);
  }
  if (border is BorderDirectional) {
    return _sideVisible(border.top) ||
        _sideVisible(border.bottom) ||
        _sideVisible(border.start) ||
        _sideVisible(border.end);
  }
  return false;
}

bool _isColorizedAccentColor(Color c) {
  if (c.a <= 0) return false;
  final hi = c.r > c.g ? (c.r > c.b ? c.r : c.b) : (c.g > c.b ? c.g : c.b);
  final lo = c.r < c.g ? (c.r < c.b ? c.r : c.b) : (c.g < c.b ? c.g : c.b);
  return (hi - lo) > 0.12;
}

String? _colorizedBlockquoteBorderViolation(
  BoxBorder? border, {
  bool allowCodeDiffGutter = false,
}) {
  if (border is Border) {
    if (!_sideVisible(border.left) || _hasAllFourBorders(border)) return null;
    if (border.left.width > 1.5) {
      return 'Colorized left-border blockquote/callout bar found (width=${border.left.width})';
    }
    final leftOnly =
        !_sideVisible(border.right) &&
        !_sideVisible(border.top) &&
        !_sideVisible(border.bottom);
    if (!allowCodeDiffGutter &&
        leftOnly &&
        _isColorizedAccentColor(border.left.color)) {
      return 'Colorized left-only blockquote/callout stripe found';
    }
  } else if (border is BorderDirectional) {
    if (!_sideVisible(border.start) || _hasAllFourBorders(border)) return null;
    if (border.start.width > 1.5) {
      return 'Colorized start-border blockquote/callout bar found (width=${border.start.width})';
    }
    final startOnly =
        !_sideVisible(border.end) &&
        !_sideVisible(border.top) &&
        !_sideVisible(border.bottom);
    if (!allowCodeDiffGutter &&
        startOnly &&
        _isColorizedAccentColor(border.start.color)) {
      return 'Colorized start-only blockquote/callout stripe found';
    }
  }
  return null;
}

bool _isPillRadius(BorderRadiusGeometry? radius) {
  if (radius is BorderRadius) {
    return radius.topLeft.x >= 99 &&
        radius.topRight.x >= 99 &&
        radius.bottomLeft.x >= 99 &&
        radius.bottomRight.x >= 99;
  }
  if (radius is BorderRadiusDirectional) {
    return radius.topStart.x >= 99 &&
        radius.topEnd.x >= 99 &&
        radius.bottomStart.x >= 99 &&
        radius.bottomEnd.x >= 99;
  }
  return false;
}

/// Walks the mounted widget subtree at [root] and returns any anti-AI-slop
/// violations (nested 4-sided bordered cards, WaxSealBadge / outlined pill-soup,
/// decorative gradients, glowing or forbidden shadows, boilerplate copy, emoji).
List<String> _auditAntiSlopSubtree(
  WidgetTester tester,
  Finder root, {
  bool forbidWaxSealBadge = true,
  bool forbidOutlinedPills = true,
  bool forbidAllShadows = false,
}) {
  final violations = <String>[];
  final rootEl = tester.element(root.first);

  void visit(
    Element el,
    int borderedCardDepth,
    bool insideControl,
    bool insideCodeDiffGutter,
  ) {
    final widget = el.widget;
    final nextInsideControl =
        insideControl ||
        widget is QuillInput ||
        widget is EditableText ||
        widget is BistreDropdown ||
        widget is EngravedButton ||
        widget is FolioProgressBar;
    final nextInsideCodeDiff = insideCodeDiffGutter || widget is ToolDiffViewer;

    if (forbidWaxSealBadge && widget is WaxSealBadge) {
      violations.add('WaxSealBadge("${widget.label}") found inside surface');
    }

    var nextDepth = borderedCardDepth;
    if (widget is DecoratedBox && widget.decoration is BoxDecoration) {
      final box = widget.decoration as BoxDecoration;
      if (box.gradient != null) {
        violations.add('Decorative BoxDecoration.gradient found');
      }
      final shadows = box.boxShadow;
      if (shadows != null && shadows.isNotEmpty) {
        if (forbidAllShadows) {
          violations.add('Unexpected BoxShadow found on shadow-free surface');
        } else {
          for (final s in shadows) {
            if (s.blurRadius > 16.0 || s.spreadRadius > 4.0) {
              violations.add(
                'Glowing BoxShadow (blur=${s.blurRadius}, spread=${s.spreadRadius})',
              );
            }
          }
        }
      }
      final blockquoteHit = _colorizedBlockquoteBorderViolation(
        box.border,
        allowCodeDiffGutter: nextInsideCodeDiff,
      );
      if (blockquoteHit != null) {
        violations.add(blockquoteHit);
      }
      if (forbidOutlinedPills &&
          !nextInsideControl &&
          box.shape != BoxShape.circle &&
          _hasAnyBorder(box.border) &&
          _isPillRadius(box.borderRadius)) {
        violations.add('Outlined pill-capsule DecoratedBox found');
      }
      if (!nextInsideControl &&
          box.shape != BoxShape.circle &&
          _hasAllFourBorders(box.border)) {
        if (borderedCardDepth >= 1) {
          violations.add(
            'Nested 4-sided bordered card-in-card DecoratedBox (depth=$borderedCardDepth)',
          );
        }
        nextDepth = borderedCardDepth + 1;
      }
    }

    if (widget is Text) {
      final raw = widget.data ?? widget.textSpan?.toPlainText() ?? '';
      if (_kSlopCopyPattern.hasMatch(raw)) {
        violations.add('SaaS boilerplate copy found: "$raw"');
      }
      if (_hasDecorativeEmoji(raw)) {
        violations.add('Decorative emoji found in rendered text: "$raw"');
      }
    } else if (widget is RichText) {
      final raw = widget.text.toPlainText();
      if (_kSlopCopyPattern.hasMatch(raw)) {
        violations.add('SaaS boilerplate copy found: "$raw"');
      }
      if (_hasDecorativeEmoji(raw)) {
        violations.add('Decorative emoji found in rendered RichText: "$raw"');
      }
    }

    el.visitChildren(
      (child) => visit(child, nextDepth, nextInsideControl, nextInsideCodeDiff),
    );
  }

  visit(rootEl, 0, false, false);
  return violations;
}

const List<EngineTodoItemRecord> _sampleTodos = <EngineTodoItemRecord>[
  EngineTodoItemRecord(
    id: 'todo-1',
    threadId: 't-1',
    title: 'Isolate SQLite WAL writer onto dedicated actor thread',
    details: 'Keep read transactions lock-free during checkpoints.',
    status: 'completed',
    proofLinks: <EngineTodoProofLink>[
      EngineTodoProofLink(
        kind: 'file',
        target: 'crates/bistre-storage/src/wal.rs',
      ),
    ],
  ),
  EngineTodoItemRecord(
    id: 'todo-2',
    threadId: 't-1',
    title: 'Wire @file and @diff context mentions to Rust resolver',
    status: 'in_progress',
  ),
  EngineTodoItemRecord(
    id: 'todo-3',
    threadId: 't-1',
    title: 'Verify Linux gallery goldens with visual inspection',
  ),
];

EngineAgentRun _sampleSubagentRun(String threadId) => EngineAgentRun(
  id: 'run-sub-1',
  threadId: threadId,
  rootNodeId: 'root-1',
  parentRunId: 'run-parent-1',
  subRunId: 'sub-1',
  mode: 'act',
  status: EngineRunStatus.running,
  stepIndex: 2,
  maxSteps: 8,
  unattendedPolicy: 'ask',
  lastHeartbeatMs: 2000,
  costMicros: 12000,
  spawnDepth: 1,
  heldBy: 'orchestrator',
  createdAtMs: 1000,
  updatedAtMs: 2000,
);

void main() {
  testWidgets(
    'SharedTodoLedgerBar enforces architectural hairline band and zero nested card/pill slop',
    (tester) async {
      await pumpThemed(
        tester,
        const Center(
          child: SizedBox(
            width: 680,
            child: SharedTodoLedgerBar(
              todos: _sampleTodos,
              reduceMotionOverride: true,
            ),
          ),
        ),
        settle: true,
      );

      final bar = find.byKey(const Key('shared_todo_ledger_bar'));
      expect(bar, findsOneWidget);
      final outerBox =
          tester.widget<DecoratedBox>(bar).decoration as BoxDecoration;
      expect(outerBox.borderRadius, BistreRadius.card);
      final outerBorder = outerBox.border! as Border;
      expect(_hasAllFourBorders(outerBorder), isTrue);

      await tester.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
      await tester.pumpAndSettle();

      expect(
        _auditAntiSlopSubtree(tester, bar, forbidAllShadows: true),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ChatInlineHelperStrip and SubagentLiveDrawer enforce zero nested card or pill-soup slop',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Subagent audit', updatedAtMs: 3000);
      final run = _sampleSubagentRun(thread.id);
      gw.on<List<EngineAgentRun>>(
        'listAgentRuns',
        (_) => <EngineAgentRun>[run],
      );
      gw.on<EngineSubagentTranscriptSlice>(
        'listSubagentTranscript',
        (call) => const EngineSubagentTranscriptSlice(
          subRunId: 'sub-1',
          mode: 'index',
          totalEntries: 1,
          indexRows: <EngineSubagentTranscriptIndexRow>[
            EngineSubagentTranscriptIndexRow(
              step: 1,
              eventType: 'tool_call',
              toolName: 'read',
              status: 'completed',
              charLen: 120,
              errorFlag: false,
              targetSummary: 'crates/bistre-storage/src/wal.rs',
            ),
          ],
        ),
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.refreshAgentRuns();
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        tester,
        Column(
          children: [
            ChatInlineHelperStrip(controller: ctrl),
            Expanded(
              child: SubagentLiveDrawer(
                controller: ctrl,
                run: run,
                docked: true,
                onClose: () {},
              ),
            ),
          ],
        ),
      );
      await pumpFrames(tester, 4);

      final strip = find.byKey(
        const ValueKey<String>('chat_inline_helper_strip'),
      );
      final drawer = find.byType(SubagentLiveDrawer);
      expect(strip, findsOneWidget);
      expect(drawer, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, strip, forbidAllShadows: true),
        isEmpty,
      );
      expect(_auditAntiSlopSubtree(tester, drawer), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FloatingVoicePill renders shadow-free without WaxSealBadge or nested bordered stop box',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.media
        ..liveVoiceSessionId = 'lv-1'
        ..liveVoiceState = 'listening'
        ..liveVoiceTranscript = 'Check WAL compaction state'
        ..liveVoiceTranscriptIsUser = true;
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        tester,
        Center(child: FloatingVoicePill(controller: ctrl)),
        size: const Size(900, 300),
      );
      await tester.pump(const Duration(milliseconds: 250));

      final strip = find.byKey(const Key('floating_voice_strip'));
      expect(strip, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, strip, forbidAllShadows: true),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Composer attachments, side answer marginalia, and SentAttachmentCard have zero nested card/pill slop',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.session.chatState
        ..sideQuestion = 'What is the WAL checkpoint threshold?'
        ..sideAnswer = 'Checkpoints run every 1000 pages in TRUNCATE mode.';
      const stagedAtt = ComposerAttachment(
        id: 'att-1',
        name: 'wal_audit_report.md',
        mimeType: 'text/markdown',
        sizeBytes: 4096,
        path: '',
      );
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 680,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ComposerAsides(controller: ctrl),
                KeyedSubtree(
                  key: const ValueKey<String>('composer_att_att-1'),
                  child: Builder(
                    builder: (c) => buildComposerAttachmentChip(
                      BistreTheme.of(c),
                      loadShellCatalogs(),
                      ctrl,
                      stagedAtt,
                    ),
                  ),
                ),
                SentAttachmentCard(
                  name: 'architecture_notes.pdf',
                  mimeType: 'application/pdf',
                  sizeBytes: 18432,
                  onOpen: () {},
                ),
              ],
            ),
          ),
        ),
        size: const Size(900, 720),
        settle: true,
      );

      expect(
        _auditAntiSlopSubtree(
          tester,
          find.byType(ComposerAsides),
          forbidAllShadows: true,
        ),
        isEmpty,
      );
      expect(
        _auditAntiSlopSubtree(
          tester,
          find.byKey(const ValueKey<String>('composer_att_att-1')),
          forbidAllShadows: true,
        ),
        isEmpty,
      );
      expect(
        _auditAntiSlopSubtree(
          tester,
          find.byType(SentAttachmentCard),
          forbidAllShadows: true,
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Welcome desk and ProviderQuickSetupCard pass anti-slop structural and copy guards',
    (tester) async {
      final firstRun = await ShellHarness.pump(
        tester,
        gateway: RecordingStubGateway(),
      );
      await tester.pumpAndSettle();
      final setupCard = find.byKey(
        const ValueKey<String>('first_run_setup_card'),
      );
      expect(setupCard, findsOneWidget);
      final setupSurface = find.byKey(
        const ValueKey<String>('quick_setup_card_surface'),
      );
      expect(setupSurface, findsOneWidget);
      final surfaceBox =
          tester.widget<DecoratedBox>(setupSurface).decoration as BoxDecoration;
      expect(surfaceBox.boxShadow ?? const <BoxShadow>[], isEmpty);
      expect(_auditAntiSlopSubtree(tester, setupCard), isEmpty);
      expect(tester.takeException(), isNull);
      await firstRun.dispose();

      final emptyChat = await ShellHarness.pump(
        tester,
        gateway: RecordingStubGateway(seedConnectedOpenAi: true),
      );
      await tester.pumpAndSettle();
      final welcome = find.ancestor(
        of: find.text(emptyChat.t(L10nKey.chatEmptyIntro)),
        matching: find.byType(ReadingColumn),
      );
      expect(welcome, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, welcome, forbidAllShadows: true),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
      await emptyChat.dispose();
    },
  );

  testWidgets(
    'All 4 theme presets + High Contrast uphold WCAG 2.2 AA contrast and architectural hairline vs borderControl rules',
    (tester) async {
      for (final hc in const <bool>[false, true]) {
        for (final preset in BistreThemePreset.presets) {
          final theme = BistreThemeData.resolve(
            isDark: preset.theme.isDark,
            themeId: preset.id,
            highContrast: hc,
          );
          final tag = '${preset.id}(hc=$hc)';
          for (final bg in <Color>[
            theme.bgCanvas,
            theme.bgSurface,
            theme.bgElevated,
          ]) {
            expect(
              BistreAccentOption.contrastRatio(theme.inkPrimary, bg),
              greaterThanOrEqualTo(4.5),
              reason: '$tag inkPrimary',
            );
            expect(
              BistreAccentOption.contrastRatio(theme.inkSecondary, bg),
              greaterThanOrEqualTo(4.5),
              reason: '$tag inkSecondary',
            );
            expect(
              BistreAccentOption.contrastRatio(theme.inkMuted, bg),
              greaterThanOrEqualTo(4.5),
              reason: '$tag inkMuted',
            );
          }
          expect(
            BistreAccentOption.contrastRatio(
              theme.borderControl,
              theme.bgElevated,
            ),
            greaterThanOrEqualTo(3.0),
            reason: '$tag borderControl',
          );

          await pumpThemed(
            tester,
            const Center(
              child: SizedBox(
                width: 600,
                child: SharedTodoLedgerBar(
                  todos: _sampleTodos,
                  reduceMotionOverride: true,
                ),
              ),
            ),
            theme: theme,
            settle: true,
          );
          final bar = find.byKey(const Key('shared_todo_ledger_bar'));
          final box =
              tester.widget<DecoratedBox>(bar).decoration as BoxDecoration;
          final border = box.border! as Border;
          expect(box.borderRadius, BistreRadius.card, reason: tag);
          expect(_hasAllFourBorders(border), isTrue, reason: tag);
          expect(
            border.top.color,
            hc ? theme.borderControl : theme.borderHairline,
            reason: tag,
          );
          expect(
            _auditAntiSlopSubtree(tester, bar, forbidAllShadows: true),
            isEmpty,
            reason: tag,
          );
        }
      }
    },
  );

  testWidgets(
    '320 dp phone + 200% text scale + Arabic RTL renders key surfaces cleanly with zero anti-slop violations',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      ctrl.media
        ..liveVoiceSessionId = 'lv-2'
        ..liveVoiceState = 'listening';
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SharedTodoLedgerBar(
                todos: _sampleTodos,
                reduceMotionOverride: true,
              ),
              const SizedBox(height: 8),
              FloatingVoicePill(controller: ctrl),
              const SizedBox(height: 8),
              SentAttachmentCard(
                name: 'report_rtl_200.pdf',
                mimeType: 'application/pdf',
                sizeBytes: 2048,
                onOpen: () {},
              ),
              const SizedBox(height: 8),
              ProviderQuickSetupCard(controller: ctrl, onOpenProviders: () {}),
            ],
          ),
        ),
        size: const Size(320, 640),
        textScale: 2.0,
        locale: 'ar',
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        _auditAntiSlopSubtree(tester, find.byType(SingleChildScrollView)),
        isEmpty,
      );
      expect(
        _auditAntiSlopSubtree(
          tester,
          find.byKey(const Key('floating_voice_strip')),
          forbidAllShadows: true,
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Gallery-equivalent full shell chat scene with expanded SharedTodoLedgerBar passes anti-slop guards',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.on<List<EngineTodoItemRecord>>(
        'listTodosForBranch',
        (_) => _sampleTodos,
      );
      final shell = await ShellHarness.pump(tester, gateway: gw);
      await shell.controller.refreshTodos();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('shared_todo_ledger_toggle')));
      await tester.pumpAndSettle();

      final bar = find.byKey(const Key('shared_todo_ledger_bar'));
      expect(bar, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, bar, forbidAllShadows: true),
        isEmpty,
      );
      final welcome = find.ancestor(
        of: find.text(shell.t(L10nKey.chatEmptyIntro)),
        matching: find.byType(ReadingColumn),
      );
      expect(welcome, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, welcome, forbidAllShadows: true),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
      await shell.dispose();
    },
  );

  testWidgets(
    'Anti-slop auditor flags nested cards, WaxSealBadge, gradients, glowing shadows, boilerplate copy, and colorized left-border blockquote bars',
    (tester) async {
      await pumpThemed(
        tester,
        FolioSurface(
          key: const Key('synthetic_slop_surface'),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(),
              gradient: const LinearGradient(
                colors: <Color>[Color(0xFF111111), Color(0xFF222222)],
              ),
              boxShadow: const <BoxShadow>[
                BoxShadow(color: Color(0x55000000), blurRadius: 28),
              ],
            ),
            child: const Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                WaxSealBadge(label: 'NEW'),
                Text('Get started with our AI-powered workspace'),
                DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(
                      left: BorderSide(color: Color(0xFF794B0B), width: 3.0),
                    ),
                  ),
                  child: Text('Thick left-border callout'),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    border: BorderDirectional(
                      start: BorderSide(color: Color(0xFF794B0B), width: 1.5),
                    ),
                  ),
                  child: Text('Colorized start-only quote'),
                ),
              ],
            ),
          ),
        ),
        settle: true,
      );

      final findings = _auditAntiSlopSubtree(
        tester,
        find.byKey(const Key('synthetic_slop_surface')),
      );
      expect(findings.any((f) => f.contains('Nested 4-sided')), isTrue);
      expect(findings.any((f) => f.contains('WaxSealBadge')), isTrue);
      expect(findings.any((f) => f.contains('gradient')), isTrue);
      expect(findings.any((f) => f.contains('Glowing BoxShadow')), isTrue);
      expect(findings.any((f) => f.contains('SaaS boilerplate')), isTrue);
      expect(
        findings.any((f) => f.contains('Colorized left-border blockquote')),
        isTrue,
      );
      expect(
        findings.any((f) => f.contains('Colorized start-only blockquote')),
        isTrue,
      );
    },
  );

  testWidgets(
    'FolioSurface.callout, FolioTopBanner, and FolioToastBanner use rounded-rectangle uniform 1px hairline borders with zero colorized blockquote bars',
    (tester) async {
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 640,
            child: Column(
              key: const Key('rounded_callout_guard_column'),
              mainAxisSize: MainAxisSize.min,
              children: [
                const FolioSurface.callout(
                  key: Key('guard_callout_surface'),
                  child: Text('Rounded callout body'),
                ),
                const SizedBox(height: 8),
                FolioTopBanner(
                  visible: true,
                  icon: BistreUiIcon.info,
                  message: 'Offline mode active',
                  reduceMotionOverride: true,
                  onDismiss: () {},
                ),
                const SizedBox(height: 8),
                FolioToastBanner(
                  message: 'Saved changes',
                  reduceMotionOverride: true,
                  onDismiss: () {},
                ),
              ],
            ),
          ),
        ),
        settle: true,
      );

      final calloutBox =
          tester
                  .widget<DecoratedBox>(
                    find
                        .descendant(
                          of: find.byKey(const Key('guard_callout_surface')),
                          matching: find.byType(DecoratedBox),
                        )
                        .first,
                  )
                  .decoration
              as BoxDecoration;
      expect(calloutBox.borderRadius, isNotNull);
      expect(_hasAllFourBorders(calloutBox.border), isTrue);
      expect(
        _auditAntiSlopSubtree(
          tester,
          find.byKey(const Key('rounded_callout_guard_column')),
          forbidAllShadows: true,
        ),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'PR #864 surfaces (BranchCompareCanvas, Tool Approval card, BranchFoldBannerCard) eliminate card-in-card and bordered pills',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'PR 864 audit', updatedAtMs: 5000);
      final user = gw.seedNode(
        threadId: thread.id,
        role: 'user',
        content: 'Compare WAL approaches',
      );
      gw.seedNode(
        threadId: thread.id,
        parentId: user.id,
        role: 'assistant',
        content: 'Line one\nLine two',
      );
      gw.seedNode(
        threadId: thread.id,
        parentId: user.id,
        role: 'assistant',
        content: 'Line one\nLine two updated',
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      const approvalStep = ToolTimelineStep(
        entry: ToolActivityEntry(
          id: 'call-edit-1',
          toolName: 'fs_edit',
          summary: 'Edited wal.rs',
          status: 'awaiting_approval',
          argumentsJson: '{"path":"crates/bistre-storage/src/wal.rs"}',
          diffText:
              '--- crates/bistre-storage/src/wal.rs\n'
              '+++ crates/bistre-storage/src/wal.rs\n'
              '@@ -1,1 +1,1 @@\n'
              '-synchronous = FULL\n'
              '+synchronous = NORMAL',
        ),
      );
      const fold = EngineRenderBranchFold(
        foldedBranchHead: 'fold-1',
        summary: 'Summarized earlier WAL lock audit notes.',
        foldedCount: 4,
      );

      await pumpThemed(
        tester,
        SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              BranchCompareCanvas(
                controller: ctrl,
                parentKey: user.id,
                activeIndex: 1,
                onSelectBranch: (_) {},
                onClose: () {},
              ),
              UnifiedThinkingToolDrawer(
                steps: const <TurnTimelineStep>[approvalStep],
                reduceMotionOverride: true,
                onCopyCode: (_) {},
                onToolApproval: (id, d, {feedback, saveAllowlist = false}) {},
              ),
              BranchFoldBannerCard(fold: fold, onUnfold: () {}),
            ],
          ),
        ),
        size: const Size(900, 900),
        settle: true,
      );

      final diffView = find.byType(BranchDiffHighlightView);
      final diffBadge = find.byKey(
        const ValueKey<String>('branch_compare_diff_badge'),
      );
      final compareHeader = find.byType(BranchCompareHeader);
      expect(diffView, findsOneWidget);
      expect(diffBadge, findsOneWidget);
      expect(
        tester.getRect(diffView).width,
        closeTo(tester.getRect(compareHeader).width, 0.5),
      );
      expect(
        _auditAntiSlopSubtree(tester, diffView, forbidAllShadows: true),
        isEmpty,
      );
      expect(
        _auditAntiSlopSubtree(tester, diffBadge, forbidAllShadows: true),
        isEmpty,
      );

      final approvalHeader = find.byKey(
        const ValueKey<String>('tool_diff_header'),
      );
      final approvalDiff = find.byType(ToolDiffViewer);
      expect(approvalHeader, findsOneWidget);
      expect(approvalDiff, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, approvalDiff, forbidAllShadows: true),
        isEmpty,
      );

      final foldCard = find.byType(BranchFoldBannerCard);
      expect(foldCard, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, foldCard, forbidAllShadows: true),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ComposerTriggerMenu uses flush rubric selection and borderless tonal badges with zero nested boxes',
    (tester) async {
      const items = <ComposerTriggerItem>[
        ComposerTriggerItem(
          token: '@file',
          label: '@file',
          description: 'Attach a workspace file',
          icon: BistreUiIcon.document,
          badge: 'file',
        ),
        ComposerTriggerItem(
          token: '@diff',
          label: '@diff',
          description: 'Attach staged diff',
          icon: BistreUiIcon.code,
          badge: 'diff',
        ),
      ];

      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 360,
            child: ComposerTriggerMenu(
              title: 'Attach context',
              items: items,
              selectedIndex: 0,
              onSelect: (_) {},
              onHoverIndex: (_) {},
            ),
          ),
        ),
        size: const Size(640, 420),
        settle: true,
      );

      final menu = find.byType(ComposerTriggerMenu);
      final menuList = find.descendant(
        of: menu,
        matching: find.byType(ListView),
      );
      expect(menu, findsOneWidget);
      expect(menuList, findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, menuList, forbidAllShadows: true),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'TurnRewindOverlay blast-radius footer and empty preview enforce zero nested box or icon medallion slop',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final thread = gw.seedThread(title: 'Rewind audit', updatedAtMs: 3000);
      gw.seedNode(
        threadId: thread.id,
        role: 'user',
        content: 'Inspect WAL checkpoint',
      );
      gw.on<EngineRewindPreview>(
        'previewRewind',
        (_) => const EngineRewindPreview(),
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Untitled');
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.selectThread(thread.id);
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });

      await pumpThemed(
        tester,
        Stack(
          children: [TurnRewindOverlay(controller: ctrl, onClose: () {})],
        ),
        size: const Size(1100, 760),
        settle: true,
      );

      final emptyState = find.byKey(
        const ValueKey<String>('rewind_empty_preview_state'),
      );
      expect(emptyState, findsOneWidget);
      expect(find.byType(FolioEmptyState), findsOneWidget);
      expect(
        _auditAntiSlopSubtree(tester, emptyState, forbidAllShadows: true),
        isEmpty,
      );
      expect(tester.takeException(), isNull);
      await pumpThemed(
        tester,
        Center(
          child: SizedBox(
            width: 720,
            child: Builder(
              builder: (c) => buildRewindBlastRadiusFooter(
                BistreTheme.of(c),
                loadShellCatalogs(),
                selectedMode: EngineRewindMode.codeAndConversation,
                onSelectMode: (_) {},
                turnsAffected: 2,
                filesAffected: 1,
                conflictCount: 0,
                overwriteCount: 0,
                hasFiles: true,
                canAct: true,
                onConfirm: () {},
              ),
            ),
          ),
        ),
        size: const Size(1100, 760),
        settle: true,
      );
      expect(_auditAntiSlopSubtree(tester, find.byType(Wrap).first), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
