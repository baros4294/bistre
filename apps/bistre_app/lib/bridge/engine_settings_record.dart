int jsonInt(Map<String, Object?> m, String k, [int fallback = 0]) =>
    (m[k] as num?)?.toInt() ?? fallback;
int? jsonOptInt(Map<String, Object?> m, String k) => (m[k] as num?)?.toInt();
String jsonStr(Map<String, Object?> m, String k, [String fallback = '']) =>
    m[k] as String? ?? fallback;
bool jsonBool(Map<String, Object?> m, String k, [bool fallback = false]) =>
    m[k] as bool? ?? fallback;
List<String> jsonStrList(Map<String, Object?> m, String k) {
  final v = m[k];
  return v is List<Object?>
      ? v.whereType<String>().toList(growable: false)
      : const <String>[];
}

List<T> jsonMapList<T>(Object? raw, T Function(Map<String, Object?>) fn) =>
    raw is List<Object?>
    ? [
        for (final e in raw.whereType<Map<Object?, Object?>>())
          fn(e.cast<String, Object?>()),
      ]
    : List<T>.empty();

class EngineSettings {
  const EngineSettings({
    this.theme = 'system',
    this.layoutMode = 'bubbles',
    this.locale = 'en',
    this.trustPreset = 'guided_craft',
    this.walletDailyCeilingMicros = 5000000,
    this.providerStatelessDefault = true,
    this.fontSizePx = 15,
    this.lineHeightBps = 16000,
    this.readingWidthPx = 760,
    this.proseFontFamily = '',
    this.proseFontPath = '',
    this.monoFontFamily = '',
    this.monoFontPath = '',
    this.accentPreset = 'brass',
    this.customAccentHex = '',
    this.sidebarOpen = true,
    this.sendOnEnter = true,
    this.reduceMotionOverride = false,
    this.showTokenMetrics = true,
    this.activeProviderId = '',
    this.activeModelId = '',
    this.otaFeedUrl = '',
    this.otaChannel = 'stable',
    this.otaAutoCheck = true,
    this.windowBoundsJson = '',
    this.customShortcutsJson = '',
    this.keepAwakeWhileRunning = true,
    this.windowsKeepAwakeOnBattery = false,
    this.daemonKeepAliveWhenActive = true,
    this.unattendedPolicy = 'pause_and_notify',
    this.reasoningEffort = 'adaptive',
    this.termuxBridgeEnabled = false,
    this.codeWrapMode = 'auto',
    this.pricingAutoRefresh = true,
    this.userDisplayName = '',
    this.autoCompactAtPercent = 85,
    this.persistentMode = true,
    this.userAvatarPath = '',
    this.androidKeepReady = false,
    this.disabledThinkingLevels = const <String>[],
    this.promptPresetsJson = '',
    this.maskWindowTitleAndNotifications = false,
  });

  final String theme, layoutMode, locale, trustPreset;
  final int? walletDailyCeilingMicros;
  final bool providerStatelessDefault, sidebarOpen, sendOnEnter;
  final bool reduceMotionOverride, showTokenMetrics, otaAutoCheck;
  final bool keepAwakeWhileRunning, windowsKeepAwakeOnBattery;
  final bool daemonKeepAliveWhenActive, termuxBridgeEnabled;
  final bool pricingAutoRefresh, persistentMode, androidKeepReady;
  final bool maskWindowTitleAndNotifications;
  final int fontSizePx, lineHeightBps, readingWidthPx, autoCompactAtPercent;
  final String proseFontFamily, proseFontPath, monoFontFamily, monoFontPath;
  final String accentPreset, customAccentHex, activeProviderId, activeModelId;
  final String otaFeedUrl, otaChannel, windowBoundsJson, customShortcutsJson;
  final String unattendedPolicy, reasoningEffort, codeWrapMode, userDisplayName;
  final String userAvatarPath, promptPresetsJson;
  final List<String> disabledThinkingLevels;

  bool get isWalletUnlimited => walletDailyCeilingMicros == null;

  EngineSettings copyWith({
    String? theme,
    String? layoutMode,
    String? locale,
    String? trustPreset,
    int? walletDailyCeilingMicros,
    bool setWalletUnlimited = false,
    bool? providerStatelessDefault,
    int? fontSizePx,
    int? lineHeightBps,
    int? readingWidthPx,
    String? proseFontFamily,
    String? proseFontPath,
    String? monoFontFamily,
    String? monoFontPath,
    String? accentPreset,
    String? customAccentHex,
    bool? sidebarOpen,
    bool? sendOnEnter,
    bool? reduceMotionOverride,
    bool? showTokenMetrics,
    String? activeProviderId,
    String? activeModelId,
    String? otaFeedUrl,
    String? otaChannel,
    bool? otaAutoCheck,
    String? windowBoundsJson,
    String? customShortcutsJson,
    bool? keepAwakeWhileRunning,
    bool? windowsKeepAwakeOnBattery,
    bool? daemonKeepAliveWhenActive,
    String? unattendedPolicy,
    String? reasoningEffort,
    bool? termuxBridgeEnabled,
    String? codeWrapMode,
    bool? pricingAutoRefresh,
    String? userDisplayName,
    int? autoCompactAtPercent,
    bool? persistentMode,
    String? userAvatarPath,
    bool? androidKeepReady,
    List<String>? disabledThinkingLevels,
    String? promptPresetsJson,
    bool? maskWindowTitleAndNotifications,
  }) => EngineSettings(
    theme: theme ?? this.theme,
    layoutMode: layoutMode ?? this.layoutMode,
    locale: locale ?? this.locale,
    trustPreset: trustPreset ?? this.trustPreset,
    walletDailyCeilingMicros: setWalletUnlimited
        ? null
        : (walletDailyCeilingMicros ?? this.walletDailyCeilingMicros),
    providerStatelessDefault:
        providerStatelessDefault ?? this.providerStatelessDefault,
    fontSizePx: fontSizePx ?? this.fontSizePx,
    lineHeightBps: lineHeightBps ?? this.lineHeightBps,
    readingWidthPx: readingWidthPx ?? this.readingWidthPx,
    proseFontFamily: proseFontFamily ?? this.proseFontFamily,
    proseFontPath: proseFontPath ?? this.proseFontPath,
    monoFontFamily: monoFontFamily ?? this.monoFontFamily,
    monoFontPath: monoFontPath ?? this.monoFontPath,
    accentPreset: accentPreset ?? this.accentPreset,
    customAccentHex: customAccentHex ?? this.customAccentHex,
    sidebarOpen: sidebarOpen ?? this.sidebarOpen,
    sendOnEnter: sendOnEnter ?? this.sendOnEnter,
    reduceMotionOverride: reduceMotionOverride ?? this.reduceMotionOverride,
    showTokenMetrics: showTokenMetrics ?? this.showTokenMetrics,
    activeProviderId: activeProviderId ?? this.activeProviderId,
    activeModelId: activeModelId ?? this.activeModelId,
    otaFeedUrl: otaFeedUrl ?? this.otaFeedUrl,
    otaChannel: otaChannel ?? this.otaChannel,
    otaAutoCheck: otaAutoCheck ?? this.otaAutoCheck,
    windowBoundsJson: windowBoundsJson ?? this.windowBoundsJson,
    customShortcutsJson: customShortcutsJson ?? this.customShortcutsJson,
    keepAwakeWhileRunning: keepAwakeWhileRunning ?? this.keepAwakeWhileRunning,
    windowsKeepAwakeOnBattery:
        windowsKeepAwakeOnBattery ?? this.windowsKeepAwakeOnBattery,
    daemonKeepAliveWhenActive:
        daemonKeepAliveWhenActive ?? this.daemonKeepAliveWhenActive,
    unattendedPolicy: unattendedPolicy ?? this.unattendedPolicy,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    termuxBridgeEnabled: termuxBridgeEnabled ?? this.termuxBridgeEnabled,
    codeWrapMode: codeWrapMode ?? this.codeWrapMode,
    pricingAutoRefresh: pricingAutoRefresh ?? this.pricingAutoRefresh,
    userDisplayName: userDisplayName ?? this.userDisplayName,
    autoCompactAtPercent: autoCompactAtPercent ?? this.autoCompactAtPercent,
    persistentMode: persistentMode ?? this.persistentMode,
    userAvatarPath: userAvatarPath ?? this.userAvatarPath,
    androidKeepReady: androidKeepReady ?? this.androidKeepReady,
    disabledThinkingLevels:
        disabledThinkingLevels ?? this.disabledThinkingLevels,
    promptPresetsJson: promptPresetsJson ?? this.promptPresetsJson,
    maskWindowTitleAndNotifications:
        maskWindowTitleAndNotifications ?? this.maskWindowTitleAndNotifications,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'theme': theme,
    'layout_mode': layoutMode,
    'locale': locale,
    'trust_preset': trustPreset,
    'wallet_daily_ceiling_micros': walletDailyCeilingMicros,
    'provider_stateless_default': providerStatelessDefault,
    'font_size_px': fontSizePx,
    'line_height_bps': lineHeightBps,
    'reading_width_px': readingWidthPx,
    'prose_font_family': proseFontFamily,
    'prose_font_path': proseFontPath,
    'mono_font_family': monoFontFamily,
    'mono_font_path': monoFontPath,
    'accent_preset': accentPreset,
    'custom_accent_hex': customAccentHex,
    'sidebar_open': sidebarOpen,
    'send_on_enter': sendOnEnter,
    'reduce_motion_override': reduceMotionOverride,
    'show_token_metrics': showTokenMetrics,
    'active_provider_id': activeProviderId,
    'active_model_id': activeModelId,
    'ota_feed_url': otaFeedUrl,
    'ota_channel': otaChannel,
    'ota_auto_check': otaAutoCheck,
    'window_bounds_json': windowBoundsJson,
    'custom_shortcuts_json': customShortcutsJson,
    'keep_awake_while_running': keepAwakeWhileRunning,
    'windows_keep_awake_on_battery': windowsKeepAwakeOnBattery,
    'daemon_keep_alive_when_active': daemonKeepAliveWhenActive,
    'unattended_policy': unattendedPolicy,
    'reasoning_effort': reasoningEffort,
    'termux_bridge_enabled': termuxBridgeEnabled,
    'code_wrap_mode': codeWrapMode,
    'pricing_auto_refresh': pricingAutoRefresh,
    'user_display_name': userDisplayName,
    'auto_compact_at_percent': autoCompactAtPercent,
    'persistent_mode': persistentMode,
    'user_avatar_path': userAvatarPath,
    'android_keep_ready': androidKeepReady,
    'disabled_thinking_levels': disabledThinkingLevels,
    'prompt_presets_json': promptPresetsJson,
    'mask_window_title_and_notifications': maskWindowTitleAndNotifications,
  };

  static EngineSettings fromJson(Map<String, Object?> m) => EngineSettings(
    theme: jsonStr(m, 'theme', 'system'),
    layoutMode: jsonStr(m, 'layout_mode', 'bubbles'),
    locale: jsonStr(m, 'locale', 'en'),
    trustPreset: jsonStr(m, 'trust_preset', 'guided_craft'),
    walletDailyCeilingMicros: jsonOptInt(m, 'wallet_daily_ceiling_micros'),
    providerStatelessDefault: jsonBool(m, 'provider_stateless_default', true),
    fontSizePx: jsonInt(m, 'font_size_px', 15),
    lineHeightBps: jsonInt(m, 'line_height_bps', 16000),
    readingWidthPx: jsonInt(m, 'reading_width_px', 760),
    proseFontFamily: jsonStr(m, 'prose_font_family'),
    proseFontPath: jsonStr(m, 'prose_font_path'),
    monoFontFamily: jsonStr(m, 'mono_font_family'),
    monoFontPath: jsonStr(m, 'mono_font_path'),
    accentPreset: jsonStr(m, 'accent_preset', 'brass'),
    customAccentHex: jsonStr(m, 'custom_accent_hex'),
    sidebarOpen: jsonBool(m, 'sidebar_open', true),
    sendOnEnter: jsonBool(m, 'send_on_enter', true),
    reduceMotionOverride: jsonBool(m, 'reduce_motion_override'),
    showTokenMetrics: jsonBool(m, 'show_token_metrics', true),
    activeProviderId: jsonStr(m, 'active_provider_id'),
    activeModelId: jsonStr(m, 'active_model_id'),
    otaFeedUrl: jsonStr(m, 'ota_feed_url'),
    otaChannel: jsonStr(m, 'ota_channel', 'stable'),
    otaAutoCheck: jsonBool(m, 'ota_auto_check', true),
    windowBoundsJson: jsonStr(m, 'window_bounds_json'),
    customShortcutsJson: jsonStr(m, 'custom_shortcuts_json'),
    keepAwakeWhileRunning: jsonBool(m, 'keep_awake_while_running', true),
    windowsKeepAwakeOnBattery: jsonBool(m, 'windows_keep_awake_on_battery'),
    daemonKeepAliveWhenActive: jsonBool(
      m,
      'daemon_keep_alive_when_active',
      true,
    ),
    unattendedPolicy: jsonStr(m, 'unattended_policy', 'pause_and_notify'),
    reasoningEffort: jsonStr(m, 'reasoning_effort', 'adaptive'),
    termuxBridgeEnabled: jsonBool(m, 'termux_bridge_enabled'),
    codeWrapMode: jsonStr(m, 'code_wrap_mode', 'auto'),
    pricingAutoRefresh: jsonBool(m, 'pricing_auto_refresh', true),
    userDisplayName: jsonStr(m, 'user_display_name'),
    autoCompactAtPercent: jsonInt(m, 'auto_compact_at_percent', 85),
    persistentMode: jsonBool(m, 'persistent_mode', true),
    userAvatarPath: jsonStr(m, 'user_avatar_path'),
    androidKeepReady: jsonBool(m, 'android_keep_ready'),
    disabledThinkingLevels: jsonStrList(m, 'disabled_thinking_levels'),
    promptPresetsJson: jsonStr(m, 'prompt_presets_json'),
    maskWindowTitleAndNotifications: jsonBool(
      m,
      'mask_window_title_and_notifications',
    ),
  );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! EngineSettings) return false;
    return theme == other.theme &&
        layoutMode == other.layoutMode &&
        locale == other.locale &&
        trustPreset == other.trustPreset &&
        walletDailyCeilingMicros == other.walletDailyCeilingMicros &&
        providerStatelessDefault == other.providerStatelessDefault &&
        fontSizePx == other.fontSizePx &&
        lineHeightBps == other.lineHeightBps &&
        readingWidthPx == other.readingWidthPx &&
        proseFontFamily == other.proseFontFamily &&
        proseFontPath == other.proseFontPath &&
        monoFontFamily == other.monoFontFamily &&
        monoFontPath == other.monoFontPath &&
        accentPreset == other.accentPreset &&
        customAccentHex == other.customAccentHex &&
        sidebarOpen == other.sidebarOpen &&
        sendOnEnter == other.sendOnEnter &&
        reduceMotionOverride == other.reduceMotionOverride &&
        showTokenMetrics == other.showTokenMetrics &&
        activeProviderId == other.activeProviderId &&
        activeModelId == other.activeModelId &&
        otaFeedUrl == other.otaFeedUrl &&
        otaChannel == other.otaChannel &&
        otaAutoCheck == other.otaAutoCheck &&
        windowBoundsJson == other.windowBoundsJson &&
        customShortcutsJson == other.customShortcutsJson &&
        keepAwakeWhileRunning == other.keepAwakeWhileRunning &&
        windowsKeepAwakeOnBattery == other.windowsKeepAwakeOnBattery &&
        daemonKeepAliveWhenActive == other.daemonKeepAliveWhenActive &&
        unattendedPolicy == other.unattendedPolicy &&
        reasoningEffort == other.reasoningEffort &&
        termuxBridgeEnabled == other.termuxBridgeEnabled &&
        codeWrapMode == other.codeWrapMode &&
        pricingAutoRefresh == other.pricingAutoRefresh &&
        userDisplayName == other.userDisplayName &&
        autoCompactAtPercent == other.autoCompactAtPercent &&
        persistentMode == other.persistentMode &&
        userAvatarPath == other.userAvatarPath &&
        androidKeepReady == other.androidKeepReady &&
        _strListEquals(disabledThinkingLevels, other.disabledThinkingLevels) &&
        promptPresetsJson == other.promptPresetsJson &&
        maskWindowTitleAndNotifications ==
            other.maskWindowTitleAndNotifications;
  }

  @override
  int get hashCode => Object.hashAll(<Object?>[
    theme,
    layoutMode,
    locale,
    trustPreset,
    walletDailyCeilingMicros,
    providerStatelessDefault,
    fontSizePx,
    lineHeightBps,
    readingWidthPx,
    proseFontFamily,
    proseFontPath,
    monoFontFamily,
    monoFontPath,
    accentPreset,
    customAccentHex,
    sidebarOpen,
    sendOnEnter,
    reduceMotionOverride,
    showTokenMetrics,
    activeProviderId,
    activeModelId,
    otaFeedUrl,
    otaChannel,
    otaAutoCheck,
    windowBoundsJson,
    customShortcutsJson,
    keepAwakeWhileRunning,
    windowsKeepAwakeOnBattery,
    daemonKeepAliveWhenActive,
    unattendedPolicy,
    reasoningEffort,
    termuxBridgeEnabled,
    codeWrapMode,
    pricingAutoRefresh,
    userDisplayName,
    autoCompactAtPercent,
    persistentMode,
    userAvatarPath,
    androidKeepReady,
    Object.hashAll(disabledThinkingLevels),
    promptPresetsJson,
    maskWindowTitleAndNotifications,
  ]);
}

bool _strListEquals(List<String> a, List<String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
