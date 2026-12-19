@Tags(<String>['gallery'])
library;

import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/composer/composer_tools_control.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';

/// Maximum committed Linux baselines permitted under the lean pairwise budget.
const int kMaxGalleryBaselines = 40;

void main() {
  testWidgets('gallery: 2-way pairwise covering matrix and golden bijection', (
    tester,
  ) async {
    await loadBundledFonts();
    resetGalleryView(tester);
    final g = GalleryShooter(tester);
    final now = galleryClock().millisecondsSinceEpoch;

    // 1. Core 2-way orthogonal covering array (theme x layout x scale x locale) + accents (12).
    const pairwiseCore = <(String, Size, double, String, String)>[
      ('day', GallerySize.desktop, 1.0, 'en', 'matrix-chat-day-desktop-100-en'),
      ('day', GallerySize.phone, 1.0, 'en', 'matrix-chat-day-phone-100-en'),
      ('day', GallerySize.desktop, 2.0, 'ar', 'matrix-chat-day-desktop-200-ar'),
      ('day', GallerySize.phone, 2.0, 'en', 'matrix-chat-day-phone-200-en'),
      (
        'night',
        GallerySize.desktop,
        1.0,
        'ar',
        'matrix-chat-night-desktop-100-ar',
      ),
      ('night', GallerySize.phone, 1.0, 'en', 'matrix-chat-night-phone-100-en'),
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
      'matrix-chat-day-phone-100-vi',
      size: GallerySize.phone,
      locale: 'vi',
    );
    await g.shoot('matrix-chat-preset-pure_black', theme: 'pure_black');
    await g.shoot(
      'matrix-empty-day-phone-200-ar',
      size: GallerySize.phone,
      textScale: 2.0,
      locale: 'ar',
      theme: 'day',
      seed: false,
    );
    await g.shoot(
      'matrix-settings-appearance-day-phone-200-en',
      size: GallerySize.phone,
      textScale: 2.0,
      theme: 'day',
      prepare: (s) async {
        s.ctrl.openSettings(SettingsTab.appearance);
        await s.tester.pumpAndSettle();
      },
    );

    // 2. Shell states (11).
    await g.shoot('shell-first-run', connected: false);
    await g.shoot('shell-chat-dense');
    await g.shoot(
      'shell-chat-rich-table-math-mermaid',
      prepare: (s) => s.ctrl.selectThread('t-rich'),
    );
    await g.shoot(
      'shell-chat-sources-and-attachments',
      prepare: (s) => _prepareSourcesAndAttachments(s, now),
    );
    await g.shoot(
      'shell-streaming-with-queue',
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
      prepare: (s) => s.emit(const <BistreEvent>[
        DiagnosticRaisedEvent(key: 'diag.wallet.ceiling_exceeded'),
      ]),
    );
    await g.shoot(
      'shell-sidebar-projects-phone-ar-200',
      size: GallerySize.phone,
      textScale: 2.0,
      locale: 'ar',
      fixtures: (gw) => gw.seedProject(),
      prepare: (s) => s.openPhoneDrawer(),
    );
    await g.shoot(
      'shell-tabs-open',
      size: GallerySize.wide,
      prepare: (s) async {
        await s.ctrl.selectThread('t-2');
        await s.ctrl.selectThread('t-rich');
        await s.ctrl.selectThread('t-1');
        await s.tester.pumpAndSettle();
      },
    );
    await g.shoot(
      'shell-inspector',
      prepare: (s) async => s.ctrl.toggleInspector(),
    );

    // 3. Overlays (5).
    await g.shoot(
      'overlay-model-picker-desktop',
      prepare: (s) => s.tap(
        find.text(
          s.t(L10nKey.shellModelOnProvider, const <String, Object?>{
            'model': 'gpt-4.1',
            'provider': 'OpenAI',
          }),
        ),
      ),
    );
    await g.shoot(
      'overlay-composer-tools-phone',
      size: GallerySize.phone,
      prepare: (s) async {
        await s.openComposerTray();
        await s.tap(find.byType(ComposerToolsControl));
      },
    );
    await g.shoot(
      'overlay-context-breakdown-desktop',
      prepare: (s) => s.tap(find.byType(ContextGaugeRing)),
    );
    await g.shoot(
      'overlay-command-palette-desktop',
      prepare: (s) async => s.ctrl.toggleCommandPalette(),
    );
    await g.shoot(
      'overlay-phone-composer-tray',
      size: GallerySize.phone,
      prepare: (s) => s.openComposerTray(),
    );

    // 4. Settings (5).
    await g.shoot(
      'settings-providers',
      prepare: (s) => _openTab(s, SettingsTab.providers),
    );
    await g.shoot(
      'settings-agent',
      prepare: (s) async {
        await s.ctrl.setWorkspaceRootPath('/workspace/bistre');
        await s.ctrl.refreshMemorySkillsAndCron();
        await _openTab(s, SettingsTab.agent);
      },
    );
    await g.shoot(
      'settings-trust-capped',
      prepare: (s) async {
        await s.ctrl.updateSettings(
          s.ctrl.settings.copyWith(walletDailyCeilingMicros: 5000000),
          quiet: true,
        );
        await _openTab(s, SettingsTab.trust);
      },
    );
    await g.shoot(
      'settings-projects-editor-phone-ar-200',
      size: GallerySize.phone,
      textScale: 2.0,
      locale: 'ar',
      fixtures: (gw) => gw.seedProject(),
      prepare: (s) async {
        s.ctrl.openProjectEditor('p-novel');
        await s.tester.pumpAndSettle();
      },
    );
    await g.shoot(
      'settings-phone-list',
      size: GallerySize.phone,
      prepare: (s) async {
        s.ctrl.openSettings();
        await s.tester.pumpAndSettle();
      },
    );

    // 5. Stress fixtures (3).
    await g.shoot(
      'stress-long-strings-narrow-split',
      size: GallerySize.narrowSplit,
      fixtures: seedStressFixtures,
      prepare: _openLongChat,
    );
    await g.shoot(
      'stress-long-strings-phone-200',
      size: GallerySize.phone,
      textScale: 2.0,
      fixtures: seedStressFixtures,
      prepare: _openLongChat,
    );
    await g.shoot(
      'stress-arabic-ui-english-chat',
      locale: 'ar',
      fixtures: seedStressFixtures,
      prepare: (s) => s.ctrl.selectThread('t-long'),
    );

    // 6. Focused widget review sheets (2).
    g.written.addAll(await shootGalleryWidgetSheets(tester, g.outDir));

    // 7. Verify zero layout errors and exact 1:1 bijection against committed Linux baselines.
    g.verify();
    expect(g.written.length, lessThanOrEqualTo(kMaxGalleryBaselines));
    expect(kPendingV250PairwiseHooks, hasLength(22));
    final goldenDir = Directory('test/goldens/linux');
    final committed = goldenDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.png'))
        .map((f) => f.uri.pathSegments.last)
        .toSet();
    final rendered = g.written.toSet();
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

Future<void> _openTab(GalleryScene s, SettingsTab tab) async {
  s.ctrl.openSettings(tab);
  await s.tester.pumpAndSettle();
}

Future<void> _openLongChat(GalleryScene s) async {
  await s.ctrl.updateSettings(
    s.ctrl.settings.copyWith(
      activeProviderId: 'fireworks',
      activeModelId: kLongModelId,
    ),
    quiet: true,
  );
  await s.ctrl.selectThread('t-long');
  await s.tester.pumpAndSettle();
}

Future<void> _prepareSourcesAndAttachments(GalleryScene s, int now) async {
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
}

Future<void> _prepareStreamingQueue(GalleryScene s) async {
  s.ctrl.addAttachment(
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
