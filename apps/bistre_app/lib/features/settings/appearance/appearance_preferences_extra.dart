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
    if (Platform.isWindows || Platform.isLinux)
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

typedef _ToggleRowFactory = WidgetBuilder Function(
  String anchorKey,
  L10nKey key,
  bool value,
  UiDisplayPrefs Function(bool v) update, {
  ValueChanged<bool>? sideEffect,
  Widget? bottom,
});

_ToggleRowFactory _makeToggle(
  BistreLocalizationController l10n,
  FolioController ctrl,
) =>
    (anchorKey, key, value, update, {sideEffect, bottom}) =>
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

List<WidgetBuilder> _displayRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) {
  final toggle = _makeToggle(l10n, ctrl);
  return <WidgetBuilder>[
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
    toggle(
      'appearance.prefs.show_model_icon',
      L10nKey.settingsPrefsShowModelIcon,
      p.showModelIcon,
      (v) => p.copyWith(showModelIcon: v),
    ),
    toggle(
      'appearance.prefs.show_model_name',
      L10nKey.settingsPrefsShowModelName,
      p.showModelName,
      (v) => p.copyWith(showModelName: v),
    ),
    toggle(
      'appearance.prefs.show_provider_model',
      L10nKey.settingsPrefsShowProviderModel,
      p.showProviderAfterModel,
      (v) => p.copyWith(showProviderAfterModel: v),
    ),
    toggle(
      'appearance.prefs.show_thinking',
      L10nKey.settingsPrefsShowThinking,
      p.showThinkingCards,
      (v) => p.copyWith(showThinkingCards: v),
    ),
    toggle(
      'appearance.prefs.show_tools',
      L10nKey.settingsPrefsShowTools,
      p.showToolCards,
      (v) => p.copyWith(showToolCards: v),
    ),
    toggle(
      'appearance.prefs.show_chat_dates',
      L10nKey.settingsPrefsShowChatDates,
      p.showChatListDates,
      (v) => p.copyWith(showChatListDates: v),
    ),
    toggle(
      'appearance.prefs.show_timestamps',
      L10nKey.settingsPrefsShowTimestamps,
      p.showUserTimestamp,
      (v) => p.copyWith(showUserTimestamp: v),
    ),
    toggle(
      'appearance.prefs.show_user_name',
      L10nKey.settingsPrefsShowUserName,
      p.showUserName,
      (v) => p.copyWith(showUserName: v),
    ),
    toggle(
      'appearance.prefs.show_sent_files',
      L10nKey.settingsPrefsShowSentFiles,
      p.showSentFiles,
      (v) => p.copyWith(showSentFiles: v),
    ),
  ];
}

List<WidgetBuilder> _renderingRowBuilders(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) {
  final toggle = _makeToggle(l10n, ctrl);
  return <WidgetBuilder>[
    toggle(
      'appearance.prefs.render_user_md',
      L10nKey.settingsPrefsRenderUserMd,
      p.renderUserMarkdown,
      (v) => p.copyWith(renderUserMarkdown: v),
    ),
    toggle(
      'appearance.prefs.render_math',
      L10nKey.settingsPrefsRenderMath,
      p.renderMathFormulas,
      (v) => p.copyWith(renderMathFormulas: v),
    ),
    toggle(
      'appearance.prefs.collapse_code',
      L10nKey.settingsPrefsCollapseCode,
      p.autoCollapseCodeBlocks,
      (v) => p.copyWith(autoCollapseCodeBlocks: v),
    ),
    (_) => _buildSyntaxThemeRow(theme, l10n, ctrl, p),
  ];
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

List<WidgetBuilder> _behaviorRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) {
  final toggle = _makeToggle(l10n, ctrl);
  return <WidgetBuilder>[
    toggle(
      'appearance.prefs.collapse_thinking',
      L10nKey.settingsPrefsCollapseThinking,
      p.autoCollapseThinking,
      (v) => p.copyWith(autoCollapseThinking: v),
    ),
    toggle(
      'appearance.prefs.confirm_regenerate',
      L10nKey.settingsPrefsConfirmRegenerate,
      p.confirmBeforeRegenerating,
      (v) => p.copyWith(confirmBeforeRegenerating: v),
    ),
    toggle(
      'appearance.prefs.collapse_long',
      L10nKey.settingsPrefsCollapseLong,
      p.collapseLongMessages,
      (v) => p.copyWith(collapseLongMessages: v),
    ),
    toggle(
      'appearance.prefs.follow_replies',
      L10nKey.settingsPrefsFollowReplies,
      p.followWhileStreaming,
      (v) => p.copyWith(followWhileStreaming: v),
    ),
    toggle(
      'appearance.prefs.new_chat_launch',
      L10nKey.settingsPrefsNewChatOnLaunch,
      p.newChatOnLaunch,
      (v) => p.copyWith(newChatOnLaunch: v),
    ),
    toggle(
      'appearance.prefs.new_chat_assistant',
      L10nKey.settingsPrefsNewChatOnAssistant,
      p.newChatOnAssistantSwitch,
      (v) => p.copyWith(newChatOnAssistantSwitch: v),
    ),
    toggle(
      'appearance.prefs.new_chat_delete',
      L10nKey.settingsPrefsNewChatAfterDelete,
      p.newChatAfterDelete,
      (v) => p.copyWith(newChatAfterDelete: v),
    ),
    toggle(
      'appearance.prefs.confirm_delete',
      L10nKey.settingsPrefsConfirmDelete,
      p.confirmBeforeDeletingChat,
      (v) => p.copyWith(confirmBeforeDeletingChat: v),
    ),
  ];
}

List<WidgetBuilder> _desktopRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) {
  final toggle = _makeToggle(l10n, ctrl);
  return <WidgetBuilder>[
    toggle(
      'appearance.desktop.notify',
      L10nKey.settingsDesktopNotify,
      p.desktopNotifyOnComplete,
      (v) => p.copyWith(desktopNotifyOnComplete: v),
    ),
    toggle(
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
    toggle(
      'appearance.desktop.run_startup',
      L10nKey.settingsDesktopRunStartup,
      p.runOnStartup,
      (v) => p.copyWith(runOnStartup: v),
      sideEffect: (v) => unawaited(BistreDesktopHost.setAutoStart(v)),
    ),
    toggle(
      'appearance.desktop.system_tray',
      L10nKey.settingsDesktopSystemTray,
      p.systemTrayEnabled,
      (v) => p.copyWith(systemTrayEnabled: v),
      sideEffect: (v) => unawaited(BistreDesktopHost.setTrayEnabled(v)),
    ),
  ];
}

/// A slider setting row showing its formatted value and optional Reset button.
Widget buildAppearanceSliderRow({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required String label,
  required String valueText,
  required double value,
  required double min,
  required double max,
  required double step,
  required VoidCallback? onReset,
  required ValueChanged<double> onChanged,
  String? anchorKey,
}) => BistreSettingRow(
  anchorKey: anchorKey,
  label: label,
  trailing: Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      InkText(
        valueText,
        role: InkTextRole.captionMeta,
        color: theme.inkSecondary,
      ),
      if (onReset != null) ...[
        const SizedBox(width: 8),
        EngravedButton(
          label: l10n.t(L10nKey.settingsAppearanceFontReset),
          compact: true,
          onPressed: onReset,
        ),
      ],
    ],
  ),
  bottom: BistreSlider(
    value: value,
    min: min,
    max: max,
    step: step,
    semanticsLabel: label,
    onChanged: onChanged,
  ),
);
