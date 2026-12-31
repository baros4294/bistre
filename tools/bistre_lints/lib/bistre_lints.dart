import 'package:bistre_lints/src/forbid_ai_slop_chrome.dart';
import 'package:bistre_lints/src/forbid_deep_nesting.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_feature_sync_io.dart';
import 'package:bistre_lints/src/forbid_hardcoded_presets.dart';
import 'package:bistre_lints/src/forbid_hardcoded_ui_strings.dart';
import 'package:bistre_lints/src/forbid_horizontal_extensible_chips.dart';
import 'package:bistre_lints/src/forbid_instant_transitions.dart';
import 'package:bistre_lints/src/forbid_layout_animations.dart';
import 'package:bistre_lints/src/forbid_non_critical_red.dart';
import 'package:bistre_lints/src/forbid_non_directional_geometry.dart';
import 'package:bistre_lints/src/forbid_non_smooth_scroll.dart';
import 'package:bistre_lints/src/forbid_perf_slop_widgets.dart';
import 'package:bistre_lints/src/forbid_settings_multi_column.dart';
import 'package:bistre_lints/src/forbid_ui_kits.dart';
import 'package:bistre_lints/src/forbid_undisposed_resources.dart';
import 'package:bistre_lints/src/lint_rule.dart';
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_notifier_write.dart';
import 'package:bistre_lints/src/require_tabular_telemetry.dart';
import 'package:bistre_lints/src/require_technical_input_ltr.dart';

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
  ForbidPerfSlopWidgetsRule.code,
  RequireTechnicalInputLtrRule.code,
  ForbidHardcodedUiStringsRule.code,
  ForbidHorizontalExtensibleChipsRule.code,
  ForbidAiSlopChromeRule.code,
  ForbidNonCriticalRedRule.code,
  ForbidDeepNestingRule.code,
  ForbidSettingsMultiColumnRule.code,
  RequireTabularTelemetryRule.code,
  ForbidInstantTransitionsRule.code,
  ForbidNonSmoothScrollRule.code,
  ForbidHardcodedPresetsAndTemplatesRule.code,
];
