import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';

import 'recording_stub_gateway.dart';

/// Pure-Dart test stub mirroring Rust's `project_settings` / `apply_setting_mutation`
/// for `BISTRE_SKIP_NATIVE_HOOK=1` widget tests.
EngineSettingsProjection buildStubSettingsProjection(RecordingStubGateway gw) {
  final s = gw.settings;
  final rawUi = gw.kvMeta[kUiPrefsKvKey];
  final ui = rawUi != null && rawUi.isNotEmpty
      ? UiDisplayPrefs.fromWireMap(
          (jsonDecode(rawUi) as Map).cast<String, Object?>(),
        )
      : const UiDisplayPrefs();
  return EngineSettingsProjection(
    sections: [
      _sec('general.profile', 'general', 'settings.profile_section', [
        _textRow(
          'user_display_name',
          'appearance.profile_name',
          'general',
          'general.profile',
          'settings.profile_name',
          s.userDisplayName,
          desc: 'settings.profile_name_hint',
          placeholder: 'settings.profile_name',
        ),
        _toggleRow(
          'show_user_avatar',
          'appearance.show_user_avatar',
          'general',
          'general.profile',
          'settings.profile.show_avatar',
          ui.showUserAvatar,
        ),
      ]),
      _sec('general.language', 'general', 'settings.language.heading', [
        _choiceRow(
          'locale',
          'appearance.language',
          'general',
          'general.language',
          'settings.language.heading',
          s.locale,
          const [
            EngineSettingChoice(
              value: 'en',
              labelKey: '',
              literalLabel: 'English',
              searchTerms: ['English', 'en'],
            ),
            EngineSettingChoice(
              value: 'vi',
              labelKey: '',
              literalLabel: 'Tiếng Việt',
              searchTerms: ['Vietnamese', 'Tiếng Việt', 'vi'],
            ),
            EngineSettingChoice(
              value: 'ar',
              labelKey: '',
              literalLabel: 'العربية',
              searchTerms: ['Arabic', 'العربية', 'ar'],
            ),
          ],
          presentation: EngineChoicePresentation.searchableDropdown,
          slashVerb: '/locale',
        ),
        _choiceRow(
          'clock_format',
          'appearance.clock_format',
          'general',
          'general.language',
          'settings.clock_format.label',
          s.clockFormat,
          const [
            EngineSettingChoice(
              value: '24h',
              labelKey: 'settings.clock_format.24h',
            ),
            EngineSettingChoice(
              value: '12h',
              labelKey: 'settings.clock_format.12h',
            ),
            EngineSettingChoice(
              value: 'system',
              labelKey: 'settings.clock_format.system',
            ),
          ],
          presentation: EngineChoicePresentation.segmented,
          slashVerb: '/clock-format',
        ),
      ]),
      _sec('general.behavior', 'general', 'settings.prefs.behavior_heading', [
        _toggleRow(
          'send_on_enter',
          'appearance.enter_sends',
          'general',
          'general.behavior',
          'settings.appearance.enter_sends',
          s.sendOnEnter,
          desc: s.sendOnEnter ? null : 'settings.appearance.enter_sends_off',
          slashVerb: '/enter-sends',
        ),
        _toggleRow(
          'auto_collapse_thinking',
          'appearance.prefs.collapse_thinking',
          'general',
          'general.behavior',
          'settings.prefs.collapse_thinking',
          ui.autoCollapseThinking,
        ),
        _toggleRow(
          'confirm_before_regenerating',
          'appearance.prefs.confirm_regenerate',
          'general',
          'general.behavior',
          'settings.prefs.confirm_regenerate',
          ui.confirmBeforeRegenerating,
        ),
        _toggleRow(
          'collapse_long_messages',
          'appearance.prefs.collapse_long',
          'general',
          'general.behavior',
          'settings.prefs.collapse_long',
          ui.collapseLongMessages,
        ),
        _toggleRow(
          'follow_while_streaming',
          'appearance.prefs.follow_replies',
          'general',
          'general.behavior',
          'settings.prefs.follow_replies',
          ui.followWhileStreaming,
        ),
        _toggleRow(
          'new_chat_on_launch',
          'appearance.prefs.new_chat_launch',
          'general',
          'general.behavior',
          'settings.prefs.new_chat_on_launch',
          ui.newChatOnLaunch,
        ),
        _toggleRow(
          'new_chat_on_assistant_switch',
          'appearance.prefs.new_chat_assistant',
          'general',
          'general.behavior',
          'settings.prefs.new_chat_on_assistant',
          ui.newChatOnAssistantSwitch,
        ),
        _toggleRow(
          'new_chat_after_delete',
          'appearance.prefs.new_chat_delete',
          'general',
          'general.behavior',
          'settings.prefs.new_chat_after_delete',
          ui.newChatAfterDelete,
        ),
        _toggleRow(
          'confirm_before_deleting_chat',
          'appearance.prefs.confirm_delete',
          'general',
          'general.behavior',
          'settings.prefs.confirm_delete',
          ui.confirmBeforeDeletingChat,
        ),
        _choiceRow(
          'message_nav_visibility',
          'appearance.prefs.message_nav',
          'general',
          'general.behavior',
          'settings.prefs.message_nav',
          ui.messageNavVisibility,
          const [
            EngineSettingChoice(
              value: 'always',
              labelKey: 'settings.prefs.nav_always',
            ),
            EngineSettingChoice(
              value: 'while_scrolling',
              labelKey: 'settings.prefs.nav_scrolling',
            ),
            EngineSettingChoice(
              value: 'hidden',
              labelKey: 'settings.prefs.nav_hidden',
            ),
          ],
        ),
      ]),
      _sec('general.rendering', 'general', 'settings.prefs.rendering_heading', [
        _toggleRow(
          'render_user_markdown',
          'appearance.prefs.render_user_md',
          'general',
          'general.rendering',
          'settings.prefs.render_user_md',
          ui.renderUserMarkdown,
        ),
        _toggleRow(
          'render_math_formulas',
          'appearance.prefs.render_math',
          'general',
          'general.rendering',
          'settings.prefs.render_math',
          ui.renderMathFormulas,
        ),
        _toggleRow(
          'auto_collapse_code_blocks',
          'appearance.prefs.collapse_code',
          'general',
          'general.rendering',
          'settings.prefs.collapse_code',
          ui.autoCollapseCodeBlocks,
        ),
      ]),
      _sec('general.desktop', 'general', 'settings.desktop.heading', [
        _toggleRow(
          'desktop_notify_on_complete',
          'appearance.desktop.notify',
          'general',
          'general.desktop',
          'settings.desktop.notify',
          ui.desktopNotifyOnComplete,
          platform: EngineSettingPlatform.desktopOrAndroid,
        ),
        _toggleRow(
          'desktop_notify_on_approval',
          'appearance.desktop.notify_approval',
          'general',
          'general.desktop',
          'settings.desktop.notify_approval',
          ui.desktopNotifyOnApproval,
          platform: EngineSettingPlatform.desktopOrAndroid,
        ),
        _toggleRow(
          'desktop_notify_on_failure',
          'appearance.desktop.notify_failure',
          'general',
          'general.desktop',
          'settings.desktop.notify_failure',
          ui.desktopNotifyOnFailure,
          platform: EngineSettingPlatform.desktopOrAndroid,
        ),
        _toggleRow(
          'desktop_notify_sound',
          'appearance.desktop.notify_sound',
          'general',
          'general.desktop',
          'settings.desktop.notify_sound',
          ui.desktopNotifySound,
          platform: EngineSettingPlatform.desktopOrAndroid,
        ),
        _toggleRow(
          'run_on_startup',
          'appearance.desktop.run_startup',
          'general',
          'general.desktop',
          'settings.desktop.run_startup',
          ui.runOnStartup,
          platform: EngineSettingPlatform.desktop,
        ),
        _toggleRow(
          'system_tray_enabled',
          'appearance.desktop.system_tray',
          'general',
          'general.desktop',
          'settings.desktop.system_tray',
          ui.systemTrayEnabled,
          platform: EngineSettingPlatform.desktop,
        ),
      ]),
      _sec(
        'appearance.theme',
        'appearance',
        'settings.appearance.theme_section',
        [
          _choiceRow(
            'theme',
            'appearance.theme',
            'appearance',
            'appearance.theme',
            'settings.appearance.theme',
            _normalizeThemeId(s.theme),
            const [
              EngineSettingChoice(
                value: 'system',
                labelKey: 'shell.theme.system',
                icon: 'system_theme',
              ),
              EngineSettingChoice(
                value: 'day',
                labelKey: 'shell.theme.day',
                icon: 'sun',
              ),
              EngineSettingChoice(
                value: 'deep_sepia',
                labelKey: 'settings.appearance.preset_deep_sepia',
                icon: 'moon',
              ),
              EngineSettingChoice(
                value: 'night',
                labelKey: 'shell.theme.night',
                icon: 'moon',
              ),
              EngineSettingChoice(
                value: 'pure_black',
                labelKey: 'settings.appearance.preset_pure_black',
                icon: 'moon',
              ),
            ],
            presentation: EngineChoicePresentation.searchableDropdown,
            slashVerb: '/theme',
          ),
          _choiceRow(
            'accent_preset',
            'appearance.accent',
            'appearance',
            'appearance.theme',
            'settings.appearance.accent',
            s.accentPreset,
            const [
              EngineSettingChoice(
                value: 'brass',
                labelKey: 'settings.appearance.accent_brass',
              ),
              EngineSettingChoice(
                value: 'wax',
                labelKey: 'settings.appearance.accent_wax',
              ),
              EngineSettingChoice(
                value: 'umber',
                labelKey: 'settings.appearance.accent_umber',
              ),
              EngineSettingChoice(
                value: 'ochre',
                labelKey: 'settings.appearance.accent_ochre',
              ),
              EngineSettingChoice(
                value: 'pine',
                labelKey: 'settings.appearance.accent_pine',
              ),
              EngineSettingChoice(
                value: 'cobalt',
                labelKey: 'settings.appearance.accent_cobalt',
              ),
              EngineSettingChoice(
                value: 'slate',
                labelKey: 'settings.appearance.accent_slate',
              ),
              EngineSettingChoice(
                value: 'plum',
                labelKey: 'settings.appearance.accent_plum',
              ),
              EngineSettingChoice(
                value: 'custom',
                labelKey: 'settings.appearance.custom_accent_hex',
              ),
            ],
            presentation: EngineChoicePresentation.searchableDropdown,
          ),
          _textRow(
            'custom_accent_hex',
            'appearance.custom_accent_hex',
            'appearance',
            'appearance.theme',
            'settings.appearance.custom_accent_hex',
            s.customAccentHex,
            placeholder: 'placeholder.hex_color',
          ),
        ],
      ),
      _sec(
        'appearance.typography',
        'appearance',
        'settings.appearance.typography_section',
        [
          _sliderRow(
            'font_size_px',
            'appearance.font_size',
            'appearance',
            'appearance.typography',
            'settings.appearance.font_size',
            s.fontSizePx.clamp(12, 28),
            12,
            28,
            1,
            14,
            unitKey: 'settings.appearance.px_unit',
            slashVerb: '/font-size',
          ),
          _sliderRow(
            'line_height_bps',
            'appearance.line_spacing',
            'appearance',
            'appearance.typography',
            'settings.appearance.line_spacing',
            s.lineHeightBps.clamp(13000, 20000),
            13000,
            20000,
            500,
            16000,
            scaleDivisor: 10000,
          ),
          _sliderRow(
            'reading_width_px',
            'appearance.reading_width',
            'appearance',
            'appearance.typography',
            'settings.appearance.reading_width_label',
            s.readingWidthPx.clamp(600, 1120),
            600,
            1120,
            20,
            760,
            unitKey: 'settings.appearance.px_unit',
          ),
        ],
      ),
      _sec(
        'appearance.layout',
        'appearance',
        'settings.appearance.layout_section',
        [
          _choiceRow(
            'chat_density',
            'appearance.chat_density',
            'appearance',
            'appearance.layout',
            'settings.appearance.chat_density',
            ui.chatDensity.name,
            const [
              EngineSettingChoice(
                value: 'compact',
                labelKey: 'settings.appearance.density_compact',
              ),
              EngineSettingChoice(
                value: 'balanced',
                labelKey: 'settings.appearance.density_balanced',
              ),
              EngineSettingChoice(
                value: 'detailed',
                labelKey: 'settings.appearance.density_detailed',
              ),
            ],
            slashVerb: '/density',
          ),
          _choiceRow(
            'code_wrap_mode',
            'appearance.code_wrap',
            'appearance',
            'appearance.layout',
            'settings.appearance.code_wrap',
            s.codeWrapMode,
            const [
              EngineSettingChoice(
                value: 'auto',
                labelKey: 'settings.appearance.code_wrap_auto',
              ),
              EngineSettingChoice(
                value: 'on',
                labelKey: 'settings.appearance.code_wrap_on',
              ),
              EngineSettingChoice(
                value: 'off',
                labelKey: 'settings.appearance.code_wrap_off',
              ),
            ],
            desc: 'settings.appearance.code_wrap_hint',
            slashVerb: '/code-wrap',
          ),
          _toggleRow(
            'show_token_metrics',
            'appearance.show_tokens',
            'appearance',
            'appearance.layout',
            'settings.appearance.show_tokens',
            s.showTokenMetrics,
          ),
          _choiceRow(
            'reduce_motion_override',
            'appearance.motion',
            'appearance',
            'appearance.layout',
            'settings.appearance.motion',
            s.reduceMotionOverride ? 'reduced' : 'smooth',
            const [
              EngineSettingChoice(
                value: 'smooth',
                labelKey: 'settings.appearance.motion_smooth',
              ),
              EngineSettingChoice(
                value: 'reduced',
                labelKey: 'settings.appearance.motion_reduced',
              ),
            ],
            slashVerb: '/motion',
          ),
        ],
      ),
      _sec(
        'default_models.behavior',
        'default_models',
        'settings.default_models.auto_compact',
        [
          _sliderRow(
            'auto_compact_at_percent',
            'providers.auto_compact',
            'default_models',
            'default_models.behavior',
            'settings.default_models.auto_compact',
            s.autoCompactAtPercent.clamp(50, 95),
            50,
            95,
            5,
            85,
            unitKey: 'settings.default_models.auto_compact_unit',
            slashVerb: '/compact-at',
          ),
          _choiceRow(
            'reasoning_effort',
            'providers.reasoning_effort',
            'default_models',
            'default_models.behavior',
            'chat.reasoning_effort',
            s.reasoningEffort,
            const [
              EngineSettingChoice(
                value: 'adaptive',
                labelKey: '',
                literalLabel: 'Adaptive',
              ),
              EngineSettingChoice(
                value: 'off',
                labelKey: '',
                literalLabel: 'Off',
              ),
              EngineSettingChoice(
                value: 'minimal',
                labelKey: '',
                literalLabel: 'Minimal',
              ),
              EngineSettingChoice(
                value: 'low',
                labelKey: '',
                literalLabel: 'Low',
              ),
              EngineSettingChoice(
                value: 'medium',
                labelKey: '',
                literalLabel: 'Medium',
              ),
              EngineSettingChoice(
                value: 'high',
                labelKey: '',
                literalLabel: 'High',
              ),
              EngineSettingChoice(
                value: 'xhigh',
                labelKey: '',
                literalLabel: 'Extra high',
              ),
              EngineSettingChoice(
                value: 'max',
                labelKey: '',
                literalLabel: 'Max',
              ),
            ],
            presentation: EngineChoicePresentation.searchableDropdown,
            slashVerb: '/thinking',
          ),
        ],
      ),
      _sec('trust.budget', 'trust', 'settings.trust.ceiling_heading', [
        _toggleRow(
          'wallet_unlimited',
          'trust.unlimited',
          'trust',
          'trust.budget',
          'settings.budget.unlimited_toggle',
          s.walletDailyCeilingMicros == null,
        ),
        _textRow(
          'wallet_daily_ceiling_micros',
          'trust.daily_limit',
          'trust',
          'trust.budget',
          'settings.budget.custom_amount',
          s.walletDailyCeilingMicros == null
              ? '10.00'
              : (s.walletDailyCeilingMicros! / 1000000).toStringAsFixed(2),
          placeholder: 'placeholder.amount_usd',
        ),
      ]),
      _sec('trust.prices', 'trust', 'settings.prices.heading', [
        _toggleRow(
          'pricing_auto_refresh',
          'trust.prices_auto_refresh',
          'trust',
          'trust.prices',
          'settings.prices.auto_refresh',
          s.pricingAutoRefresh,
          desc: 'settings.prices.auto_refresh_hint',
        ),
      ]),
      _sec('trust.privacy', 'trust', 'settings.trust.privacy_heading', [
        _toggleRow(
          'provider_stateless_default',
          'trust.stateless',
          'trust',
          'trust.privacy',
          'settings.trust.stateless',
          s.providerStatelessDefault,
          desc: 'settings.trust.stateless_hint',
          slashVerb: '/private',
        ),
        _toggleRow(
          'mask_window_title',
          'trust.mask_titles',
          'trust',
          'trust.privacy',
          'settings.trust.mask_titles',
          s.maskWindowTitleAndNotifications,
          desc: 'settings.trust.mask_titles_hint',
        ),
      ]),
      _sec('trust.preset', 'trust', 'settings.trust.preset_heading', [
        _choiceRow(
          'trust_preset',
          'trust.preset',
          'trust',
          'trust.preset',
          'settings.trust.preset_row_label',
          s.trustPreset,
          const [
            EngineSettingChoice(
              value: 'off',
              labelKey: 'settings.trust.off_label',
            ),
            EngineSettingChoice(
              value: 'strict',
              labelKey: 'settings.trust.parchment',
            ),
            EngineSettingChoice(
              value: 'guided_craft',
              labelKey: 'settings.trust.guided',
            ),
            EngineSettingChoice(
              value: 'unchained_sandbox',
              labelKey: 'settings.trust.unchained',
            ),
          ],
          slashVerb: '/trust',
        ),
      ]),
      _sec(
        'agent.workspace',
        'agent',
        'settings.subtab.agent.workspace_tools',
        [
          _toggleRow(
            'persistent_mode',
            'agent.persistent_mode',
            'agent',
            'agent.workspace',
            'settings.agent.persistent_mode',
            s.persistentMode,
            desc: 'settings.agent.persistent_mode_hint',
            slashVerb: '/persistent',
          ),
        ],
      ),
      _sec('agent.sleep', 'agent', 'settings.sleep.section_title', [
        _toggleRow(
          'keep_awake_while_running',
          'agent.keep_awake',
          'agent',
          'agent.sleep',
          'settings.sleep.keep_awake',
          s.keepAwakeWhileRunning,
        ),
        _toggleRow(
          'daemon_keep_alive_when_active',
          'agent.daemon_keep_alive',
          'agent',
          'agent.sleep',
          'settings.sleep.daemon_active',
          s.daemonKeepAliveWhenActive,
          desc: 'settings.sleep.daemon_active_desc',
          platform: EngineSettingPlatform.desktop,
        ),
        _toggleRow(
          'windows_keep_awake_on_battery',
          'agent.windows_battery',
          'agent',
          'agent.sleep',
          'settings.sleep.windows_battery',
          s.windowsKeepAwakeOnBattery,
          desc: 'settings.sleep.windows_battery_desc',
          platform: EngineSettingPlatform.windows,
        ),
        _choiceRow(
          'unattended_policy',
          'agent.unattended_policy',
          'agent',
          'agent.sleep',
          'settings.sleep.unattended_policy',
          s.unattendedPolicy,
          const [
            EngineSettingChoice(
              value: 'pause_and_notify',
              labelKey: 'settings.sleep.policy_pause',
            ),
            EngineSettingChoice(
              value: 'deny_tier2_and_continue',
              labelKey: 'settings.sleep.policy_deny',
            ),
            EngineSettingChoice(
              value: 'sandbox_worktree_auto',
              labelKey: 'settings.sleep.policy_sandbox',
            ),
          ],
        ),
        _toggleRow(
          'android_keep_ready',
          'agent.android_keep_ready',
          'agent',
          'agent.sleep',
          'settings.sleep.android_keep_ready',
          s.androidKeepReady,
          desc: 'settings.sleep.android_keep_ready_desc',
          platform: EngineSettingPlatform.android,
        ),
      ]),
      _sec('agent.device', 'agent', 'settings.subtab.agent.device', [
        _toggleRow(
          'computer_use_enabled',
          'agent.computer_use',
          'agent',
          'agent.device',
          'settings.agent.computer_use',
          ui.computerUseEnabled,
          desc: 'settings.agent.computer_use_hint',
          platform: EngineSettingPlatform.desktopNonWayland,
        ),
        _toggleRow(
          'termux_bridge_enabled',
          'agent.termux',
          'agent',
          'agent.device',
          'settings.agent.termux_title',
          s.termuxBridgeEnabled,
          platform: EngineSettingPlatform.android,
        ),
      ]),
      _sec('data.updates', 'data', 'settings.ota.section_title', [
        _toggleRow(
          'ota_auto_check',
          'updates.auto_check',
          'data',
          'data.updates',
          'settings.ota.auto_check',
          s.otaAutoCheck,
        ),
        _choiceRow(
          'ota_channel',
          'updates.channel',
          'data',
          'data.updates',
          'settings.ota.channel',
          s.otaChannel,
          const [
            EngineSettingChoice(
              value: 'stable',
              labelKey: 'settings.ota.channel_stable',
            ),
            EngineSettingChoice(
              value: 'beta',
              labelKey: 'settings.ota.channel_beta',
            ),
          ],
        ),
        _textRow(
          'ota_feed_url',
          'updates.feed_url',
          'data',
          'data.updates',
          'settings.ota.feed_url',
          s.otaFeedUrl,
          desc: 'settings.ota.repo_hint',
        ),
      ]),
      _sec('data.storage', 'data', 'settings.storage.section_title', [
        const EngineSettingRowSpec(
          id: 'reset_user_settings',
          anchorKey: 'updates.reset_settings',
          tab: 'data',
          sectionId: 'data.storage',
          labelKey: 'settings.storage.reset_settings',
          descriptionKey: 'settings.storage.reset_settings_hint',
          platform: EngineSettingPlatform.all,
          control: EngineActionControlSpec(
            actionId: 'reset_user_settings',
            labelKey: 'settings.storage.reset_settings_action',
            destructive: true,
          ),
        ),
      ]),
    ],
  );
}

EngineSettingMutationResult applyStubSettingMutation(
  RecordingStubGateway gw,
  EngineSettingMutation mutation,
) {
  final j = mutation.toWireMap();
  final valObj = (j['value']! as Map).cast<String, Object?>();
  final raw = valObj['value'];
  var s = gw.settings;
  final existingUi = gw.kvMeta[kUiPrefsKvKey];
  final uiMap = existingUi != null && existingUi.isNotEmpty
      ? (jsonDecode(existingUi) as Map).cast<String, Object?>()
      : Map<String, Object?>.of(const UiDisplayPrefs().toWireMap());

  switch (mutation.id) {
    case 'user_display_name':
      s = s.copyWith(userDisplayName: (raw! as String).trim());
    case 'locale':
      s = s.copyWith(locale: raw! as String);
    case 'send_on_enter':
      s = s.copyWith(sendOnEnter: raw! as bool);
    case 'theme':
      s = s.copyWith(theme: raw! as String);
    case 'accent_preset':
      final preset = (raw! as String).trim();
      const valid = {
        'brass',
        'wax',
        'pine',
        'cobalt',
        'plum',
        'custom',
        'preset',
      };
      if (!valid.contains(preset)) {
        throw StateError(
          'diag.validation.invalid_input:setting_invalid_accent',
        );
      }
      s = s.copyWith(accentPreset: preset);
    case 'custom_accent_hex':
      final clean = (raw! as String).trim().replaceFirst('#', '');
      if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(clean)) {
        throw StateError(
          'diag.validation.invalid_input:setting_invalid_hex_color',
        );
      }
      s = s.copyWith(
        accentPreset: 'custom',
        customAccentHex: '#${clean.toUpperCase()}',
      );
    case 'font_size_px':
      final n = raw! as int;
      if (n < 12 || n > 28)
        throw StateError('diag.validation.invalid_input:font_size_px');
      s = s.copyWith(fontSizePx: n);
    case 'line_height_bps':
      s = s.copyWith(lineHeightBps: raw! as int);
    case 'reading_width_px':
      s = s.copyWith(readingWidthPx: raw! as int);
    case 'code_wrap_mode':
      s = s.copyWith(codeWrapMode: raw! as String);
    case 'show_token_metrics':
      s = s.copyWith(showTokenMetrics: raw! as bool);
    case 'reduce_motion_override':
      s = s.copyWith(reduceMotionOverride: raw == true || raw == 'reduced');
    case 'auto_compact_at_percent':
      s = s.copyWith(autoCompactAtPercent: raw! as int);
    case 'reasoning_effort':
      s = s.copyWith(reasoningEffort: (raw! as String).trim().toLowerCase());
    case 'wallet_unlimited':
      final unlimited = raw! as bool;
      s = unlimited
          ? s.copyWith(setWalletUnlimited: true)
          : s.copyWith(
              walletDailyCeilingMicros: s.walletDailyCeilingMicros ?? 10000000,
            );
    case 'wallet_daily_ceiling_micros':
      if (raw == null) {
        s = s.copyWith(setWalletUnlimited: true);
      } else if (raw is int) {
        if (raw <= 0) {
          throw StateError(
            'diag.validation.invalid_input:setting_budget_non_positive',
          );
        }
        s = s.copyWith(walletDailyCeilingMicros: raw);
      } else if (raw is String) {
        final parsed = FolioController.parseUsdToMicros(raw);
        if (parsed == null || parsed <= 0) {
          throw StateError(
            'diag.validation.invalid_input:setting_budget_invalid',
          );
        }
        s = s.copyWith(walletDailyCeilingMicros: parsed);
      }
    case 'pricing_auto_refresh':
      s = s.copyWith(pricingAutoRefresh: raw! as bool);
    case 'provider_stateless_default':
      s = s.copyWith(providerStatelessDefault: raw! as bool);
    case 'mask_window_title':
      s = s.copyWith(maskWindowTitleAndNotifications: raw! as bool);
    case 'clock_format':
      final v = (raw! as String).trim();
      if (v != '24h' && v != '12h' && v != 'system') {
        throw StateError(
          'diag.validation.invalid_input:setting_invalid_clock_format',
        );
      }
      s = s.copyWith(clockFormat: v);
    case 'trust_preset':
      s = s.copyWith(trustPreset: raw! as String);
    case 'keep_awake_while_running':
      s = s.copyWith(keepAwakeWhileRunning: raw! as bool);
    case 'daemon_keep_alive_when_active':
      s = s.copyWith(daemonKeepAliveWhenActive: raw! as bool);
    case 'windows_keep_awake_on_battery':
      s = s.copyWith(windowsKeepAwakeOnBattery: raw! as bool);
    case 'unattended_policy':
      s = s.copyWith(unattendedPolicy: raw! as String);
    case 'android_keep_ready':
      s = s.copyWith(androidKeepReady: raw! as bool);
    case 'termux_bridge_enabled':
      s = s.copyWith(termuxBridgeEnabled: raw! as bool);
    case 'persistent_mode':
      s = s.copyWith(persistentMode: raw! as bool);
    case 'ota_auto_check':
      s = s.copyWith(otaAutoCheck: raw! as bool);
    case 'ota_channel':
      s = s.copyWith(otaChannel: raw! as String);
    case 'ota_feed_url':
      final feed = (raw! as String).trim();
      final slugOk = RegExp(r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$')
          .hasMatch(feed);
      final httpsOk =
          feed.startsWith('https://') &&
          feed.length > 8 &&
          !feed.startsWith('https:///');
      if (feed.isNotEmpty && !slugOk && !httpsOk) {
        throw StateError(
          'diag.validation.invalid_input:setting_invalid_ota_feed_url',
        );
      }
      s = s.copyWith(otaFeedUrl: feed);
    case 'prose_font_family':
      s = s.copyWith(proseFontFamily: (raw! as String).trim());
    case 'prose_font_path':
      s = s.copyWith(proseFontPath: (raw! as String).trim());
    case 'mono_font_family':
      s = s.copyWith(monoFontFamily: (raw! as String).trim());
    case 'mono_font_path':
      s = s.copyWith(monoFontPath: (raw! as String).trim());
    case 'sidebar_open':
      s = s.copyWith(sidebarOpen: raw! as bool);
    case 'active_provider_id':
      s = s.copyWith(activeProviderId: (raw! as String).trim());
    case 'active_model_id':
      s = s.copyWith(activeModelId: (raw! as String).trim());
    case 'window_bounds_json':
      final bounds = (raw! as String).trim();
      if (bounds.isNotEmpty && jsonDecode(bounds) is! Map) {
        throw StateError(
          'diag.validation.invalid_input:setting_invalid_window_bounds',
        );
      }
      s = s.copyWith(windowBoundsJson: bounds);
    case 'custom_shortcuts_json':
      final sc = (raw! as String).trim();
      if (sc.isNotEmpty && jsonDecode(sc) is! Map) {
        throw StateError(
          'diag.validation.invalid_input:setting_invalid_custom_shortcuts',
        );
      }
      s = s.copyWith(customShortcutsJson: sc);
    case 'user_avatar_path':
      s = s.copyWith(userAvatarPath: (raw! as String).trim());
    case 'disabled_thinking_levels':
      final dt = (raw! as String).trim();
      if (dt.isEmpty) {
        s = s.copyWith(disabledThinkingLevels: const <String>[]);
      } else {
        final decoded = jsonDecode(dt);
        if (decoded is! List) {
          throw StateError(
            'diag.validation.invalid_input:setting_invalid_disabled_thinking_levels',
          );
        }
        final list =
            decoded
                .map((e) => (e as String).trim().toLowerCase())
                .toSet()
                .toList()
              ..sort();
        s = s.copyWith(disabledThinkingLevels: list);
      }
    case 'custom_theme_json':
      final ct = (raw! as String).trim();
      if (ct.isEmpty) {
        uiMap.remove('customTheme');
      } else {
        final decoded = jsonDecode(ct);
        if (decoded is! Map) {
          throw StateError(
            'diag.validation.invalid_input:setting_invalid_custom_theme',
          );
        }
        final obj = decoded.cast<String, Object?>();
        final autoContrast = obj['autoContrast'] as bool? ?? true;
        final hasTokens = obj.entries.any(
          (e) =>
              e.key != 'autoContrast' &&
              e.value is String &&
              (e.value! as String).trim().isNotEmpty,
        );
        if (!hasTokens && autoContrast) {
          uiMap.remove('customTheme');
        } else {
          uiMap['customTheme'] = obj;
        }
      }
    case 'reset_user_settings':
      s = const EngineSettings();
    default:
      final uiKey = _kStubUiPrefKeys[mutation.id];
      if (uiKey != null) uiMap[uiKey] = raw;
  }

  gw.settings = s;
  final uiJson = jsonEncode(uiMap);
  gw.kvMeta[kUiPrefsKvKey] = uiJson;
  final nextUiPrefs = UiDisplayPrefs.fromWireMap(uiMap);
  return EngineSettingMutationResult(
    settings: s,
    uiPrefs: nextUiPrefs,
    uiPrefsJson: uiJson,
    projection: buildStubSettingsProjection(gw)
        .copyWith(settings: s, uiPrefs: nextUiPrefs),
  );
}

const Map<String, String> _kStubUiPrefKeys = <String, String>{
  'chat_density': 'chatDensity',
  'show_user_avatar': 'showUserAvatar',
  'code_syntax_theme_light': 'codeSyntaxThemeLight',
  'code_syntax_theme_dark': 'codeSyntaxThemeDark',
  'auto_collapse_thinking': 'autoCollapseThinking',
  'confirm_before_regenerating': 'confirmBeforeRegenerating',
  'collapse_long_messages': 'collapseLongMessages',
  'follow_while_streaming': 'followWhileStreaming',
  'new_chat_on_launch': 'newChatOnLaunch',
  'new_chat_on_assistant_switch': 'newChatOnAssistantSwitch',
  'new_chat_after_delete': 'newChatAfterDelete',
  'confirm_before_deleting_chat': 'confirmBeforeDeletingChat',
  'message_nav_visibility': 'messageNavVisibility',
  'render_user_markdown': 'renderUserMarkdown',
  'render_math_formulas': 'renderMathFormulas',
  'auto_collapse_code_blocks': 'autoCollapseCodeBlocks',
  'desktop_notify_on_complete': 'desktopNotifyOnComplete',
  'desktop_notify_on_approval': 'desktopNotifyOnApproval',
  'desktop_notify_on_failure': 'desktopNotifyOnFailure',
  'desktop_notify_sound': 'desktopNotifySound',
  'run_on_startup': 'runOnStartup',
  'system_tray_enabled': 'systemTrayEnabled',
  'computer_use_enabled': 'computerUseEnabled',
};

EngineSettingSectionSpec _sec(
  String id,
  String tab,
  String titleKey,
  List<EngineSettingRowSpec> rows,
) => EngineSettingSectionSpec(id: id, tab: tab, titleKey: titleKey, rows: rows);

EngineSettingRowSpec _toggleRow(
  String id,
  String anchor,
  String tab,
  String sec,
  String label,
  bool value, {
  String? desc,
  EngineSettingPlatform platform = EngineSettingPlatform.all,
  String? slashVerb,
}) => EngineSettingRowSpec(
  id: id,
  anchorKey: anchor,
  tab: tab,
  sectionId: sec,
  labelKey: label,
  descriptionKey: desc,
  platform: platform,
  control: EngineToggleControlSpec(value: value),
  slashVerb: slashVerb,
);

EngineSettingRowSpec _choiceRow(
  String id,
  String anchor,
  String tab,
  String sec,
  String label,
  String value,
  List<EngineSettingChoice> choices, {
  EngineChoicePresentation presentation = EngineChoicePresentation.dropdown,
  String? desc,
  String? slashVerb,
}) => EngineSettingRowSpec(
  id: id,
  anchorKey: anchor,
  tab: tab,
  sectionId: sec,
  labelKey: label,
  descriptionKey: desc,
  platform: EngineSettingPlatform.all,
  control: EngineChoiceControlSpec(
    value: value,
    choices: choices,
    presentation: presentation,
  ),
  slashVerb: slashVerb,
);

EngineSettingRowSpec _sliderRow(
  String id,
  String anchor,
  String tab,
  String sec,
  String label,
  int value,
  int min,
  int max,
  int step,
  int def, {
  String? unitKey,
  int? scaleDivisor,
  String? slashVerb,
}) => EngineSettingRowSpec(
  id: id,
  anchorKey: anchor,
  tab: tab,
  sectionId: sec,
  labelKey: label,
  platform: EngineSettingPlatform.all,
  control: EngineSliderControlSpec(
    value: value,
    min: min,
    max: max,
    step: step,
    defaultValue: def,
    unitKey: unitKey,
    scaleDivisor: scaleDivisor,
  ),
  slashVerb: slashVerb,
);

String _normalizeThemeId(String raw) => switch (raw.trim()) {
  'system' => 'system',
  'deep_sepia' => 'deep_sepia',
  'night' => 'night',
  'pure_black' => 'pure_black',
  _ => 'day',
};

EngineSettingRowSpec _textRow(
  String id,
  String anchor,
  String tab,
  String sec,
  String label,
  String value, {
  String? desc,
  String? placeholder,
}) => EngineSettingRowSpec(
  id: id,
  anchorKey: anchor,
  tab: tab,
  sectionId: sec,
  labelKey: label,
  descriptionKey: desc,
  platform: EngineSettingPlatform.all,
  control: EngineTextControlSpec(value: value, placeholderKey: placeholder),
);
