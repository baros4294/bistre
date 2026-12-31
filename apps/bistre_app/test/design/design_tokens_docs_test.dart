import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Directory _resolveRepoRoot() {
  var dir = Directory.current.absolute;
  for (var i = 0; i < 6; i++) {
    final tokens = File('${dir.path}/docs/tokens/sepia_palettes.json');
    if (tokens.existsSync()) {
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

void main() {
  final repoRoot = _resolveRepoRoot();

  test('docs/tokens/sepia_palettes.json matches BistreThemePreset.presets', () {
    final raw = File('${repoRoot.path}/docs/tokens/sepia_palettes.json')
        .readAsStringSync();
    final decoded = jsonDecode(raw) as Map<String, Object?>;
    final presetsJson = decoded['presets']! as Map<String, Object?>;

    final liveIds = BistreThemePreset.presets.map((p) => p.id).toList();
    expect(presetsJson.keys.toList(), liveIds);

    final mismatches = <String>[];
    for (final preset in BistreThemePreset.presets) {
      final entry = presetsJson[preset.id]! as Map<String, Object?>;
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
          mismatches.add('${preset.id}.${kv.key}: json=$jsonHex live=$liveHex');
        }
      }
    }
    expect(mismatches, isEmpty, reason: mismatches.join('\n'));
  });
}
