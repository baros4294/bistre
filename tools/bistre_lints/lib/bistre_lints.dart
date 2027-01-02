import 'package:bistre_lints/src/fn_name_concise.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_expensive_skia_ops.dart';
import 'package:bistre_lints/src/forbid_feature_sync_io.dart';
import 'package:bistre_lints/src/forbid_hardcoded_presets.dart';
import 'package:bistre_lints/src/forbid_hardcoded_ui_strings.dart';
import 'package:bistre_lints/src/forbid_layout_animations.dart';
import 'package:bistre_lints/src/forbid_non_critical_red.dart';
import 'package:bistre_lints/src/forbid_non_directional_geometry.dart';
import 'package:bistre_lints/src/forbid_test_wire_encoders.dart';
import 'package:bistre_lints/src/forbid_ui_kits.dart';
import 'package:bistre_lints/src/forbid_undisposed_resources.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_notifier_write.dart';
import 'package:bistre_lints/src/require_test_assertions.dart';

export 'package:bistre_lints/src/lint_rule.dart';
export 'package:bistre_lints/src/notifier_decls.dart';
export 'package:bistre_lints/src/runner.dart';

/// Canonical registry of all active `bistre_lints` rules enforced by the
/// standalone AOT CLI (`tools/bistre_lints/bin/bistre_lints.dart`).
const List<BistreLintCode> allBistreLintRules = <BistreLintCode>[
  ForbidUiKitsRule.code,
  ForbidLayoutAnimationsRule.code,
  ForbidNonDirectionalGeometryRule.code,
  ForbidEmptyCatchRule.code,
  ForbidSyncIoInFeaturesRule.code,
  ForbidUndisposedResourcesRule.code,
  RequireMountedBeforeNotifierWriteRule.code,
  RequireFiniteCustomPainterRule.code,
  ForbidHardcodedUiStringsRule.code,
  ForbidNonCriticalRedRule.code,
  ForbidHardcodedPresetsAndTemplatesRule.code,
  ForbidExpensiveSkiaOpsRule.code,
  RequireTestAssertionsRule.code,
  ForbidTestWireEncodersRule.code,
  FnNameConciseRule.code,
  FnNameConciseRule.noBundlingCode,
];
