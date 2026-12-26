import 'dart:typed_data' show Uint8List;

import '../design/theme/bistre_contrast.dart';
import '../features/shell/controller/ui_display_prefs.dart';
import 'bin_reader.dart';
import 'engine_records.dart';

const int _kSettingsBinVersion = 1;

String _readTab(BinReader r) => switch (r.readU8()) {
  0 => 'general',
  1 => 'appearance',
  2 => 'default_models',
  3 => 'trust',
  4 => 'agent',
  5 => 'data',
  _ => 'unknown',
};

String _readPlatform(BinReader r) => switch (r.readU8()) {
  0 => 'desktop',
  1 => 'desktop_non_wayland',
  2 => 'windows',
  3 => 'android',
  4 => 'desktop_or_android',
  _ => 'all',
};

String _readPresentation(BinReader r) => switch (r.readU8()) {
  0 => 'segmented',
  1 => 'option_list',
  3 => 'searchable_dropdown',
  _ => 'dropdown',
};

/// Selectable option projected by Rust for a choice setting control.
class EngineSettingChoice {
  const EngineSettingChoice({
    required this.value,
    required this.labelKey,
    this.literalLabel,
    this.icon,
    this.searchTerms = const [],
  });

  final String value, labelKey;
  final String? literalLabel, icon;
  final List<String> searchTerms;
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
}

/// Single authoritative projected settings model owned by Rust and consumed by [UiPrefsStore].
class EngineSettingsProjection {
  const EngineSettingsProjection({
    this.schemaVersion = 1,
    this.sections = const [],
    this.settings = const EngineSettings(),
    this.uiPrefs = const UiDisplayPrefs(),
  });

  final int schemaVersion;
  final List<EngineSettingSectionSpec> sections;
  final EngineSettings settings;
  final UiDisplayPrefs uiPrefs;

  EngineSettingsProjection copyWith({
    int? schemaVersion,
    List<EngineSettingSectionSpec>? sections,
    EngineSettings? settings,
    UiDisplayPrefs? uiPrefs,
  }) => EngineSettingsProjection(
    schemaVersion: schemaVersion ?? this.schemaVersion,
    sections: sections ?? this.sections,
    settings: settings ?? this.settings,
    uiPrefs: uiPrefs ?? this.uiPrefs,
  );

  EngineSettingSectionSpec? sectionById(String id) =>
      sections.where((s) => s.id == id).firstOrNull;

  /// Decodes a compact binary [SettingsProjection] emitted by Rust `bistre_rpc_call_bin`.
  factory EngineSettingsProjection.fromBin(Uint8List bytes) {
    final r = BinReader(bytes);
    r.expectVersion(_kSettingsBinVersion);
    final proj = _readProjectionBody(r);
    r.finish();
    return proj;
  }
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

  Map<String, Object?> toJson() => {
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
    this.uiPrefs,
    this.uiPrefsJson = '{}',
    required this.projection,
  });

  final EngineSettings settings;
  final UiDisplayPrefs? uiPrefs;
  final String uiPrefsJson;
  final EngineSettingsProjection projection;

  /// Decodes a compact binary [SettingMutationResult] emitted by Rust `bistre_rpc_call_bin`.
  factory EngineSettingMutationResult.fromBin(Uint8List bytes) {
    final r = BinReader(bytes);
    r.expectVersion(_kSettingsBinVersion);
    final settings = _readAppSettings(r);
    final uiPrefs = readUiPrefsBin(r);
    final rawProjection = _readProjectionBody(r);
    r.finish();
    return EngineSettingMutationResult(
      settings: settings,
      uiPrefs: uiPrefs,
      projection: rawProjection.copyWith(settings: settings, uiPrefs: uiPrefs),
    );
  }
}

/// Narrow gateway for schema-driven settings projection and mutation RPCs.
abstract interface class EngineSettingsProjectionGateway {
  Future<EngineSettingsProjection> getSettingsProjection();
  Future<EngineSettingMutationResult> applySettingMutation(
    EngineSettingMutation mutation,
  );
}

EngineSettingControlSpec _readControl(BinReader r) => switch (r.readU8()) {
  0 => EngineSettingControlSpec(kind: 'toggle', boolValue: r.readBool()),
  1 => () {
    final value = r.readString();
    final presentation = _readPresentation(r);
    final n = r.readLen();
    final choices = List<EngineSettingChoice>.generate(
      n,
      (_) => EngineSettingChoice(
        value: r.readString(),
        labelKey: r.readString(),
        literalLabel: r.readOptString(),
        icon: r.readOptString(),
        searchTerms: List<String>.generate(
          r.readLen(),
          (_) => r.readString(),
          growable: false,
        ),
      ),
      growable: false,
    );
    return EngineSettingControlSpec(
      kind: 'segmented_choice',
      textValue: value,
      presentation: presentation,
      choices: choices,
    );
  }(),
  2 => EngineSettingControlSpec(
    kind: 'slider',
    intValue: r.readI64(),
    min: r.readI64(),
    max: r.readI64(),
    step: r.readI64(),
    defaultValue: r.readI64(),
    unitKey: r.readOptString(),
    scaleDivisor: r.readOptI64(),
  ),
  3 => EngineSettingControlSpec(
    kind: 'text',
    textValue: r.readString(),
    placeholderKey: r.readOptString(),
    secret: r.readBool(),
    technicalLtr: r.readBool(),
  ),
  4 => EngineSettingControlSpec(
    kind: 'action',
    actionId: r.readString(),
    labelKey: r.readString(),
    destructive: r.readBool(),
  ),
  _ => throw const FormatException('settings_control_tag'),
};

EngineSettingsProjection _readProjectionBody(BinReader r) {
  final schemaVersion = r.readU32();
  final secLen = r.readLen();
  final sections = List<EngineSettingSectionSpec>.generate(secLen, (_) {
    final id = r.readString();
    final tab = _readTab(r);
    final titleKey = r.readString();
    final rowLen = r.readLen();
    final rows = List<EngineSettingRowSpec>.generate(
      rowLen,
      (_) => EngineSettingRowSpec(
        id: r.readString(),
        anchorKey: r.readString(),
        tab: _readTab(r),
        sectionId: r.readString(),
        labelKey: r.readString(),
        descriptionKey: r.readOptString(),
        platform: _readPlatform(r),
        control: _readControl(r),
        slashVerb: r.readOptString(),
      ),
      growable: false,
    );
    return EngineSettingSectionSpec(
      id: id,
      tab: tab,
      titleKey: titleKey,
      rows: rows,
    );
  }, growable: false);
  return EngineSettingsProjection(
    schemaVersion: schemaVersion,
    sections: sections,
  );
}

EngineSettings _readAppSettings(BinReader r) => EngineSettings(
  theme: r.readString(),
  locale: r.readString(),
  trustPreset: r.readString(),
  walletDailyCeilingMicros: r.readOptI64(),
  providerStatelessDefault: r.readBool(),
  fontSizePx: r.readU32(),
  lineHeightBps: r.readU32(),
  readingWidthPx: r.readU32(),
  proseFontFamily: r.readString(),
  proseFontPath: r.readString(),
  monoFontFamily: r.readString(),
  monoFontPath: r.readString(),
  accentPreset: r.readString(),
  customAccentHex: r.readString(),
  sidebarOpen: r.readBool(),
  sendOnEnter: r.readBool(),
  reduceMotionOverride: r.readBool(),
  showTokenMetrics: r.readBool(),
  activeProviderId: r.readString(),
  activeModelId: r.readString(),
  otaFeedUrl: r.readString(),
  otaChannel: r.readString(),
  otaAutoCheck: r.readBool(),
  windowBoundsJson: r.readString(),
  customShortcutsJson: r.readString(),
  keepAwakeWhileRunning: r.readBool(),
  windowsKeepAwakeOnBattery: r.readBool(),
  daemonKeepAliveWhenActive: r.readBool(),
  unattendedPolicy: r.readString(),
  reasoningEffort: r.readString(),
  termuxBridgeEnabled: r.readBool(),
  codeWrapMode: r.readString(),
  pricingAutoRefresh: r.readBool(),
  userDisplayName: r.readString(),
  autoCompactAtPercent: r.readU8(),
  persistentMode: r.readBool(),
  userAvatarPath: r.readString(),
  androidKeepReady: r.readBool(),
  disabledThinkingLevels: r.readStrings(),
  promptPresetsJson: r.readString(),
  maskWindowTitleAndNotifications: r.readBool(),
);

/// Decodes a binary [UiDisplayPrefs] payload shared by settings mutations and `boot_snapshot`.
UiDisplayPrefs readUiPrefsBin(BinReader r) => UiDisplayPrefs(
  chatDensity: ChatDensity.tryParse(r.readString()) ?? ChatDensity.balanced,
  messageNavVisibility: r.readString(),
  showUserAvatar: r.readBool(),
  renderUserMarkdown: r.readBool(),
  renderMathFormulas: r.readBool(),
  autoCollapseCodeBlocks: r.readBool(),
  autoCollapseThinking: r.readBool(),
  collapseLongMessages: r.readBool(),
  confirmBeforeDeletingChat: r.readBool(),
  confirmBeforeRegenerating: r.readBool(),
  codeSyntaxThemeLight: r.readString(),
  codeSyntaxThemeDark: r.readString(),
  desktopNotifyOnComplete: r.readBool(),
  desktopNotifyOnApproval: r.readBool(),
  desktopNotifyOnFailure: r.readBool(),
  desktopNotifySound: r.readBool(),
  runOnStartup: r.readBool(),
  systemTrayEnabled: r.readBool(),
  computerUseEnabled: r.readBool(),
  newChatOnLaunch: r.readBool(),
  newChatOnAssistantSwitch: r.readBool(),
  newChatAfterDelete: r.readBool(),
  followWhileStreaming: r.readBool(),
  customTheme: BistreCustomThemeOverrides(
    bgCanvas: r.readOptString(),
    bgSurface: r.readOptString(),
    bgElevated: r.readOptString(),
    inkPrimary: r.readOptString(),
    inkSecondary: r.readOptString(),
    inkMuted: r.readOptString(),
    accentWax: r.readOptString(),
    accentBrass: r.readOptString(),
    borderHairline: r.readOptString(),
    statusOk: r.readOptString(),
    statusWarn: r.readOptString(),
    statusErr: r.readOptString(),
    autoContrast: r.readBool(),
  ),
);
