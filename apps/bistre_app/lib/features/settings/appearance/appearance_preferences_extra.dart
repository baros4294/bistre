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

/// Lazy sliver version of [AppearancePreferencesExtra] used inside `SliverDisclosureReveal`
/// so expanding "More display options" builds only the rows currently in view on frame 1.
Widget buildAppearancePreferencesExtraSliver(
  BuildContext context,
  FolioController ctrl,
) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final p = ctrl.uiPrefs;

  final sections = <(L10nKey, List<WidgetBuilder>)>[
    (L10nKey.settingsPrefsDisplayHeading, _displayRowBuilders(l10n, ctrl, p)),
    (
      L10nKey.settingsPrefsRenderingHeading,
      _renderingRowBuilders(theme, l10n, ctrl, p),
    ),
    (L10nKey.settingsPrefsBehaviorHeading, _behaviorRowBuilders(l10n, ctrl, p)),
    if (Platform.isWindows || Platform.isLinux || Platform.isAndroid)
      (L10nKey.settingsDesktopHeading, _desktopRowBuilders(l10n, ctrl, p)),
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

WidgetBuilder _toggleRow(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
  String anchorKey,
  L10nKey key,
  String field, {
  ValueChanged<bool>? sideEffect,
  Widget? bottom,
}) =>
    (_) => SettingsToggleRow(
      anchorKey: anchorKey,
      label: l10n.t(key),
      value: p.flag(field),
      reduceMotionOverride: ctrl.reduceMotionOverride,
      bottom: bottom,
      onChanged: (v) {
        sideEffect?.call(v);
        unawaited(ctrl.saveUiPrefs(p.withFlag(field, v), quiet: true));
      },
    );

List<WidgetBuilder> _prefToggles(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
  List<(String, L10nKey, String)> specs,
) => <WidgetBuilder>[
  for (final (suffix, key, field) in specs)
    _toggleRow(l10n, ctrl, p, 'appearance.prefs.$suffix', key, field),
];

List<WidgetBuilder> _displayRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => <WidgetBuilder>[
  (_) => SettingsDropdownRow<String>(
    anchorKey: 'appearance.prefs.message_nav',
    dropdownKey: const ValueKey<String>('prefs_message_nav_dropdown'),
    label: l10n.t(L10nKey.settingsPrefsMessageNav),
    selected: p.messageNavVisibility,
    onSelected: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(messageNavVisibility: v), quiet: true),
    ),
    options: settingsDropdownOptions<String>(l10n, const <(String, L10nKey)>[
      ('always', L10nKey.settingsPrefsNavAlways),
      ('while_scrolling', L10nKey.settingsPrefsNavScrolling),
      ('hidden', L10nKey.settingsPrefsNavHidden),
    ]),
  ),
  ..._prefToggles(l10n, ctrl, p, const [
    ('show_model_icon', L10nKey.settingsPrefsShowModelIcon, 'showModelIcon'),
    ('show_model_name', L10nKey.settingsPrefsShowModelName, 'showModelName'),
    (
      'show_provider_model',
      L10nKey.settingsPrefsShowProviderModel,
      'showProviderAfterModel',
    ),
    ('show_thinking', L10nKey.settingsPrefsShowThinking, 'showThinkingCards'),
    ('show_tools', L10nKey.settingsPrefsShowTools, 'showToolCards'),
    (
      'show_chat_dates',
      L10nKey.settingsPrefsShowChatDates,
      'showChatListDates',
    ),
    (
      'show_timestamps',
      L10nKey.settingsPrefsShowTimestamps,
      'showUserTimestamp',
    ),
    ('show_user_name', L10nKey.settingsPrefsShowUserName, 'showUserName'),
    ('show_sent_files', L10nKey.settingsPrefsShowSentFiles, 'showSentFiles'),
  ]),
];

List<WidgetBuilder> _renderingRowBuilders(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => <WidgetBuilder>[
  ..._prefToggles(l10n, ctrl, p, const [
    ('render_user_md', L10nKey.settingsPrefsRenderUserMd, 'renderUserMarkdown'),
    ('render_math', L10nKey.settingsPrefsRenderMath, 'renderMathFormulas'),
    (
      'collapse_code',
      L10nKey.settingsPrefsCollapseCode,
      'autoCollapseCodeBlocks',
    ),
  ]),
  (_) => _buildSyntaxThemeRow(theme, l10n, ctrl, p),
];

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

List<WidgetBuilder> _behaviorRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => _prefToggles(l10n, ctrl, p, const [
  (
    'collapse_thinking',
    L10nKey.settingsPrefsCollapseThinking,
    'autoCollapseThinking',
  ),
  (
    'confirm_regenerate',
    L10nKey.settingsPrefsConfirmRegenerate,
    'confirmBeforeRegenerating',
  ),
  ('collapse_long', L10nKey.settingsPrefsCollapseLong, 'collapseLongMessages'),
  (
    'follow_replies',
    L10nKey.settingsPrefsFollowReplies,
    'followWhileStreaming',
  ),
  ('new_chat_launch', L10nKey.settingsPrefsNewChatOnLaunch, 'newChatOnLaunch'),
  (
    'new_chat_assistant',
    L10nKey.settingsPrefsNewChatOnAssistant,
    'newChatOnAssistantSwitch',
  ),
  (
    'new_chat_delete',
    L10nKey.settingsPrefsNewChatAfterDelete,
    'newChatAfterDelete',
  ),
  (
    'confirm_delete',
    L10nKey.settingsPrefsConfirmDelete,
    'confirmBeforeDeletingChat',
  ),
]);

List<WidgetBuilder> _desktopRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => <WidgetBuilder>[
  _toggleRow(
    l10n,
    ctrl,
    p,
    'appearance.desktop.notify',
    L10nKey.settingsDesktopNotify,
    'desktopNotifyOnComplete',
  ),
  _toggleRow(
    l10n,
    ctrl,
    p,
    'appearance.desktop.notify_sound',
    L10nKey.settingsDesktopNotifySound,
    'desktopNotifySound',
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
      p,
      'appearance.desktop.run_startup',
      L10nKey.settingsDesktopRunStartup,
      'runOnStartup',
      sideEffect: (v) => unawaited(BistreDesktopHost.setAutoStart(v)),
    ),
    _toggleRow(
      l10n,
      ctrl,
      p,
      'appearance.desktop.system_tray',
      L10nKey.settingsDesktopSystemTray,
      'systemTrayEnabled',
      sideEffect: (v) => unawaited(BistreDesktopHost.setTrayEnabled(v)),
    ),
  ],
];
