import 'dart:typed_data' show Uint8List;

import 'package:bistre_app/bridge/display_frame.dart';
import 'package:bistre_app/bridge/engine_render_projection.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_frame_cache.dart';
import 'package:bistre_app/platform/host_memory.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
