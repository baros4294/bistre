import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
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
  final json = p.toJson();

  final sections = <(L10nKey, List<WidgetBuilder>)>[
    (
      L10nKey.settingsPrefsDisplayHeading,
      [
        (_) => settingsDropdownRow<String>(
          anchorKey: 'appearance.prefs.message_nav',
          dropdownKey: const ValueKey('prefs_message_nav_dropdown'),
          label: l10n.t(L10nKey.settingsPrefsMessageNav),
          selected: p.messageNavVisibility,
          onSelected: (v) => unawaited(
            ctrl.saveUiPrefs(p.copyWith(messageNavVisibility: v), quiet: true),
          ),
          options: settingsDropdownOptions(l10n, const [
            ('always', L10nKey.settingsPrefsNavAlways),
            ('while_scrolling', L10nKey.settingsPrefsNavScrolling),
            ('hidden', L10nKey.settingsPrefsNavHidden),
          ]),
        ),
        ..._toggleRows(l10n, ctrl, json, _kDisplayToggles),
      ],
    ),
    (
      L10nKey.settingsPrefsRenderingHeading,
      [
        ..._toggleRows(l10n, ctrl, json, _kRenderingToggles),
        (_) => _buildSyntaxThemeRow(theme, l10n, ctrl, p),
      ],
    ),
    (
      L10nKey.settingsPrefsBehaviorHeading,
      _toggleRows(l10n, ctrl, json, _kBehaviorToggles),
    ),
    if (Platform.isWindows || Platform.isLinux || Platform.isAndroid)
      (L10nKey.settingsDesktopHeading, _desktopRowBuilders(l10n, ctrl, json)),
  ];

  return SliverMainAxisGroup(
    slivers: [
      for (final (titleKey, rows) in sections) ...[
        const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s24)),
        buildSliverSettingsSection(
          theme,
          title: l10n.t(titleKey),
          itemCount: rows.length,
          itemBuilder: (ctx, i) => rows[i](ctx),
        ),
      ],
    ],
  );
}

WidgetBuilder _toggleBuilder(
  BistreLocalizationController l10n,
  FolioController ctrl,
  Map<String, Object?> json,
  String anchorKey,
  L10nKey key,
  String field, {
  ValueChanged<bool>? sideEffect,
  Widget? bottom,
}) =>
    (_) => settingsToggleRow(
      anchorKey: anchorKey,
      label: l10n.t(key),
      value: json[field] as bool,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      bottom: bottom,
      onChanged: (v) {
        sideEffect?.call(v);
        unawaited(
          ctrl.saveUiPrefs(
            UiDisplayPrefs.fromJson({...json, field: v}),
            quiet: true,
          ),
        );
      },
    );

List<WidgetBuilder> _toggleRows(
  BistreLocalizationController l10n,
  FolioController ctrl,
  Map<String, Object?> json,
  List<(String, L10nKey, String)> specs, {
  String prefix = 'appearance.prefs.',
}) => [
  for (final (a, k, f) in specs)
    _toggleBuilder(l10n, ctrl, json, '$prefix$a', k, f),
];

const _kDisplayToggles = [
  ('show_model_icon', L10nKey.settingsPrefsShowModelIcon, 'showModelIcon'),
  ('show_model_name', L10nKey.settingsPrefsShowModelName, 'showModelName'),
  (
    'show_provider_model',
    L10nKey.settingsPrefsShowProviderModel,
    'showProviderAfterModel',
  ),
  ('show_thinking', L10nKey.settingsPrefsShowThinking, 'showThinkingCards'),
  ('show_tools', L10nKey.settingsPrefsShowTools, 'showToolCards'),
  ('show_chat_dates', L10nKey.settingsPrefsShowChatDates, 'showChatListDates'),
  ('show_timestamps', L10nKey.settingsPrefsShowTimestamps, 'showUserTimestamp'),
  ('show_user_name', L10nKey.settingsPrefsShowUserName, 'showUserName'),
  ('show_sent_files', L10nKey.settingsPrefsShowSentFiles, 'showSentFiles'),
];

const _kRenderingToggles = [
  ('render_user_md', L10nKey.settingsPrefsRenderUserMd, 'renderUserMarkdown'),
  ('render_math', L10nKey.settingsPrefsRenderMath, 'renderMathFormulas'),
  (
    'collapse_code',
    L10nKey.settingsPrefsCollapseCode,
    'autoCollapseCodeBlocks',
  ),
];

const _kBehaviorToggles = [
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
      key: const ValueKey('prefs_syntax_theme_dropdown'),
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
      options: settingsDropdownOptions(l10n, const [
        ('', L10nKey.settingsPrefsSyntaxThemeAuto),
        ('sepia_warm', L10nKey.settingsPrefsSyntaxThemeSepiaWarm),
        ('github_light', L10nKey.settingsPrefsSyntaxThemeGithubLight),
        ('espresso_amber', L10nKey.settingsPrefsSyntaxThemeEspressoAmber),
        ('slate_dark', L10nKey.settingsPrefsSyntaxThemeSlateDark),
      ]),
    ),
    bottom: bistrePanel(
      theme.codeCardSurface,
      radius: BistreRadius.control,
      border: theme.borderHairline,
      padding: const EdgeInsetsDirectional.all(10),
      child: Text.rich(
        highlightCodeSpans(
          _kCodeSample,
          theme,
          syntaxThemeIdOverride: activeSyntaxId,
        ),
        textDirection: TextDirection.ltr,
      ),
    ),
  );
}

Future<void> _previewNotificationSound(FolioController ctrl) async {
  final ok = await BistreDesktopHost.playNotificationSound();
  if (!ok && !ctrl.session.disposed) {
    ctrl.showToast(L10nKey.toastNotificationSoundFailed, tone: ToastTone.error);
  }
}

List<WidgetBuilder> _desktopRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  Map<String, Object?> json,
) => [
  ..._toggleRows(l10n, ctrl, json, const [
    ('notify', L10nKey.settingsDesktopNotify, 'desktopNotifyOnComplete'),
    (
      'notify_approval',
      L10nKey.settingsDesktopNotifyApproval,
      'desktopNotifyOnApproval',
    ),
    (
      'notify_failure',
      L10nKey.settingsDesktopNotifyFailure,
      'desktopNotifyOnFailure',
    ),
  ], prefix: 'appearance.desktop.'),
  _toggleBuilder(
    l10n,
    ctrl,
    json,
    'appearance.desktop.notify_sound',
    L10nKey.settingsDesktopNotifySound,
    'desktopNotifySound',
    bottom: EngravedButton(
      label: l10n.t(L10nKey.settingsDesktopNotifyPreview),
      compact: true,
      onPressed: () => unawaited(_previewNotificationSound(ctrl)),
    ).align(AlignmentDirectional.centerStart),
  ),
  if (Platform.isWindows || Platform.isLinux) ...[
    _toggleBuilder(
      l10n,
      ctrl,
      json,
      'appearance.desktop.run_startup',
      L10nKey.settingsDesktopRunStartup,
      'runOnStartup',
      sideEffect: (v) => unawaited(BistreDesktopHost.setAutoStart(v)),
    ),
    _toggleBuilder(
      l10n,
      ctrl,
      json,
      'appearance.desktop.system_tray',
      L10nKey.settingsDesktopSystemTray,
      'systemTrayEnabled',
      sideEffect: (v) => unawaited(BistreDesktopHost.setTrayEnabled(v)),
    ),
  ],
];
