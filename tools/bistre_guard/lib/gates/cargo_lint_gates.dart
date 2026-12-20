import 'dart:io';

/// Required `deny` lint rules enforced in root `Cargo.toml` under `[workspace.lints.*]`.
const Map<String, List<String>> requiredWorkspaceDenyLints =
    <String, List<String>>{
      'workspace.lints.rust': <String>[
        'unsafe_code',
        'dead_code',
        'unused_imports',
        'unused_variables',
        'unused_mut',
        'unused_must_use',
        'unused_extern_crates',
        'noop_method_call',
        'unused_lifetimes',
        'unused_macro_rules',
        'unused_qualifications',
        'unreachable_pub',
      ],
      'workspace.lints.clippy': <String>[
        'all',
        'unwrap_used',
        'expect_used',
        'panic',
        'dbg_macro',
        'todo',
        'unimplemented',
        'exit',
        'mem_forget',
        'get_unwrap',
        'unwrap_in_result',
        'print_stdout',
        'print_stderr',
        'allow_attributes',
        'allow_attributes_without_reason',
        'undocumented_unsafe_blocks',
        'lossy_float_literal',
        'rc_buffer',
        'rc_mutex',
        'await_holding_lock',
        'await_holding_refcell_ref',
        'assertions_on_constants',
        'bool_assert_comparison',
        'empty_drop',
        'empty_structs_with_brackets',
        'fn_to_numeric_cast_any',
        'large_futures',
        'rest_pat_in_fully_bound_structs',
        'try_err',
        'unneeded_field_pattern',
        'verbose_file_reads',
        'cognitive_complexity',
        'string_slice',
        'indexing_slicing',
        'filetype_is_file',
      ],
      'workspace.lints.cargo': <String>[
        'unused_dependencies',
        'unused_workspace_dependencies',
        'unused_workspace_package_fields',
        'missing_lints_inheritance',
        'redundant_homepage',
      ],
    };

final RegExp _inlineLintLevelRe = RegExp(
  r'''\blevel\s*=\s*(?:"([A-Za-z_]+)"|'([A-Za-z_]+)')''',
);

String _stripTomlComment(String line) {
  var inDouble = false;
  var inSingle = false;
  var escaped = false;
  for (var i = 0; i < line.length; i++) {
    final ch = line[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (ch == r'\' && inDouble) {
      escaped = true;
    } else if (ch == '"' && !inSingle) {
      inDouble = !inDouble;
    } else if (ch == "'" && !inDouble) {
      inSingle = !inSingle;
    } else if (ch == '#' && !inDouble && !inSingle) {
      return line.substring(0, i);
    }
  }
  return line;
}

String _parseLintLevel(String raw) {
  final val = raw.trim();
  if (val.length >= 2 &&
      ((val.startsWith('"') && val.endsWith('"')) ||
          (val.startsWith("'") && val.endsWith("'")))) {
    return val.substring(1, val.length - 1).trim();
  }
  if (val.startsWith('{') && val.endsWith('}')) {
    final m = _inlineLintLevelRe.firstMatch(val);
    return m?.group(1) ?? m?.group(2) ?? 'invalid';
  }
  return 'invalid';
}

Map<String, Map<String, ({String level, int line})>>
_parseWorkspaceLintSections(String text) {
  final sections = <String, Map<String, ({String level, int line})>>{};
  String? currentSection;
  final lines = text.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final trimmed = _stripTomlComment(lines[i]).trim();
    if (trimmed.isEmpty) continue;
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      final header = trimmed.substring(1, trimmed.length - 1).trim();
      currentSection = header.startsWith('[') ? null : header;
      continue;
    }
    if (currentSection != null &&
        currentSection.startsWith('workspace.lints.')) {
      final eq = trimmed.indexOf('=');
      if (eq <= 0) continue;
      final lintName = trimmed.substring(0, eq).trim();
      if (lintName.isEmpty) continue;
      final level = _parseLintLevel(trimmed.substring(eq + 1));
      sections.putIfAbsent(currentSection, () => {})[lintName] = (
        level: level,
        line: i + 1,
      );
    }
  }
  return sections;
}

/// Verifies root `Cargo.toml` preserves all required `deny` lints across
/// `[workspace.lints.rust]`, `[workspace.lints.clippy]`, and `[workspace.lints.cargo]`.
void checkWorkspaceCargoLints(Directory repoRoot, List<String> errors) {
  final rootCargo = File('${repoRoot.path}/Cargo.toml');
  if (!rootCargo.existsSync()) return;
  final parsed = _parseWorkspaceLintSections(rootCargo.readAsStringSync());
  for (final entry in requiredWorkspaceDenyLints.entries) {
    final section = entry.key;
    final entries = parsed[section];
    for (final lint in entry.value) {
      final found = entries?[lint];
      if (found == null) {
        errors.add(
          '[rust-lints] Cargo.toml:1 [$section] is missing required deny lint `$lint`.',
        );
      } else if (found.level != 'deny' && found.level != 'forbid') {
        errors.add(
          '[rust-lints] Cargo.toml:${found.line} [$section] weakens required deny lint `$lint` to `${found.level}`.',
        );
      }
    }
  }
}
