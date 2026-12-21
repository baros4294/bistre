import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/markdown/markdown_folio_view.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_rows.dart';

const String _kCodeSample =
    'fn greet(name: &str) -> String { format!("Hello, {name}!") }';

const List<(String, L10nKey)> _kDisplayToggles = [
  ('show_model_icon', L10nKey.settingsPrefsShowModelIcon),
  ('show_model_name', L10nKey.settingsPrefsShowModelName),
  ('show_provider_model', L10nKey.settingsPrefsShowProviderModel),
  ('show_thinking', L10nKey.settingsPrefsShowThinking),
  ('show_tools', L10nKey.settingsPrefsShowTools),
  ('show_chat_dates', L10nKey.settingsPrefsShowChatDates),
  ('show_timestamps', L10nKey.settingsPrefsShowTimestamps),
  ('show_user_name', L10nKey.settingsPrefsShowUserName),
  ('show_sent_files', L10nKey.settingsPrefsShowSentFiles),
];

const List<(String, L10nKey)> _kRenderingToggles = [
  ('render_user_md', L10nKey.settingsPrefsRenderUserMd),
  ('render_math', L10nKey.settingsPrefsRenderMath),
  ('collapse_code', L10nKey.settingsPrefsCollapseCode),
];

const List<(String, L10nKey)> _kBehaviorToggles = [
  ('collapse_thinking', L10nKey.settingsPrefsCollapseThinking),
  ('confirm_regenerate', L10nKey.settingsPrefsConfirmRegenerate),
  ('collapse_long', L10nKey.settingsPrefsCollapseLong),
  ('follow_replies', L10nKey.settingsPrefsFollowReplies),
  ('new_chat_launch', L10nKey.settingsPrefsNewChatOnLaunch),
  ('new_chat_assistant', L10nKey.settingsPrefsNewChatOnAssistant),
  ('new_chat_delete', L10nKey.settingsPrefsNewChatAfterDelete),
  ('confirm_delete', L10nKey.settingsPrefsConfirmDelete),
];

bool _readBoolPref(UiDisplayPrefs p, String k) => switch (k) {
  'show_model_icon' => p.showModelIcon,
  'show_model_name' => p.showModelName,
  'show_provider_model' => p.showProviderAfterModel,
  'show_thinking' => p.showThinkingCards,
  'show_tools' => p.showToolCards,
  'show_chat_dates' => p.showChatListDates,
  'show_timestamps' => p.showUserTimestamp,
  'show_user_name' => p.showUserName,
  'show_sent_files' => p.showSentFiles,
  'render_user_md' => p.renderUserMarkdown,
  'render_math' => p.renderMathFormulas,
  'collapse_code' => p.autoCollapseCodeBlocks,
  'collapse_thinking' => p.autoCollapseThinking,
  'confirm_regenerate' => p.confirmBeforeRegenerating,
  'collapse_long' => p.collapseLongMessages,
  'follow_replies' => p.followWhileStreaming,
  'new_chat_launch' => p.newChatOnLaunch,
  'new_chat_assistant' => p.newChatOnAssistantSwitch,
  'new_chat_delete' => p.newChatAfterDelete,
  _ => p.confirmBeforeDeletingChat,
};

UiDisplayPrefs _writeBoolPref(UiDisplayPrefs p, String k, bool v) =>
    switch (k) {
      'show_model_icon' => p.copyWith(showModelIcon: v),
      'show_model_name' => p.copyWith(showModelName: v),
      'show_provider_model' => p.copyWith(showProviderAfterModel: v),
      'show_thinking' => p.copyWith(showThinkingCards: v),
      'show_tools' => p.copyWith(showToolCards: v),
      'show_chat_dates' => p.copyWith(showChatListDates: v),
      'show_timestamps' => p.copyWith(showUserTimestamp: v),
      'show_user_name' => p.copyWith(showUserName: v),
      'show_sent_files' => p.copyWith(showSentFiles: v),
      'render_user_md' => p.copyWith(renderUserMarkdown: v),
      'render_math' => p.copyWith(renderMathFormulas: v),
      'collapse_code' => p.copyWith(autoCollapseCodeBlocks: v),
      'collapse_thinking' => p.copyWith(autoCollapseThinking: v),
      'confirm_regenerate' => p.copyWith(confirmBeforeRegenerating: v),
      'collapse_long' => p.copyWith(collapseLongMessages: v),
      'follow_replies' => p.copyWith(followWhileStreaming: v),
      'new_chat_launch' => p.copyWith(newChatOnLaunch: v),
      'new_chat_assistant' => p.copyWith(newChatOnAssistantSwitch: v),
      'new_chat_delete' => p.copyWith(newChatAfterDelete: v),
      _ => p.copyWith(confirmBeforeDeletingChat: v),
    };

WidgetBuilder _toggleRow(
  BistreLocalizationController l10n,
  FolioController ctrl,
  String anchorKey,
  L10nKey key,
  bool value,
  UiDisplayPrefs Function(bool v) update, {
  ValueChanged<bool>? sideEffect,
  Widget? bottom,
}) =>
    (_) => SettingsToggleRow(
      anchorKey: anchorKey,
      label: l10n.t(key),
      value: value,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      bottom: bottom,
      onChanged: (v) {
        sideEffect?.call(v);
        unawaited(ctrl.saveUiPrefs(update(v), quiet: true));
      },
    );

List<WidgetBuilder> _desktopRows(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => [
  _toggleRow(
    l10n,
    ctrl,
    'appearance.desktop.notify',
    L10nKey.settingsDesktopNotify,
    p.desktopNotifyOnComplete,
    (v) => p.copyWith(desktopNotifyOnComplete: v),
  ),
  _toggleRow(
    l10n,
    ctrl,
    'appearance.desktop.notify_sound',
    L10nKey.settingsDesktopNotifySound,
    p.desktopNotifySound,
    (v) => p.copyWith(desktopNotifySound: v),
    bottom: Align(
      alignment: AlignmentDirectional.centerStart,
      child: EngravedButton(
        label: l10n.t(L10nKey.settingsDesktopNotifyPreview),
        compact: true,
        onPressed: () => unawaited(BistreDesktopHost.playNotificationSound()),
      ),
    ),
  ),
  if (Platform.isWindows || Platform.isLinux) ...[
    _toggleRow(
      l10n,
      ctrl,
      'appearance.desktop.run_startup',
      L10nKey.settingsDesktopRunStartup,
      p.runOnStartup,
      (v) => p.copyWith(runOnStartup: v),
      sideEffect: (v) => unawaited(BistreDesktopHost.setAutoStart(v)),
    ),
    _toggleRow(
      l10n,
      ctrl,
      'appearance.desktop.system_tray',
      L10nKey.settingsDesktopSystemTray,
      p.systemTrayEnabled,
      (v) => p.copyWith(systemTrayEnabled: v),
      sideEffect: (v) => unawaited(BistreDesktopHost.setTrayEnabled(v)),
    ),
  ],
];

/// Lazy sliver version of [AppearancePreferencesExtra] used inside `SliverDisclosureReveal`
/// so expanding "More display options" builds only the rows currently in view on frame 1.
Widget buildAppearancePreferencesExtraSliver(
  BuildContext context,
  FolioController ctrl,
) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final p = ctrl.uiPrefs;

  List<WidgetBuilder> toggles(List<(String, L10nKey)> specs) => [
    for (final (k, l) in specs)
      _toggleRow(
        l10n,
        ctrl,
        'appearance.prefs.$k',
        l,
        _readBoolPref(p, k),
        (v) => _writeBoolPref(p, k, v),
      ),
  ];

  final sections = <(L10nKey, List<WidgetBuilder>)>[
    (
      L10nKey.settingsPrefsDisplayHeading,
      [
        (_) => SettingsDropdownRow<String>(
          anchorKey: 'appearance.prefs.message_nav',
          dropdownKey: const ValueKey<String>('prefs_message_nav_dropdown'),
          label: l10n.t(L10nKey.settingsPrefsMessageNav),
          selected: p.messageNavVisibility,
          onSelected: (v) => unawaited(
            ctrl.saveUiPrefs(p.copyWith(messageNavVisibility: v), quiet: true),
          ),
          options: settingsDropdownOptions<String>(
            l10n,
            const <(String, L10nKey)>[
              ('always', L10nKey.settingsPrefsNavAlways),
              ('while_scrolling', L10nKey.settingsPrefsNavScrolling),
              ('hidden', L10nKey.settingsPrefsNavHidden),
            ],
          ),
        ),
        ...toggles(_kDisplayToggles),
      ],
    ),
    (
      L10nKey.settingsPrefsRenderingHeading,
      [
        ...toggles(_kRenderingToggles),
        (_) => _buildSyntaxThemeRow(theme, l10n, ctrl, p),
      ],
    ),
    (L10nKey.settingsPrefsBehaviorHeading, toggles(_kBehaviorToggles)),
    if (Platform.isWindows || Platform.isLinux || Platform.isAndroid)
      (L10nKey.settingsDesktopHeading, _desktopRows(l10n, ctrl, p)),
  ];

  return SliverMainAxisGroup(
    slivers: [
      for (final (titleKey, rows) in sections) ...[
        const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s24)),
        SliverSettingsSection(
          title: l10n.t(titleKey),
          itemCount: rows.length,
          itemBuilder: (ctx, i) => rows[i](ctx),
        ),
      ],
    ],
  );
}

Widget _buildSyntaxThemeRow(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) {
  final activeSyntaxId = theme.isDark
      ? p.codeSyntaxThemeDark
      : p.codeSyntaxThemeLight;
  return BistreSettingRow(
    anchorKey: 'appearance.prefs.syntax_theme',
    label: l10n.t(L10nKey.settingsPrefsSyntaxTheme),
    trailing: BistreDropdown<String>(
      key: const ValueKey<String>('prefs_syntax_theme_dropdown'),
      semanticsLabel: l10n.t(L10nKey.settingsPrefsSyntaxTheme),
      selected: activeSyntaxId,
      preferAbove: true,
      onSelected: (id) => unawaited(
        ctrl.saveUiPrefs(
          theme.isDark
              ? p.copyWith(codeSyntaxThemeDark: id)
              : p.copyWith(codeSyntaxThemeLight: id),
          quiet: true,
        ),
      ),
      options: settingsDropdownOptions<String>(l10n, const <(String, L10nKey)>[
        ('', L10nKey.settingsPrefsSyntaxThemeAuto),
        ('sepia_warm', L10nKey.settingsPrefsSyntaxThemeSepiaWarm),
        ('github_light', L10nKey.settingsPrefsSyntaxThemeGithubLight),
        ('espresso_amber', L10nKey.settingsPrefsSyntaxThemeEspressoAmber),
        ('slate_dark', L10nKey.settingsPrefsSyntaxThemeSlateDark),
      ]),
    ),
    bottom: DecoratedBox(
      decoration: BoxDecoration(
        color: theme.codeCardSurface,
        borderRadius: BistreRadius.control,
        border: Border.all(color: theme.borderHairline),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.all(10),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Text.rich(
            highlightCodeSpans(
              _kCodeSample,
              theme,
              syntaxThemeIdOverride: activeSyntaxId,
            ),
          ),
        ),
      ),
    ),
  );
}
