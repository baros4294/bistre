/// Static Linux gallery golden suite (`just test-goldens`).
///
/// UI/UX, layout, and motion changes must also regenerate and audit the full 60 fps H.264
/// MP4 walkthroughs (`demos/bistre-demo-60fps.mp4` and
/// `demos/bistre-demo-mobile-60fps.mp4` on the orphan `assets` branch, captured at `16 ms` VSYNC steps via
/// `cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub test/demo_capture.dart`
/// from `apps/bistre_app/test/demo_capture.dart` and assembled via
/// `python3 tools/assemble_demo_mp4.py --all`) alongside these static screenshots and Linux gallery
/// goldens.
@Tags(<String>['gallery'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/chat/timeline/inline_sources_drawer.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/appearance/appearance_theme_customizer.dart';
import 'package:bistre_app/features/settings/shell/android_setup_modals.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_scenes_responsive.dart';
import 'gallery_scenes_settings.dart';
import 'gallery_scenes_surfaces.dart';
import 'gallery_sheets.dart';
import 'support/fake_context.dart' show kTestChatModel;
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';

/// Maximum committed Linux baselines permitted under the expanded pairwise budget.
const int kMaxGalleryBaselines = 96;

void main() {
  testWidgets('gallery: 2-way pairwise covering matrix and golden bijection', (
    tester,
  ) async {
    await loadBundledFonts();
    resetGalleryView(tester);
    final g = GalleryShooter(tester);
    final now = galleryClock().millisecondsSinceEpoch;

    await _shootPairwiseCore(g);
    await _shootShellStates(g, now);
    await _shootPopovers(g);
    await shootSettingsGalleryScenes(g);
    await shootSurfaceGalleryScenes(g);
    await shootResponsiveAndAccessibilityGalleryScenes(g);
    await _shootStress(g);
    await _shootCompositeSheets(tester, g);

    // Verify zero layout errors and exact 1:1 bijection against committed Linux baselines.
    g.verify();
    expect(g.written.length, lessThanOrEqualTo(kMaxGalleryBaselines));
    final goldenDir = Directory('test/goldens/linux');
    final rendered = g.written.toSet();
    if (Platform.environment['BISTRE_GOLDENS'] == 'write') {
      goldenDir.createSync(recursive: true);
      final outDir = Directory('build/ui_gallery');
      for (final existing in goldenDir.listSync().whereType<File>()) {
        if (existing.path.endsWith('.png') &&
            !rendered.contains(existing.uri.pathSegments.last)) {
          existing.deleteSync();
        }
      }
      for (final name in rendered) {
        File('${outDir.path}/$name').copySync('${goldenDir.path}/$name');
      }
    }
    final committed = goldenDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.png'))
        .map((f) => f.uri.pathSegments.last)
        .toSet();
    expect(
      committed.difference(rendered),
      isEmpty,
      reason: 'dead orphan PNGs found in test/goldens/linux/',
    );
    expect(
      rendered.difference(committed),
      isEmpty,
      reason:
          'gallery scenes missing committed baselines in test/goldens/linux/',
    );
  });
}

Future<void> _shootPairwiseCore(GalleryShooter g) async {
  const pairwiseCore = <(String, Size, double, String, String)>[
    ('day', GallerySize.desktop, 1.0, 'en', 'matrix-chat-day-desktop-100-en'),
    ('day', GallerySize.desktop, 2.0, 'ar', 'matrix-chat-day-desktop-200-ar'),
    ('day', GallerySize.phone, 1.0, 'vi', 'matrix-chat-day-phone-100-vi'),
    ('day', GallerySize.phone, 2.0, 'en', 'matrix-chat-day-phone-200-en'),
    (
      'night',
      GallerySize.desktop,
      1.0,
      'ar',
      'matrix-chat-night-desktop-100-ar',
    ),
    (
      'night',
      GallerySize.desktop,
      2.0,
      'en',
      'matrix-chat-night-desktop-200-en',
    ),
    ('night', GallerySize.phone, 2.0, 'ar', 'matrix-chat-night-phone-200-ar'),
  ];
  for (final (theme, size, scale, locale, name) in pairwiseCore) {
    await g.shoot(
      name,
      size: size,
      textScale: scale,
      locale: locale,
      theme: theme,
    );
  }
  await g.shoot(
    'matrix-empty-day-phone-200-ar',
    size: GallerySize.phone,
    textScale: 2.0,
    locale: 'ar',
    theme: 'day',
    seed: false,
  );
  await g.shoot(
    'responsive-phone-landscape-keyboard',
    size: GallerySize.phoneLandscape,
    viewInsetBottom: 140,
    theme: 'day',
    prepare: (s) async {
      final feedHeight = s.tester.getSize(find.byType(FolioMessageFeed)).height;
      expect(feedHeight, greaterThanOrEqualTo(110));
    },
  );
  await g.shoot(
    'responsive-narrow-desktop-600',
    size: GallerySize.compactDesktop,
    theme: 'day',
    fixtures: seedStressFixtures,
    prepare: _openLongChat,
  );
}

Future<void> _shootShellStates(GalleryShooter g, int now) async {
  await g.shoot('shell-first-run', connected: false, theme: 'day');
  await g.shoot(
    'shell-chat-rich-table-math-mermaid',
    theme: 'deep_sepia',
    prepare: (s) => s.ctrl.selectThread('t-rich'),
  );
  await g.shoot(
    'shell-chat-sources-and-attachments',
    theme: 'day',
    prepare: (s) => _prepareSourcesAndAttachments(s, now),
  );
  await g.shoot(
    'shell-streaming-with-queue',
    theme: 'deep_sepia',
    settle: false,
    prepare: _prepareStreamingQueue,
  );
  await g.shoot(
    'shell-tool-approval',
    settle: false,
    prepare: (s) => s.emit(const <BistreEvent>[
      RunStartedEvent(threadId: 't-1', nodeId: 'live'),
      ToolApprovalRequestedEvent(
        threadId: 't-1',
        runId: 'run-7',
        callId: 'call_0',
        toolName: 'edit',
        argumentsJson: '{"path":"crates/bistre-storage/src/wal.rs","old":"synchronous = FULL","new":"synchronous = NORMAL"}',
        riskTier: 'tier1_reversible_edit',
      ),
    ]),
  );
  await g.shoot(
    'shell-retry-backoff',
    theme: 'night',
    prepare: (s) => s.emit(const <BistreEvent>[
      DiagnosticRaisedEvent(
        key: 'diag.run.backoff_waiting',
        detailCode:
            'retry_in_ms=12000;attempt=2;reason=diag.provider.rate_limited',
      ),
    ]),
  );
  await g.shoot(
    'shell-error-spending-limit',
    theme: 'pure_black',
    prepare: (s) => s.emit(const <BistreEvent>[
      DiagnosticRaisedEvent(key: 'diag.wallet.ceiling_exceeded'),
    ]),
  );
}

Future<void> _shootPopovers(GalleryShooter g) async {
  await g.shoot(
    'popover-composer-tools-desktop-600h',
    size: GallerySize.desktop600,
    prepare: (s) async {
      await s.tap(find.byType(ComposerAddControl));
      await s.tap(find.byKey(const Key('composer_add_tools')));
    },
  );
  await g.shoot(
    'popover-composer-tools-phone',
    size: GallerySize.phone,
    prepare: (s) async {
      await s.openComposerTray();
      await s.tap(find.byType(ComposerAddControl));
      await s.tap(find.byKey(const Key('composer_add_tools')));
    },
  );
  await g.shoot(
    'popover-model-picker-desktop-200',
    textScale: 2.0,
    fixtures: seedExtraGalleryProviders,
    prepare: (s) => s.tap(find.byKey(const Key('composer_model_switcher'))),
  );
  await g.shoot(
    'popover-model-picker-phone-200',
    size: GallerySize.phone,
    textScale: 2.0,
    fixtures: seedExtraGalleryProviders,
    prepare: (s) async {
      await s.openComposerTray();
      await s.tap(find.byKey(const Key('composer_model_switcher')));
    },
  );
  await g.shoot(
    'popover-thinking-context-deep-sepia-200',
    theme: 'deep_sepia',
    textScale: 2.0,
    fixtures: seedContextAndSkills,
    prepare: (s) async => s.ctrl.memoryCronController
        .refreshMemorySkillsAndCron()
        .then((_) => s.tap(find.byType(ContextGaugeRing))),
  );
  await g.shoot(
    'overlay-command-palette-desktop',
    prepare: (s) async => s.ctrl.toggleCommandPalette(),
  );
}

Future<void> _shootStress(GalleryShooter g) async {
  await g.shoot(
    'stress-long-strings-phone-200',
    size: GallerySize.phone,
    textScale: 2.0,
    fixtures: seedStressFixtures,
    prepare: _openLongChat,
  );
}

Future<void> _shootCompositeSheets(
  WidgetTester tester,
  GalleryShooter g,
) async {
  final l10n = loadDiskCatalogs();
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-icons-and-split-diff.png',
    const Size(1160, 620),
    BistreThemeData.warmDark,
    _buildIconsAndDiffSheet(),
    afterPump: () async {
      await tester.tap(find.textContaining('process_util.rs').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.t(L10nKey.toolDiffSplit)));
      await tester.pumpAndSettle();
    },
  );
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-high-contrast-4-presets.png',
    const Size(1280, 760),
    BistreThemeData.warmSepia,
    buildHighContrastGrid(),
  );
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-syntax-presets.png',
    const Size(1280, 760),
    BistreThemeData.warmDark,
    buildFourPresetsSyntaxGrid(),
  );
  await _shootAsidesSheet(tester, l10n, g);
  await _shootSettingsControlsSheet(tester, l10n, g);
}

Future<void> _shootAsidesSheet(
  WidgetTester tester,
  BistreLocalizationController l10n,
  GalleryShooter g,
) async {
  final (ctrl, gw, _) = await bootGalleryController();
  ctrl.session.chatState
    ..sideQuestion = 'Why keep WAL synchronous = FULL?'
    ..sideAnswer = 'FULL prevents silent frame loss on abrupt OS power loss while keeping warm readers lock-free.';
  ctrl.media
    ..liveVoiceSessionId = 'lv-1'
    ..liveVoiceTranscript = 'Checking WAL checkpoints';
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-asides-and-overlays.png',
    const Size(1360, 1020),
    BistreThemeData.warmSepia,
    buildAsidesSheet(ctrl),
    afterPump: () async {
      final tap = find.descendant(
        of: find.byType(InlineSourcesDrawer),
        matching: find.byType(GestureDetector),
      );
      if (tap.evaluate().isNotEmpty) {
        await tester.tap(tap.first);
        await tester.pump(const Duration(milliseconds: 250));
      }
    },
    settle: false,
  );
  ctrl.dispose();
  await gw.shutdown();
}

Future<void> _shootSettingsControlsSheet(
  WidgetTester tester,
  BistreLocalizationController l10n,
  GalleryShooter g,
) async {
  final (ctrl, gw, _) = await bootGalleryController();
  final headersCtrl = TextEditingController(text: '{"X-Trace":"bistre"}');
  final bodyCtrl = TextEditingController(text: '{"temperature":0.4}');
  final modelCtrl = TextEditingController(text: kTestChatModel);
  final headersFocus = FocusNode();
  final bodyFocus = FocusNode();
  final modelFocus = FocusNode();
  final navKey = GlobalKey<NavigatorState>();
  await runGallerySheet(
    tester,
    l10n,
    g.outDir,
    g.written,
    g.problems,
    'sheet-settings-pickers-subpages-modals.png',
    const Size(1380, 960),
    BistreThemeData.warmSepia,
    buildSettingsControlsSheet(
      ctrl: ctrl,
      headersCtrl: headersCtrl,
      bodyCtrl: bodyCtrl,
      modelCtrl: modelCtrl,
      headersFocus: headersFocus,
      bodyFocus: bodyFocus,
      modelFocus: modelFocus,
      navKey: navKey,
    ),
    afterPump: () async {
      final ctx = navKey.currentContext;
      if (ctx != null) {
        showAndroidTermuxSetupModal(ctx, controller: ctrl).ignore();
        await tester.pumpAndSettle();
      }
      final tap = find.descendant(
        of: find.byType(AppearanceThemeCustomizer),
        matching: find.byType(GestureDetector),
      );
      if (tap.evaluate().isNotEmpty) {
        await tester.tap(tap.first);
        await tester.pumpAndSettle();
      }
    },
  );
  headersCtrl.dispose();
  bodyCtrl.dispose();
  modelCtrl.dispose();
  headersFocus.dispose();
  bodyFocus.dispose();
  modelFocus.dispose();
  ctrl.dispose();
  await gw.shutdown();
}

Future<void> _openLongChat(GalleryScene s) async {
  await s.ctrl.applySettingMutation(
    const EngineSettingMutation.textValue('active_provider_id', 'fireworks'),
    quiet: true,
  );
  await s.ctrl.applySettingMutation(
    const EngineSettingMutation.textValue('active_model_id', kLongModelId),
    quiet: true,
  );
  await s.ctrl.selectThread('t-long');
  await s.tester.pumpAndSettle();
}

const String _kTracePngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAGAAAABgCAYAAADimHc4AAABRElEQVR42u3asRXCIBSGUcZwOUdxBSfIfPY2tjpAmsQAjwe3+Bb4LyeeSMrn/foqrmIEAAAEAIAAABAAAAIAQAAACAAAAQAgAAAEAIAAABAAAAIAYLa2+20XgMDxe0IU458LQDBAbYhi/P2oPUEAHBiwJUQx/vHhWkAAuPD4ABA4fq33iOLR40142fGXBvBfkNO/LoB/Q53+NQBGH39qgAzjLwXgRszpXxfAnbDTvwZAtvHDAFoNlW387gAtr/Yyjt8VoOXld8ZHT1eAK18f/HNn68u4k1d2V0Ayn/6mALUfKVEfTqUEqDUQgKDhR/2OMyWAF64OALOdyjQAhh8UwLCNAZz8QADDBwIYf0AAIwYBGM+NGAABACAAAAQAgBoDbM+HTgZgJgD5DQAgAAAEAIAAABAAAAIAQAAACAAAAQAgAOn6AddIg3yCRFhCAAAAAElFTkSuQmCC';

Future<void> _prepareSourcesAndAttachments(GalleryScene s, int now) async {
  final blobRoot = Directory.systemTemp.createTempSync('bistre_gallery_blobs_');
  addTearDown(() {
    if (blobRoot.existsSync()) blobRoot.deleteSync(recursive: true);
  });
  final traceFile = File('${blobRoot.path}/blobs/trace.png')
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(base64Decode(_kTracePngBase64));
  s.ctrl.catalog.storageStats = null;
  s.ctrl.session.bootDataDir = blobRoot.path;
  s.gw
    ..grounding['t-1'] = const <EngineGroundingSource>[
      EngineGroundingSource(
        nodeId: 'n-2b',
        url: 'https://sqlite.org/wal.html',
        title: 'Write-Ahead Logging',
        citedText: 'A checkpoint can run concurrently with readers.',
      ),
      EngineGroundingSource(
        nodeId: 'n-2b',
        url: 'https://sqlite.org/pragma.html#pragma_wal_checkpoint',
        title: 'PRAGMA wal_checkpoint',
      ),
    ]
    ..addSeedNode(
      EngineNode(
        id: 'n-3',
        threadId: 't-1',
        parentId: 'n-2b',
        role: 'user',
        content: 'Here is our current schema and the trace from last night.',
        createdAtMs: now - 50000,
        attachments: const <EngineNodeAttachment>[
          EngineNodeAttachment(
            name: 'schema.sql',
            mimeType: 'text/plain',
            sizeBytes: 4120,
            blobRelPath: 'blobs/schema.sql',
          ),
          EngineNodeAttachment(
            name: 'checkpoint-trace.png',
            mimeType: 'image/png',
            sizeBytes: 182334,
            blobRelPath: 'blobs/trace.png',
          ),
        ],
      ),
    );
  await s.ctrl.selectThread('t-2');
  await s.ctrl.selectThread('t-1');
  await s.tester.pumpAndSettle();
  final thumbCtx = s.tester.element(find.byType(SentPictureThumb));
  await s.tester.runAsync(() async {
    await FileStat.stat(traceFile.path);
    await precacheImage(
      ResizeImage(
        FileImage(traceFile),
        width: kSentThumbDecodePx,
        height: kSentThumbDecodePx,
        policy: ResizeImagePolicy.fit,
      ),
      thumbCtx,
    );
  });
  await s.tester.pumpAndSettle();
}

Future<void> _prepareStreamingQueue(GalleryScene s) async {
  s.ctrl.attachmentController.addAttachment(
    const ComposerAttachment(
      id: 'a1',
      name: 'wal-bench.csv',
      mimeType: 'text/csv',
      path: '/tmp/wal-bench.csv',
      sizeBytes: 20480,
    ),
  );
  await s.emit(const <BistreEvent>[
    RunStartedEvent(threadId: 't-1', nodeId: 'live'),
    ThinkingDeltaEvent(
      threadId: 't-1',
      nodeId: 'live',
      delta: 'Compare checkpoint modes under 8 concurrent readers.',
    ),
    ToolExecutionUpdatedEvent(
      threadId: 't-1',
      runId: 'run-1',
      callId: 'c1',
      toolName: 'read',
      riskTier: 'tier0_read_only',
      status: 'completed',
      summary: 'read crates/bistre-storage/src/wal.rs',
      outputText: '212 lines',
    ),
    ToolExecutionUpdatedEvent(
      threadId: 't-1',
      runId: 'run-1',
      callId: 'c2',
      toolName: 'shell',
      riskTier: 'tier2_side_effect',
      status: 'running',
      summary: 'cargo bench -p bistre-storage wal_checkpoint',
      outputText: '',
    ),
    DeltaBatchEvent(
      threadId: 't-1',
      nodeId: 'live',
      textDelta: 'Running the checkpoint benchmark now. Early numbers show',
    ),
    SteeringQueueChangedEvent(threadId: 't-1', pendingCount: 2),
  ]);
}

Widget _buildIconsAndDiffSheet() => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: [
    for (final size in const <double>[22, 12])
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final icon in BistreUiIcon.values)
              BistreIcon(
                icon,
                size: size,
                color: BistreThemeData.warmDark.inkPrimary,
              ),
          ],
        ),
      ),
    Expanded(
      child: BistreTheme(
        data: BistreThemeData.warmSepia,
        child: ColoredBox(
          color: BistreThemeData.warmSepia.bgCanvas,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: UnifiedThinkingToolDrawer(
              autoCollapse: false,
              onCopyCode: (_) {},
              onApproveOnce: (_) {},
              onDeny: (_) {},
              steps: const <TurnTimelineStep>[
                ToolTimelineStep(
                  entry: ToolActivityEntry(
                    id: 'gallery-edit',
                    toolName: 'edit',
                    summary: 'edit crates/bistre-core/src/process_util.rs',
                    status: 'awaiting_approval',
                    riskTier: 'tier1_reversible_edit',
                    diffText:
                        '--- a/process_util.rs\n+++ b/process_util.rs\n@@ -12,6 +12,7 @@\n'
                        ' pub async fn run_bounded(mut cmd: Command, timeout: Duration) {\n'
                        '-    let child = cmd.spawn()?;\n+    let (mut child, containment) = spawn_contained(&mut cmd)?;\n'
                        '     let pid = child.id();\n+    containment.kill_tree();\n }',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  ],
);
