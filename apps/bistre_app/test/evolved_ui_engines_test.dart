import 'dart:ui' show Color;

import 'package:bistre_app/design/layout/fuzzy_search.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/feed/streaming_frame_scheduler.dart';
import 'package:bistre_app/features/chat/markdown/markdown_block_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/markdown/markdown_inline_parser.dart';
import 'package:bistre_app/features/chat/markdown/markdown_streaming.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AE-2 precomputed Sepia palettes & WCAG 2.1 contrast helper', () {
    test(
      '#8A8A8A custom canvas resolves light mode via WCAG luminance midpoint',
      () {
        final theme = BistreThemeData.resolve(
          isDark: true,
          customTheme: const BistreCustomThemeOverrides(bgCanvas: '#8A8A8A'),
        );
        expect(theme.isDark, isFalse);
        expect(
          BistreContrast.relativeLuminance(theme.bgCanvas.toARGB32()),
          greaterThanOrEqualTo(0.179),
        );
      },
    );

    test('all 9 precomputed presets satisfy WCAG 2.1 AA >= 4.5:1 on all 4 surfaces', () {
      for (final preset in BistreThemePreset.presets) {
        final t = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          accentPreset: 'preset',
        );
        final surfaces = <Color>[
          t.bgCanvas,
          t.bgSurface,
          t.bgElevated,
          Color.alphaBlend(t.hoverTint, t.bgSurface),
        ];
        for (final s in surfaces) {
          for (final ink in <Color>[
            t.inkPrimary,
            t.inkSecondary,
            t.inkMuted,
            t.accentWax,
            t.accentBrass,
            t.statusOk,
            t.statusWarn,
            t.statusErr,
          ]) {
            expect(
              BistreAccentOption.contrastRatio(ink, s),
              greaterThanOrEqualTo(4.5),
              reason: '${preset.id} WCAG 2.1 AA',
            );
          }
        }
        expect(
          BistreAccentOption.contrastRatio(t.onAccentWax, t.accentWax),
          greaterThanOrEqualTo(4.5),
          reason: '${preset.id} onAccentWax',
        );
      }
    });

    test(
      'custom hex accents satisfy WCAG 2.1 AA and derive distinct accentBrass',
      () {
        for (final hex in const <String>[
          '#3B82F6',
          '#D97706',
          '#EC4899',
          '#10B981',
        ]) {
          final t = BistreThemeData.resolve(
            isDark: false,
            accentPreset: 'custom',
            customAccentHex: hex,
          );
          expect(
            BistreAccentOption.contrastRatio(t.accentWax, t.bgCanvas),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            BistreAccentOption.contrastRatio(t.accentBrass, t.bgCanvas),
            greaterThanOrEqualTo(4.5),
          );
          expect(t.accentBrass, isNot(t.accentWax));
        }
      },
    );

    test(
      'dark_slate harmonizes codeCardSurface and defaults syntax to slate_dark',
      () {
        final t = BistreThemeData.resolve(isDark: true, themeId: 'dark_slate');
        expect(t.effectiveSyntaxThemeId, 'slate_dark');
        expect(t.codeCardSurface.toARGB32(), 0xFF151619);
      },
    );

    test('highContrast elevates inks to WCAG AAA, strengthens borders, and reduces effects', () {
      final t = BistreThemeData.resolve(isDark: true, highContrast: true);
      expect(t.reducedEffects, isTrue);
      expect(t.borderHairline.a, greaterThanOrEqualTo(0.65));
      expect(
        BistreAccentOption.contrastRatio(t.inkMuted, t.bgElevated),
        greaterThanOrEqualTo(7.0),
      );
    });
  });

  group('AE-3 streaming Markdown and scheduler', () {
    test(
      'incremental streaming AST matches one-shot full parse across archetypes',
      () {
        final traces = <String>[
          '# Title\n\nIntro paragraph with **bold** and `code`.\n\n```rust\nfn main() {\n    println!("hi");\n}\n```\n\nDone.',
          'List:\n\n- [x] first item\n- [ ] second item\n- third item\n- fourth item\n- fifth item',
          'Table:\n\n| Name | Score |\n| --- | ---: |\n| Alpha | 10 |\n| Beta | 20 |\n| Gamma | 30 |',
          '> First quote paragraph.\n>\n> Second quote paragraph.\n>\n> Third quote paragraph.',
          'Check [docs][ref] and math:\n\n\$\$E = mc^2\$\$\n\n[ref]: https://example.com "Docs"',
          '<details><summary>Open me</summary>\n\nHidden **body** paragraph.\n\n</details>',
        ];

        for (final full in traces) {
          MarkdownFolioView.debugClearParseCache();
          ParsedMarkdownDoc? lastDoc;
          for (var end = 7; end < full.length; end += 11) {
            lastDoc = MarkdownFolioView.debugParse(full.substring(0, end));
          }
          lastDoc = MarkdownFolioView.debugParse(full);
          final oneShot = parseMarkdownBlocksWithBoundary(full);
          expect(
            mdBlockListStructEqual(lastDoc.blocks, oneShot.blocks),
            isTrue,
            reason: 'Streaming AST mismatch for:\n$full',
          );
        }
      },
    );

    test('stabilizeTrailingBlocks constructs open MdMathBlock with latex and preserves MdTable.rawMarkdown', () {
      final mathStable = stabilizeTrailingBlocks(const <MdBlock>[
        MdParagraph(text: r'$$ E = mc^2'),
      ]);
      expect(mathStable.single, isA<MdMathBlock>());
      final mathBlock = mathStable.single as MdMathBlock;
      expect(mathBlock.latex, 'E = mc^2');
      expect(mathBlock.open, isTrue);

      MarkdownFolioView.debugClearParseCache();
      const tblFull =
          'Intro\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |\n| 5 | 6 |';
      final step1 = MarkdownFolioView.debugParse(
        'Intro\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |',
      );
      final step2 = MarkdownFolioView.debugParse(tblFull);
      expect(identical(step1.blocks.first, step2.blocks.first), isTrue);
      final tbl = step2.blocks.last as MdTable;
      expect(
        tbl.rawMarkdown,
        '| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |\n| 5 | 6 |',
      );
      expect(
        identical((step1.blocks.last as MdTable).rows.first, tbl.rows.first),
        isTrue,
      );
    });

    test('stabilizeStreamingTail guards currency and closes dangling inline syntax', () {
      expect(
        stabilizeStreamingTail(r'Cost is $12.50 today'),
        r'Cost is $12.50 today',
      );
      expect(stabilizeStreamingTail('Hello **world'), 'Hello **world**');
      expect(stabilizeStreamingTail('Inline `code'), 'Inline `code`');
      expect(stabilizeStreamingTail('See [Bistre](https://ex'), 'See Bistre');
    });

    test('StreamingFrameScheduler enforces 120 Hz pacing, UTF-16 safety, and final flush', () {
      final sched = StreamingFrameScheduler();
      expect(sched.onArrival(0, 100), isNull);
      final first = sched.onVsync(8.33);
      expect(first, isNotNull);
      expect(
        sched.onVsync(10.0),
        isNull,
      ); // Subframe blocked (< 8.33 ms * 0.94)
      final second = sched.onVsync(16.67);
      expect(second, greaterThan(first!));
      expect(sched.onArrival(20.0, 120, isFinal: true), 120);
      expect(sched.hasBacklog, isFalse);

      const emoji = 'Hi \u{1F600}!';
      expect(StreamingFrameScheduler.safeUtf16SliceEnd(emoji, 4), 5);
    });
  });

  group('CD-1 multilingual fuzzy search', () {
    test('matches Vietnamese unaccented, Arabic folded, path acronyms, and reordered tokens', () {
      final catalog = <String>[
        'Cài đặt',
        'Đóng cửa sổ',
        'الإعدادات',
        'Settings',
        'Dark Theme',
        'apps/bistre_app/lib/features/chat/markdown_folio_view.dart',
      ];
      final index = FuzzySearchIndex<String>(
        catalog,
        fieldsOf: (s) => <String>[s],
      );

      expect(index.search('cai dat').first, 'Cài đặt');
      expect(index.search('dong').first, 'Đóng cửa sổ');
      expect(index.search('الاعدادات').first, 'الإعدادات');
      expect(index.search('اعدادات').first, 'الإعدادات');
      expect(index.search('إعدادات').first, 'الإعدادات');
      expect(index.search('set').first, 'Settings');
      expect(index.search('sxt'), isEmpty);
      expect(
        index.search('mfv').first,
        'apps/bistre_app/lib/features/chat/markdown_folio_view.dart',
      );
      expect(index.search('theme dark').first, 'Dark Theme');
    });

    test('400-model cached index search runs <= 0.5 ms p95 per keystroke', () {
      final models = <String>[
        for (var i = 0; i < 400; i++)
          'vendor_${i % 12}/model-series-${i % 25}-v${i % 5}-${i.toString().padLeft(3, '0')}',
      ];
      final index = FuzzySearchIndex<String>(
        models,
        fieldsOf: (m) => <String>[m, m.split('/').first],
      );
      const queries = <String>[
        'v',
        've',
        'ven',
        'model-series-12',
        'ms12',
        'vendor_3 v2',
        'series 042',
        'zzz_no_hit',
      ];
      // Warm up JIT.
      for (var w = 0; w < 20; w++) {
        for (final q in queries) {
          index.search(q);
        }
      }
      final samplesUs = <int>[];
      final sw = Stopwatch();
      for (var iter = 0; iter < 50; iter++) {
        for (final q in queries) {
          sw
            ..reset()
            ..start();
          final hits = index.search(q);
          sw.stop();
          samplesUs.add(sw.elapsedMicroseconds);
          if (q == 'model-series-12') {
            expect(hits, isNotEmpty);
          }
        }
      }
      samplesUs.sort();
      final p95Us = samplesUs[(samplesUs.length * 0.95).floor()];
      expect(
        p95Us,
        lessThanOrEqualTo(500),
        reason:
            '400-model fuzzy search p95 was ${p95Us / 1000.0} ms (> 0.5 ms)',
      );
    });
  });
}
