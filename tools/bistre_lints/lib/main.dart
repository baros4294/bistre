import 'package:analysis_server_plugin/plugin.dart';
import 'package:analysis_server_plugin/registry.dart';
import 'package:bistre_lints/src/forbid_bare_tap_gesture.dart';
import 'package:bistre_lints/src/forbid_complex_functions.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_folio_controller_extension.dart';
import 'package:bistre_lints/src/forbid_hardcoded_ui_strings.dart';
import 'package:bistre_lints/src/forbid_layout_animations.dart';
import 'package:bistre_lints/src/forbid_non_directional_geometry.dart';
import 'package:bistre_lints/src/forbid_perf_slop_widgets.dart';
import 'package:bistre_lints/src/forbid_raw_colors.dart';
import 'package:bistre_lints/src/forbid_raw_radii_and_breakpoints.dart';
import 'package:bistre_lints/src/forbid_record_matcher.dart';
import 'package:bistre_lints/src/forbid_sync_io_in_features.dart';
import 'package:bistre_lints/src/forbid_ui_kits.dart';
import 'package:bistre_lints/src/forbid_unconfigured_typography.dart';
import 'package:bistre_lints/src/forbid_undisposed_resources.dart';
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_before_notifier_write.dart';
import 'package:bistre_lints/src/require_technical_input_ltr.dart';

/// Required top-level plugin entrypoint discovered by Dart Analysis Server.
final plugin = BistreLintsPlugin();

class BistreLintsPlugin extends Plugin {
  @override
  String get name => 'bistre_lints';

  @override
  void register(PluginRegistry registry) {
    registry.registerLintRule(ForbidUiKitsRule());
    registry.registerLintRule(ForbidHardcodedUiStringsRule());
    registry.registerLintRule(ForbidLayoutAnimationsRule());
    registry.registerLintRule(ForbidRawColorsRule());
    registry.registerLintRule(ForbidNonDirectionalGeometryRule());
    registry.registerLintRule(ForbidEmptyCatchRule());
    registry.registerLintRule(ForbidBareTapGestureRule());
    registry.registerLintRule(ForbidRawRadiiAndBreakpointsRule());
    registry.registerLintRule(ForbidFolioControllerExtensionRule());
    registry.registerLintRule(ForbidSyncIoInFeaturesRule());
    registry.registerLintRule(ForbidUndisposedResourcesRule());
    registry.registerLintRule(RequireMountedBeforeNotifierWriteRule());
    registry.registerLintRule(RequireFiniteCustomPainterRule());
    registry.registerLintRule(ForbidComplexFunctionsRule());
    registry.registerLintRule(ForbidRecordMatcherRule());
    registry.registerLintRule(ForbidPerfSlopWidgetsRule());
    registry.registerLintRule(ForbidUnconfiguredTypographyRule());
    registry.registerLintRule(RequireTechnicalInputLtrRule());
  }
}
