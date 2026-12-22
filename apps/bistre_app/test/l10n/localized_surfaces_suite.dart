import 'dart:convert';

import 'package:bistre_app/features/chat/markdown/math_fraction_layout.dart';
import 'package:bistre_app/features/chat/markdown/math_spoken_semantics.dart';
import 'package:bistre_app/features/chat/timeline/activity_timeline_rows.dart';
import 'package:bistre_app/features/settings/agent/mcp_json_import.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

void main() {
  group(
    'Localized math spoken semantics, diff truncation, and MCP fallback',
    () {
      const mathNodes = <MathNode>[MathTextNode('∫ Γ + Δ ≤ ∞ ⇒ ∀ x ∈ ℝ')];

      test(
        'localizes math symbol overrides and uppercase Greek in en and ar',
        () {
          final en = loadShellCatalogs()..setLocale('en');
          final ar = loadShellCatalogs()..setLocale('ar');

          expect(
            serializeMathAstToSpoken(mathNodes, en),
            'integral capital gamma plus capital delta less than or equal to infinity implies for all x element of real numbers',
          );
          final arSpoken = serializeMathAstToSpoken(mathNodes, ar);
          expect(arSpoken, contains('تكامل'));
          expect(arSpoken, contains('gamma كبير'));
          expect(arSpoken, contains('delta كبير'));
          expect(arSpoken, contains('أصغر من أو يساوي'));
          expect(arSpoken, contains('ما لا نهاية'));
          expect(arSpoken, contains('يستلزم'));
          expect(arSpoken, contains('لكل'));
          expect(arSpoken, contains('ينتمي إلى'));
          expect(arSpoken, contains('الأعداد الحقيقية'));
          expect(arSpoken, isNot(contains('capital')));
          expect(arSpoken, isNot(contains('integral')));
        },
      );

      test('localizes math symbol overrides and uppercase Greek in vi', () {
        final vi = loadShellCatalogs()..setLocale('vi');
        final viSpoken = serializeMathAstToSpoken(mathNodes, vi);
        expect(viSpoken, contains('tích phân'));
        expect(viSpoken, contains('gamma viết hoa'));
        expect(viSpoken, contains('delta viết hoa'));
        expect(viSpoken, contains('nhỏ hơn hoặc bằng'));
        expect(viSpoken, contains('vô cực'));
        expect(viSpoken, contains('suy ra'));
        expect(viSpoken, contains('với mọi'));
        expect(viSpoken, contains('thuộc'));
        expect(viSpoken, contains('số thực'));
        expect(viSpoken, isNot(contains('capital')));
        expect(viSpoken, isNot(contains('integral')));
      });

      test(
        'localizes pending edit diff truncation footers across en, ar, and vi',
        () {
          String makeLines(int n) =>
              List.generate(n, (i) => 'line $i').join('\n');
          final en = loadShellCatalogs()..setLocale('en');
          final ar = loadShellCatalogs()..setLocale('ar');
          final vi = loadShellCatalogs()..setLocale('vi');

          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(81),
            }, en),
            contains('... (1 more line)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(85),
            }, en),
            contains('... (5 more lines)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(82),
            }, ar),
            contains('... (سطران إضافيان)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(85),
            }, ar),
            contains('... (5 أسطر إضافية)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(92),
            }, ar),
            contains('... (12 سطرًا إضافيًا)'),
          );
          expect(
            synthesizePendingEditDiff('edit', {
              'new_string': makeLines(85),
            }, vi),
            contains('... (5 dòng nữa)'),
          );
        },
      );

      test(
        'uses supplied localized fallbackName for unnamed MCP JSON entries',
        () {
          final unnamedEntries = parseMcpJsonEntries(
            jsonEncode(<Object?>[
              <String, Object?>{'url': 'https://mcp.example/unnamed'},
            ]),
            fallbackName: 'MCP đã nhập',
          );
          expect(unnamedEntries.length, 1);
          expect(unnamedEntries.single.server.name, 'MCP đã nhập');
        },
      );
    },
  );
}
