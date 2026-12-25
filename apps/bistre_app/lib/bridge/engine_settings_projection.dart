import 'engine_records.dart';

typedef _J = Map<String, Object?>;

_J _map(Object? v) => (v as Map? ?? const {}).cast<String, Object?>();
String _str(_J j, String k, [String d = '']) => j[k] as String? ?? d;
int _int(_J j, String k, [int d = 0]) => (j[k] as num?)?.toInt() ?? d;
bool _bool(_J j, String k) => j[k] as bool? ?? false;

/// Selectable option projected by Rust for a choice setting control.
class EngineSettingChoice {
  const EngineSettingChoice({
    required this.value,
    required this.labelKey,
    this.literalLabel,
    this.icon,
  });

  final String value, labelKey;
  final String? literalLabel, icon;

  factory EngineSettingChoice.fromJson(_J j) => EngineSettingChoice(
    value: _str(j, 'value'),
    labelKey: _str(j, 'label_key'),
    literalLabel: j['literal_label'] as String?,
    icon: j['icon'] as String?,
  );
}

/// Typed UI control specification projected by Rust for one setting row.
class EngineSettingControlSpec {
  const EngineSettingControlSpec({
    required this.kind,
    this.boolValue = false,
    this.textValue = '',
    this.intValue = 0,
    this.min = 0,
    this.max = 100,
    this.step = 1,
    this.defaultValue = 0,
    this.choices = const [],
    this.presentation = 'dropdown',
    this.unitKey,
    this.scaleDivisor,
    this.placeholderKey,
    this.secret = false,
    this.technicalLtr = false,
    this.actionId = '',
    this.labelKey = '',
    this.destructive = false,
  });

  final String kind, textValue, presentation, actionId, labelKey;
  final bool boolValue, secret, technicalLtr, destructive;
  final int intValue, min, max, step, defaultValue;
  final List<EngineSettingChoice> choices;
  final String? unitKey, placeholderKey;
  final int? scaleDivisor;

  factory EngineSettingControlSpec.fromJson(_J j) {
    final v = j['value'];
    return EngineSettingControlSpec(
      kind: _str(j, 'kind', 'toggle'),
      boolValue: v is bool && v,
      textValue: v is String ? v : '',
      intValue: v is num ? v.toInt() : 0,
      min: _int(j, 'min'),
      max: _int(j, 'max', 100),
      step: _int(j, 'step', 1),
      defaultValue: _int(j, 'default_value'),
      choices: [
        for (final c in j['choices'] as List? ?? const [])
          EngineSettingChoice.fromJson(_map(c)),
      ],
      presentation: _str(j, 'presentation', 'dropdown'),
      unitKey: j['unit_key'] as String?,
      scaleDivisor: (j['scale_divisor'] as num?)?.toInt(),
      placeholderKey: j['placeholder_key'] as String?,
      secret: _bool(j, 'secret'),
      technicalLtr: _bool(j, 'technical_ltr'),
      actionId: _str(j, 'action_id'),
      labelKey: _str(j, 'label_key'),
      destructive: _bool(j, 'destructive'),
    );
  }
}

/// One projected setting row owned by Rust.
class EngineSettingRowSpec {
  const EngineSettingRowSpec({
    required this.id,
    required this.anchorKey,
    required this.tab,
    required this.sectionId,
    required this.labelKey,
    required this.platform,
    required this.control,
    this.descriptionKey,
    this.slashVerb,
  });

  final String id, anchorKey, tab, sectionId, labelKey, platform;
  final String? descriptionKey, slashVerb;
  final EngineSettingControlSpec control;

  factory EngineSettingRowSpec.fromJson(_J j) => EngineSettingRowSpec(
    id: _str(j, 'id'),
    anchorKey: _str(j, 'anchor_key'),
    tab: _str(j, 'tab', 'general'),
    sectionId: _str(j, 'section_id'),
    labelKey: _str(j, 'label_key'),
    descriptionKey: j['description_key'] as String?,
    platform: _str(j, 'platform', 'all'),
    control: EngineSettingControlSpec.fromJson(_map(j['control'])),
    slashVerb: j['slash_verb'] as String?,
  );
}

/// One projected settings section containing ordered clickable rows.
class EngineSettingSectionSpec {
  const EngineSettingSectionSpec({
    required this.id,
    required this.tab,
    required this.titleKey,
    required this.rows,
  });
  final String id, tab, titleKey;
  final List<EngineSettingRowSpec> rows;

  factory EngineSettingSectionSpec.fromJson(_J j) => EngineSettingSectionSpec(
    id: _str(j, 'id'),
    tab: _str(j, 'tab', 'general'),
    titleKey: _str(j, 'title_key'),
    rows: [
      for (final r in j['rows'] as List? ?? const [])
        EngineSettingRowSpec.fromJson(_map(r)),
    ],
  );
}

/// Flat, schema-driven settings projection emitted by Rust.
class EngineSettingsProjection {
  const EngineSettingsProjection({
    this.schemaVersion = 1,
    this.sections = const [],
  });
  final int schemaVersion;
  final List<EngineSettingSectionSpec> sections;

  factory EngineSettingsProjection.fromJson(_J j) => EngineSettingsProjection(
    schemaVersion: _int(j, 'schema_version', 1),
    sections: [
      for (final s in j['sections'] as List? ?? const [])
        EngineSettingSectionSpec.fromJson(_map(s)),
    ],
  );

  EngineSettingSectionSpec? sectionById(String id) =>
      sections.where((s) => s.id == id).firstOrNull;
}

/// Typed mutation payload sent to Rust `apply_setting_mutation`.
class EngineSettingMutation {
  const EngineSettingMutation._(this.id, this._kind, [this._value]);
  const EngineSettingMutation.boolValue(String id, bool v)
    : this._(id, 'bool', v);
  const EngineSettingMutation.intValue(String id, int v) : this._(id, 'int', v);
  const EngineSettingMutation.textValue(String id, String v)
    : this._(id, 'text', v);
  const EngineSettingMutation.action(String id) : this._(id, 'action');

  final String id, _kind;
  final Object? _value;

  _J toJson() => {
    'id': id,
    'value': _kind == 'action'
        ? const {'kind': 'action'}
        : {'kind': _kind, 'value': _value},
  };
}

/// Authoritative mutation response returned by Rust.
class EngineSettingMutationResult {
  const EngineSettingMutationResult({
    required this.settings,
    required this.uiPrefsJson,
    required this.projection,
  });
  final EngineSettings settings;
  final String uiPrefsJson;
  final EngineSettingsProjection projection;

  factory EngineSettingMutationResult.fromJson(_J j) =>
      EngineSettingMutationResult(
        settings: EngineSettings.fromJson(_map(j['settings'])),
        uiPrefsJson: _str(j, 'ui_prefs_json', '{}'),
        projection: EngineSettingsProjection.fromJson(_map(j['projection'])),
      );
}

/// Narrow gateway for schema-driven settings projection and mutation RPCs.
abstract interface class EngineSettingsProjectionGateway {
  Future<EngineSettingsProjection> getSettingsProjection();
  Future<EngineSettingMutationResult> applySettingMutation(
    EngineSettingMutation mutation,
  );
  Future<EngineSettingMutationResult> applySlashSetting(String input);
}
