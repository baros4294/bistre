import 'package:analysis_server_plugin/plugin.dart';
import 'package:analysis_server_plugin/registry.dart';
import 'package:bistre_lints/src/forbid_ai_slop_chrome.dart';
import 'package:bistre_lints/src/forbid_deep_nesting.dart';
import 'package:bistre_lints/src/forbid_empty_catch.dart';
import 'package:bistre_lints/src/forbid_feature_sync_io.dart';
import 'package:bistre_lints/src/forbid_hardcoded_presets_and_templates.dart';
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
import 'package:bistre_lints/src/require_finite_custom_painter.dart';
import 'package:bistre_lints/src/require_mounted_notifier_write.dart';
import 'package:bistre_lints/src/require_tabular_telemetry.dart';
import 'package:bistre_lints/src/require_technical_input_ltr.dart';

/// Required top-level plugin entrypoint discovered by Dart Analysis Server.
final plugin = BistreLintsPlugin();

class BistreLintsPlugin extends Plugin {
  @override
  String get name => 'bistre_lints';

  @override
  void register(PluginRegistry registry) {
    registry.registerLintRule(ForbidUiKitsRule());
    registry.registerLintRule(ForbidLayoutAnimationsRule());
    registry.registerLintRule(ForbidNonDirectionalGeometryRule());
    registry.registerLintRule(ForbidEmptyCatchRule());
    registry.registerLintRule(ForbidSyncIoInFeaturesRule());
    registry.registerLintRule(ForbidUndisposedResourcesRule());
    registry.registerLintRule(RequireMountedBeforeNotifierWriteRule());
    registry.registerLintRule(RequireFiniteCustomPainterRule());
    registry.registerLintRule(ForbidPerfSlopWidgetsRule());
    registry.registerLintRule(RequireTechnicalInputLtrRule());
    registry.registerLintRule(ForbidHardcodedUiStringsRule());
    registry.registerLintRule(ForbidHorizontalExtensibleChipsRule());
    registry.registerLintRule(ForbidAiSlopChromeRule());
    registry.registerLintRule(ForbidNonCriticalRedRule());
    registry.registerLintRule(ForbidDeepNestingRule());
    registry.registerLintRule(ForbidSettingsMultiColumnRule());
    registry.registerLintRule(RequireTabularTelemetryRule());
    registry.registerLintRule(ForbidInstantTransitionsRule());
    registry.registerLintRule(ForbidNonSmoothScrollRule());
    registry.registerLintRule(ForbidHardcodedPresetsAndTemplatesRule());
  }
}
