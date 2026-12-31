import 'package:bistre_lints/src/lint_rule.dart';

/// Mechanically enforces `docs/ARCHITECTURE.md` and `AGENTS.md`:
/// - Zero Material/Cupertino UI libraries or `flutter_localizations` / `google_fonts`
/// - Zero third-party state management frameworks (built-in ChangeNotifier/ValueNotifier only)
/// - Zero direct HTTP/SQL packages in the thin Flutter presentation shell
abstract final class ForbidUiKitsRule {
  static const BistreLintCode code = BistreLintCode(
    'bistre_forbid_ui_kits',
    'Forbidden UI kit or direct transport import: Material, Cupertino, third-party state frameworks, and direct HTTP/SQL packages violate the thin Flutter boundary.',
    correctionMessage: 'Import package:flutter/widgets.dart, compose from Bistre Ink Primitives, and route HTTP/SQL through BistreEngineGateway (see docs/ARCHITECTURE.md).',
  );

  static const List<String> forbiddenPrefixes = <String>[
    // Material / Cupertino UI kits & runtime font fetchers
    'package:flutter/material',
    'package:flutter/src/material',
    'package:flutter/cupertino',
    'package:flutter/src/cupertino',
    'package:material_ui',
    'package:cupertino_ui',
    'package:flutter_localizations',
    'package:google_fonts',
    // Third-party state management (built-in ChangeNotifier/InheritedNotifier only)
    'package:provider',
    'package:riverpod',
    'package:flutter_riverpod',
    'package:bloc',
    'package:flutter_bloc',
    'package:get',
    'package:mobx',
    // Direct HTTP/SQL clients (AGENTS.md: zero HTTP/SQL in apps/bistre_app)
    'package:http',
    'package:dio',
    'package:sqflite',
    'package:sqlite3',
    'package:drift',
  ];

  /// Pure AST helper exposed for deterministic CLI scans and unit tests.
  static bool isForbiddenUri(String? uri) {
    if (uri == null) return false;
    for (final prefix in forbiddenPrefixes) {
      if (uri == prefix ||
          uri.startsWith('$prefix/') ||
          uri.startsWith('$prefix.')) {
        return true;
      }
    }
    return false;
  }
}
