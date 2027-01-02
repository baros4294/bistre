import 'dart:typed_data' show Uint8List;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_frame_cache.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/recording_stub_gateway.dart';

DisplayFrame _stubFrame(String text) => DisplayFrame(
  frameSeq: 0,
  blocks: <DisplayBlock>[
    ParagraphDisplayBlock(
      id: 'p0',
      plain: text,
      runs: <DisplayRun>[DisplayRun(kind: DisplayRunKind.text, text: text)],
    ),
  ],
);

void main() {
  setUp(() {
    MarkdownFrameCache.clear();
    MarkdownFrameCache.debugDecodeOverride = null;
    MarkdownFrameCache.debugProjectOverride = null;
  });

  tearDown(() {
    MarkdownFrameCache.debugDecodeOverride = null;
    MarkdownFrameCache.debugProjectOverride = null;
    MarkdownFrameCache.clear();
  });

  test('MarkdownFrameCache stages raw displayFrameBin lazily', () {
    var decodeCalls = 0;
    var projectCalls = 0;
    MarkdownFrameCache.debugDecodeOverride = (bytes) {
      decodeCalls++;
      return _stubFrame('decoded-${bytes.length}');
    };
    MarkdownFrameCache.debugProjectOverride = (source) {
      projectCalls++;
      return _stubFrame('projected-$source');
    };

    final rowA = EngineRenderRow(
      key: 'row-a',
      kind: 'assistant_turn',
      body: 'Hello alpha',
      displayFrameBin: Uint8List.fromList(<int>[1, 2, 3, 4]),
    );
    final rowB = EngineRenderRow(
      key: 'row-b',
      kind: 'assistant_turn',
      body: 'Hello beta',
      displayFrameBin: Uint8List.fromList(<int>[5, 6, 7]),
    );
    final proj = EngineRenderProjection(
      threadId: 'thread-1',
      rows: <EngineRenderRow>[rowA, rowB],
    );

    MarkdownFrameCache.hydrateFromProjection(proj);
    expect(decodeCalls, 0);
    expect(projectCalls, 0);
    expect(rowA.displayFrameBin, isNull);
    expect(rowB.displayFrameBin, isNull);
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 2);
    expect(MarkdownFrameCache.debugFrameCacheLength, 0);

    final resolvedA = MarkdownFrameCache.resolve('Hello alpha');
    expect(decodeCalls, 1);
    expect(projectCalls, 0);
    expect(
      (resolvedA.blocks.single as ParagraphDisplayBlock).plain,
      'decoded-4',
    );
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);
    expect(MarkdownFrameCache.debugFrameCacheLength, 1);

    // Second resolve hits decoded frame LRU without re-decoding or FFI.
    final resolvedA2 = MarkdownFrameCache.resolve('Hello alpha');
    expect(identical(resolvedA, resolvedA2), isTrue);
    expect(decodeCalls, 1);
    expect(projectCalls, 0);

    // Unstaged row falls back to projectDisplayFrame.
    final uncached = MarkdownFrameCache.resolve('Hello gamma');
    expect(projectCalls, 1);
    expect(
      (uncached.blocks.single as ParagraphDisplayBlock).plain,
      'projected-Hello gamma',
    );
  });

  test('MarkdownFrameCache falls back on invalid staged bytes', () {
    var decodeCalls = 0;
    var projectCalls = 0;
    MarkdownFrameCache.debugDecodeOverride = (_) {
      decodeCalls++;
      throw const FormatException('corrupt frame');
    };
    MarkdownFrameCache.debugProjectOverride = (source) {
      projectCalls++;
      return _stubFrame('fallback-$source');
    };

    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(
        threadId: 't-corrupt',
        rows: <EngineRenderRow>[
          EngineRenderRow(
            key: 'row-bad',
            kind: 'assistant_turn',
            body: 'Corrupt body',
            displayFrameBin: Uint8List.fromList(<int>[0xFF]),
          ),
        ],
      ),
    );
    expect(decodeCalls, 0);
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);

    final frame = MarkdownFrameCache.resolve('Corrupt body');
    expect(decodeCalls, 1);
    expect(projectCalls, 1);
    expect(
      (frame.blocks.single as ParagraphDisplayBlock).plain,
      'fallback-Corrupt body',
    );
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 0);
    expect(MarkdownFrameCache.debugFrameCacheLength, 1);
  });

  test('MarkdownFrameCache clears staged bytes on thread switch', () {
    var decodeCalls = 0;
    MarkdownFrameCache.debugDecodeOverride = (bytes) {
      decodeCalls++;
      return _stubFrame('decoded-${bytes.first}');
    };
    MarkdownFrameCache.debugProjectOverride = (s) => _stubFrame('ffi-$s');

    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(
        threadId: 't-1',
        rows: <EngineRenderRow>[
          EngineRenderRow(
            key: 'r1',
            kind: 'assistant_turn',
            body: 'Thread one row',
            displayFrameBin: Uint8List.fromList(<int>[11]),
          ),
        ],
      ),
    );
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);

    MarkdownFolioView.clearParseCache();
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 0);

    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(
        threadId: 't-2',
        rows: <EngineRenderRow>[
          EngineRenderRow(
            key: 'r2',
            kind: 'assistant_turn',
            body: 'Thread two row',
            displayFrameBin: Uint8List.fromList(<int>[22]),
          ),
        ],
      ),
    );
    expect(decodeCalls, 0);
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);

    final frame = MarkdownFrameCache.resolve('Thread two row');
    expect(decodeCalls, 1);
    expect((frame.blocks.single as ParagraphDisplayBlock).plain, 'decoded-22');
  });

  test('IdleMemoryManager.clearTransientCaches evicts staged raw frames', () {
    final row = EngineRenderRow(
      key: 'row-idle',
      kind: 'assistant_turn',
      body: 'Idle eviction body',
      displayFrameBin: Uint8List.fromList(<int>[9, 8, 7, 6]),
    );
    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(threadId: 't-idle', rows: <EngineRenderRow>[row]),
    );
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);
    expect(MarkdownFrameCache.debugRawFrameCacheBytes, greaterThan(0));

    IdleMemoryManager.instance.clearTransientCaches();
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 0);
    expect(MarkdownFrameCache.debugRawFrameCacheBytes, 0);
    expect(MarkdownFrameCache.debugFrameCacheLength, 0);
  });

  test('MarkdownFrameCache charges incremental binary payload bytes', () {
    final payload = Uint8List(128);
    final row = EngineRenderRow(
      key: 'row-bytes',
      kind: 'assistant_turn',
      body: 'x' * 2000,
      displayFrameBin: payload,
    );
    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(threadId: 't-bytes', rows: <EngineRenderRow>[row]),
    );
    expect(row.displayFrameBin, isNull);
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);
    expect(MarkdownFrameCache.debugRawFrameCacheBytes, payload.length + 64);
  });

  test('MarkdownFrameCache stages newest rows first within byte budget', () {
    var decodeCalls = 0;
    var projectCalls = 0;
    MarkdownFrameCache.debugDecodeOverride = (bytes) {
      decodeCalls++;
      return _stubFrame('decoded-${bytes.first}');
    };
    MarkdownFrameCache.debugProjectOverride = (source) {
      projectCalls++;
      return _stubFrame('ffi-$source');
    };

    const payloadLen = 32 * 1024 - 64;
    final rows = List<EngineRenderRow>.generate(6, (i) {
      final bytes = Uint8List(payloadLen)..[0] = i;
      return EngineRenderRow(
        key: 'row-$i',
        kind: 'assistant_turn',
        body: 'Row body $i',
        displayFrameBin: bytes,
      );
    });
    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(threadId: 't-byte-cap', rows: rows),
    );

    for (final row in rows) {
      expect(row.displayFrameBin, isNull);
    }
    expect(MarkdownFrameCache.debugRawFrameCacheLength, 4);
    expect(
      MarkdownFrameCache.debugRawFrameCacheBytes,
      MarkdownFrameCache.kMaxRawCacheBytes,
    );

    for (var i = 5; i >= 2; i--) {
      final frame = MarkdownFrameCache.resolve('Row body $i');
      expect(
        (frame.blocks.single as ParagraphDisplayBlock).plain,
        'decoded-$i',
      );
    }
    expect(decodeCalls, 4);
    expect(projectCalls, 0);

    MarkdownFrameCache.resolve('Row body 1');
    expect(projectCalls, 1);
  });

  test('MarkdownFrameCache caps staged rows at kMaxRawCacheEntries', () {
    var decodeCalls = 0;
    var projectCalls = 0;
    MarkdownFrameCache.debugDecodeOverride = (bytes) {
      decodeCalls++;
      return _stubFrame('decoded-${bytes.first}');
    };
    MarkdownFrameCache.debugProjectOverride = (source) {
      projectCalls++;
      return _stubFrame('ffi-$source');
    };

    const totalRows = MarkdownFrameCache.kMaxRawCacheEntries + 12;
    final rows = List<EngineRenderRow>.generate(totalRows, (i) {
      final bytes = Uint8List(16)..[0] = i;
      return EngineRenderRow(
        key: 'entry-$i',
        kind: 'assistant_turn',
        body: 'Entry body $i',
        displayFrameBin: bytes,
      );
    });
    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(threadId: 't-entry-cap', rows: rows),
    );

    expect(rows.every((r) => r.displayFrameBin == null), isTrue);
    expect(
      MarkdownFrameCache.debugRawFrameCacheLength,
      MarkdownFrameCache.kMaxRawCacheEntries,
    );
    expect(
      MarkdownFrameCache.debugRawFrameCacheBytes,
      MarkdownFrameCache.kMaxRawCacheEntries * (16 + 64),
    );

    final newest = MarkdownFrameCache.resolve('Entry body ${totalRows - 1}');
    final boundary = MarkdownFrameCache.resolve('Entry body 12');
    expect(
      (newest.blocks.single as ParagraphDisplayBlock).plain,
      'decoded-${totalRows - 1}',
    );
    expect(
      (boundary.blocks.single as ParagraphDisplayBlock).plain,
      'decoded-12',
    );
    expect(decodeCalls, 2);
    expect(projectCalls, 0);

    MarkdownFrameCache.resolve('Entry body 11');
    expect(projectCalls, 1);
  });

  test(
    'Thread switches retain hydrated raw frames across A B A toggles',
    () async {
      var decodeCalls = 0;
      var projectCalls = 0;
      MarkdownFrameCache.debugDecodeOverride = (bytes) {
        decodeCalls++;
        return _stubFrame('decoded-${bytes.first}');
      };
      MarkdownFrameCache.debugProjectOverride = (source) {
        projectCalls++;
        return _stubFrame('ffi-$source');
      };

      final gw = RecordingStubGateway();
      final controller = FolioController(
        gateway: gw,
        defaultThreadTitle: 'New chat',
      );
      addTearDown(controller.dispose);
      addTearDown(gw.closeEvents);

      final threadA = gw.seedThread(title: 'Alpha');
      final threadB = gw.seedThread(title: 'Beta');
      gw.on<EngineThreadSnapshot>('loadThreadSnapshot', (call) {
        final req = call.arg(0)! as EngineThreadSnapshotRequest;
        final isA = req.threadId == threadA.id;
        return EngineThreadSnapshot(
          threadId: req.threadId,
          renderProjection: EngineRenderProjection(
            threadId: req.threadId,
            rows: <EngineRenderRow>[
              EngineRenderRow(
                key: isA ? 'row-a' : 'row-b',
                kind: 'assistant_turn',
                nodeId: isA ? 'node-a' : 'node-b',
                body: isA ? 'Alpha body' : 'Beta body',
                displayFrameBin: Uint8List.fromList(<int>[isA ? 11 : 22, 1, 2]),
              ),
            ],
          ),
        );
      });

      await controller.threadActivationController.activateThread(threadA);
      expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);
      final frameA1 = MarkdownFrameCache.resolve('Alpha body');
      expect(
        (frameA1.blocks.single as ParagraphDisplayBlock).plain,
        'decoded-11',
      );
      expect(decodeCalls, 1);
      expect(projectCalls, 0);

      await controller.threadActivationController.activateThread(threadB);
      expect(MarkdownFrameCache.debugRawFrameCacheLength, 1);
      expect(MarkdownFrameCache.debugFrameCacheLength, 1);
      final frameB = MarkdownFrameCache.resolve('Beta body');
      expect(
        (frameB.blocks.single as ParagraphDisplayBlock).plain,
        'decoded-22',
      );
      expect(decodeCalls, 2);
      expect(projectCalls, 0);

      await controller.threadActivationController.activateThread(threadA);
      final frameA2 = MarkdownFrameCache.resolve('Alpha body');
      expect(identical(frameA1, frameA2), isTrue);
      expect(decodeCalls, 2);
      expect(projectCalls, 0);
      expect(
        IdleMemoryManager.instance.transientCacheBytes,
        lessThanOrEqualTo(kTransientCachePoolMaxBytes),
      );
    },
  );

  test('MarkdownFrameCache stages compact owned displayFrameBin buffers', () {
    final stagedDecoded = <Uint8List>[];
    MarkdownFrameCache.debugDecodeOverride = (bytes) {
      stagedDecoded.add(bytes);
      return _stubFrame('decoded-${bytes.length}');
    };

    final largeSnapshot = Uint8List(64 * 1024);
    for (var i = 0; i < 12; i++) {
      largeSnapshot[i] = i + 1;
    }

    // SublistView backed by a 64 KiB buffer is copied into a compact owned buffer on hydrate.
    final directView = Uint8List.sublistView(largeSnapshot, 0, 12);
    expect(directView.buffer.lengthInBytes, greaterThan(directView.length));
    MarkdownFrameCache.hydrateFromProjection(
      EngineRenderProjection(
        threadId: 't-view',
        rows: <EngineRenderRow>[
          EngineRenderRow(
            key: 'row-view',
            kind: 'assistant_turn',
            body: 'Direct view body',
            displayFrameBin: directView,
          ),
        ],
      ),
    );
    MarkdownFrameCache.resolve('Direct view body');
    expect(stagedDecoded, hasLength(1));
    expect(
      stagedDecoded.single.buffer.lengthInBytes,
      stagedDecoded.single.lengthInBytes,
    );
    expect(stagedDecoded.single, directView);
  });
}
