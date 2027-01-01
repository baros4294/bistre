/// Parallel Linux gallery golden shard 1: pairwise core matrix, shell states,
/// and global 1:1 baseline bijection (`just test-goldens`).
@Tags(<String>['gallery'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/feed/sent_picture_thumb.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_manifest.dart';
import 'support/gallery_harness.dart';
import 'support/gallery_scenes.dart';

void main() {
  testWidgets('gallery core: pairwise matrix, shell states, global bijection', (
    tester,
  ) async {
    await loadBundledFonts();
    resetGalleryView(tester);
    final g = GalleryShooter(tester);
    final now = galleryClock().millisecondsSinceEpoch;

    await _shootPairwiseCore(g);
    await _shootShellStates(g, now);

    verifyGalleryShard(g, 'core', checkGlobalBijection: true);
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
    prepare: openLongChatScene,
  );
}

Future<void> _shootShellStates(GalleryShooter g, int now) async {
  await g.shoot('shell-first-run', connected: false, theme: 'day');
  await g.shoot(
    'shell-chat-rich-table-math-mermaid',
    theme: 'sepia',
    prepare: (s) => s.ctrl.threadController.selectThread('t-rich'),
  );
  await g.shoot(
    'shell-chat-sources-and-attachments',
    theme: 'day',
    prepare: (s) => _prepareSourcesAndAttachments(s, now),
  );
  await g.shoot(
    'shell-streaming-with-queue',
    theme: 'sepia',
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
  await s.ctrl.threadController.selectThread('t-2');
  await s.ctrl.threadController.selectThread('t-1');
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
