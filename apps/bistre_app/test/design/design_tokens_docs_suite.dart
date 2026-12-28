import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Directory _resolveRepoRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    final tokens = File('${dir.path}/docs/tokens/sepia_palettes.json');
    final design = File('${dir.path}/docs/UI_DESIGN.md');
    if (tokens.existsSync() && design.existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError(
    'Could not locate repo root containing docs/tokens/sepia_palettes.json '
    'from ${Directory.current.path}',
  );
}

String _hexForColor(Color color) {
  final argb = color.toARGB32();
  final hex = argb.toRadixString(16).toUpperCase().padLeft(8, '0');
  return hex.startsWith('FF') ? '#${hex.substring(2)}' : '#$hex';
}

Map<String, Color?> _themeTokenMap(BistreThemeData t) => <String, Color?>{
  'bg_canvas': t.bgCanvas,
  'bg_surface': t.bgSurface,
  'bg_elevated': t.bgElevated,
  'code_bg': t.codeBg,
  'ink_primary': t.inkPrimary,
  'ink_secondary': t.inkSecondary,
  'ink_muted': t.inkMuted,
  'accent_wax': t.accentWax,
  'on_accent_wax': t.onAccentWax,
  'accent_brass': t.accentBrass,
  'status_ok': t.statusOk,
  'status_warn': t.statusWarn,
  'status_err': t.statusErr,
  'border_hairline': t.borderHairline,
  'border_control': t.borderControl,
  'selection_fill': t.selectionFill,
  'hover_tint': t.hoverTint,
  'scrim': t.scrim,
  'window_border': t.windowBorder,
};

Map<String, Color> _designTableTokenMap(BistreThemeData t) => <String, Color>{
  'bgCanvas': t.bgCanvas,
  'bgSurface': t.bgSurface,
  'bgElevated': t.bgElevated,
  'inkPrimary': t.inkPrimary,
  'inkSecondary': t.inkSecondary,
  'inkMuted': t.inkMuted,
  'accentWax': t.accentWax,
  'onAccentWax': t.onAccentWax,
  'accentBrass': t.accentBrass,
  'statusOk': t.statusOk,
  'statusWarn': t.statusWarn,
  'statusErr': t.statusErr,
  'borderControl': t.borderControl,
};

void main() {
  final repoRoot = _resolveRepoRoot();

  group('Design tokens and docs parity', () {
    test(
      'docs/tokens/sepia_palettes.json matches BistreThemePreset.presets',
      () {
        final raw = File('${repoRoot.path}/docs/tokens/sepia_palettes.json')
            .readAsStringSync();
        final decoded = jsonDecode(raw) as Map<String, Object?>;
        final presetsJson = decoded['presets']! as Map<String, Object?>;

        String canonicalJsonId(String id) => id == 'deep_sepia' ? 'sepia' : id;

        final liveIds = BistreThemePreset.presets
            .map((p) => canonicalJsonId(p.id))
            .toList();
        expect(presetsJson.keys.toList(), liveIds);

        final mismatches = <String>[];
        for (final preset in BistreThemePreset.presets) {
          final entry =
              presetsJson[canonicalJsonId(preset.id)]! as Map<String, Object?>;
          final expectedTokens = _themeTokenMap(preset.theme);
          final expectedKeys = <String>{'is_dark', ...expectedTokens.keys};
          final extraKeys = entry.keys.toSet().difference(expectedKeys);
          final missingKeys = expectedKeys.difference(entry.keys.toSet());
          if (extraKeys.isNotEmpty) {
            mismatches.add('${preset.id}: unexpected keys $extraKeys');
          }
          if (missingKeys.isNotEmpty) {
            mismatches.add('${preset.id}: missing keys $missingKeys');
          }
          if (entry['is_dark'] != preset.theme.isDark) {
            mismatches.add(
              '${preset.id}.is_dark: json=${entry['is_dark']} '
              'live=${preset.theme.isDark}',
            );
          }
          for (final kv in expectedTokens.entries) {
            final color = kv.value;
            if (color == null) {
              mismatches.add('${preset.id}.${kv.key}: live color is null');
              continue;
            }
            final liveHex = _hexForColor(color);
            final jsonHex = (entry[kv.key] as String?)?.toUpperCase();
            if (jsonHex != liveHex) {
              mismatches.add(
                '${preset.id}.${kv.key}: json=$jsonHex live=$liveHex',
              );
            }
          }
        }
        expect(mismatches, isEmpty, reason: mismatches.join('\n'));
      },
    );

    test('docs/UI_DESIGN.md Light Bistre and Dark Bistre tokens match BistreThemeData', () {
      final md = File('${repoRoot.path}/docs/UI_DESIGN.md').readAsStringSync();
      final rowRe = RegExp(
        r'^- `([^`]+)`: Light Bistre `([^`]+)`[^,]*, Dark Bistre `([^`]+)`',
        multiLine: true,
      );
      final rows = <String, (String, String)>{
        for (final m in rowRe.allMatches(md))
          m.group(1)!: (m.group(2)!.toUpperCase(), m.group(3)!.toUpperCase()),
      };

      final lightMap = _designTableTokenMap(BistreThemeData.warmSepia);
      final darkMap = _designTableTokenMap(BistreThemeData.warmDark);
      final mismatches = <String>[];
      for (final key in lightMap.keys) {
        final docPair = rows[key];
        if (docPair == null) {
          mismatches.add('DESIGN.md missing token row `$key`');
          continue;
        }
        final liveLight = _hexForColor(lightMap[key]!);
        final liveDark = _hexForColor(darkMap[key]!);
        if (docPair.$1 != liveLight) {
          mismatches.add(
            'DESIGN.md $key Light Bistre: doc=${docPair.$1} live=$liveLight',
          );
        }
        if (docPair.$2 != liveDark) {
          mismatches.add(
            'DESIGN.md $key Dark Bistre: doc=${docPair.$2} live=$liveDark',
          );
        }
      }
      expect(mismatches, isEmpty, reason: mismatches.join('\n'));
    });

    test('docs/UI_DESIGN.md radii and breakpoints match BistreRadius and BistreBreakpoints', () {
      final md = File('${repoRoot.path}/docs/UI_DESIGN.md').readAsStringSync();
      final radiiMatch = RegExp(
        r'^- Radii \(`BistreRadius`\): (.+)$',
        multiLine: true,
      ).firstMatch(md);
      expect(radiiMatch, isNotNull, reason: 'DESIGN.md Radii line not found');
      final docRadii = RegExp(r'\b(\d+)\b')
          .allMatches(radiiMatch!.group(1)!)
          .map((m) => int.parse(m.group(1)!))
          .toList();
      final liveRadii = <int>[
        BistreRadius.r4.toInt(),
        BistreRadius.r6.toInt(),
        BistreRadius.r8.toInt(),
        BistreRadius.r10.toInt(),
        BistreRadius.r12.toInt(),
        BistreRadius.r14.toInt(),
        BistreRadius.r16.toInt(),
        BistreRadius.pill.toInt(),
      ];
      expect(docRadii, liveRadii);

      int parseBreakpoint(String name) {
        final m = RegExp('`$name` \\(`(\\d+) dp`').firstMatch(md);
        expect(m, isNotNull, reason: 'DESIGN.md missing `$name` breakpoint');
        return int.parse(m!.group(1)!);
      }

      expect(parseBreakpoint('phone'), BistreBreakpoints.phone.toInt());
      expect(
        parseBreakpoint('compactPane'),
        BistreBreakpoints.compactPane.toInt(),
      );
      expect(
        parseBreakpoint('splitDiffMin'),
        BistreBreakpoints.splitDiffMin.toInt(),
      );

      final splitDiffMatch = RegExp(
        r'wide layouts \(≥ (\d+) px effective width',
      ).firstMatch(md);
      expect(splitDiffMatch, isNotNull);
      expect(
        int.parse(splitDiffMatch!.group(1)!),
        BistreBreakpoints.splitDiffMin.toInt(),
      );

      final settingsPhoneMatch = RegExp(
        r'2-step List → Detail on phone \(< (\d+) dp\)',
      ).firstMatch(md);
      expect(settingsPhoneMatch, isNotNull);
      expect(
        int.parse(settingsPhoneMatch!.group(1)!),
        BistreBreakpoints.phone.toInt(),
      );
    });

    test(
      'Show, Don\'t Tell standard is codified and redundant keys stay removed',
      () {
        final uiDoc = File('${repoRoot.path}/docs/UI_DESIGN.md')
            .readAsStringSync();
        final skillDoc = File(
          '${repoRoot.path}/.agents/skills/fullstack-architect/SKILL.md',
        ).readAsStringSync();
        final agentsDoc = File('${repoRoot.path}/AGENTS.md').readAsStringSync();
        final enRaw = File('${repoRoot.path}/l10n/catalog/en.bistre-l10n.json')
            .readAsStringSync();
        final entries =
            (jsonDecode(enRaw) as Map<String, Object?>)['entries']!
                as Map<String, Object?>;

        expect(uiDoc, contains("## Show, Don't Tell"));
        expect(skillDoc, contains("Show, don't tell:"));
        expect(agentsDoc, contains("show-don't-tell"));
        expect(uiDoc.contains('\u2014'), isFalse);
        expect(skillDoc.contains('\u2014'), isFalse);
        expect(agentsDoc.contains('\u2014'), isFalse);

        const removedKeys = <String>[
          'provider.add_subtitle',
          'settings.general.shortcuts_hint',
          'settings.engine.telemetry',
          'settings.agent.mcp_empty_hint',
          'settings.sleep.section_subtitle',
          'chat.thinking_hint',
          'chat.media_hint',
          'chat.media.choice_hint',
          'chat.media.default_hint',
          'chat.effort.fixed_hint',
        ];
        expect(removedKeys.where(entries.containsKey), isEmpty);
      },
    );
  });
}
