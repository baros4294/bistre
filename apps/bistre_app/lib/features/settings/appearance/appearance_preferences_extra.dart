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

  final displayRows = _displayRowBuilders(l10n, ctrl, p);
  final renderingRows = _renderingRowBuilders(theme, l10n, ctrl, p);
  final behaviorRows = _behaviorRowBuilders(l10n, ctrl, p);
  final showDesktop = Platform.isWindows || Platform.isLinux;
  final desktopRows = showDesktop
      ? _desktopRowBuilders(l10n, ctrl, p)
      : const <WidgetBuilder>[];

  return SliverMainAxisGroup(
    slivers: [
      const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s24)),
      SliverSettingsSection(
        title: l10n.t(L10nKey.settingsPrefsDisplayHeading),
        itemCount: displayRows.length,
        itemBuilder: (ctx, i) => displayRows[i](ctx),
      ),
      const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s24)),
      SliverSettingsSection(
        title: l10n.t(L10nKey.settingsPrefsRenderingHeading),
        itemCount: renderingRows.length,
        itemBuilder: (ctx, i) => renderingRows[i](ctx),
      ),
      const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s24)),
      SliverSettingsSection(
        title: l10n.t(L10nKey.settingsPrefsBehaviorHeading),
        itemCount: behaviorRows.length,
        itemBuilder: (ctx, i) => behaviorRows[i](ctx),
      ),
      if (showDesktop) ...[
        const SliverToBoxAdapter(child: SizedBox(height: BistreSpacing.s24)),
        SliverSettingsSection(
          title: l10n.t(L10nKey.settingsDesktopHeading),
          itemCount: desktopRows.length,
          itemBuilder: (ctx, i) => desktopRows[i](ctx),
        ),
      ],
    ],
  );
}

List<WidgetBuilder> _displayRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => <WidgetBuilder>[
  (_) => BistreSettingRow(
    label: l10n.t(L10nKey.settingsPrefsMessageNav),
    trailing: BistreDropdown<String>(
      key: const ValueKey<String>('prefs_message_nav_dropdown'),
      semanticsLabel: l10n.t(L10nKey.settingsPrefsMessageNav),
      selected: p.messageNavVisibility,
      onSelected: (v) => unawaited(
        ctrl.saveUiPrefs(p.copyWith(messageNavVisibility: v), quiet: true),
      ),
      options: <BistreDropdownOption<String>>[
        BistreDropdownOption<String>(
          value: 'always',
          label: l10n.t(L10nKey.settingsPrefsNavAlways),
        ),
        BistreDropdownOption<String>(
          value: 'while_scrolling',
          label: l10n.t(L10nKey.settingsPrefsNavScrolling),
        ),
        BistreDropdownOption<String>(
          value: 'hidden',
          label: l10n.t(L10nKey.settingsPrefsNavHidden),
        ),
      ],
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowModelIcon),
    value: p.showModelIcon,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) =>
        unawaited(ctrl.saveUiPrefs(p.copyWith(showModelIcon: v), quiet: true)),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowModelName),
    value: p.showModelName,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) =>
        unawaited(ctrl.saveUiPrefs(p.copyWith(showModelName: v), quiet: true)),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowProviderModel),
    value: p.showProviderAfterModel,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(showProviderAfterModel: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowThinking),
    value: p.showThinkingCards,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(showThinkingCards: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowTools),
    value: p.showToolCards,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) =>
        unawaited(ctrl.saveUiPrefs(p.copyWith(showToolCards: v), quiet: true)),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowChatDates),
    value: p.showChatListDates,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(showChatListDates: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowTimestamps),
    value: p.showUserTimestamp,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(showUserTimestamp: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowUserName),
    value: p.showUserName,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) =>
        unawaited(ctrl.saveUiPrefs(p.copyWith(showUserName: v), quiet: true)),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsShowSentFiles),
    value: p.showSentFiles,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) =>
        unawaited(ctrl.saveUiPrefs(p.copyWith(showSentFiles: v), quiet: true)),
  ),
];

List<WidgetBuilder> _renderingRowBuilders(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => <WidgetBuilder>[
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsRenderUserMd),
    value: p.renderUserMarkdown,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(renderUserMarkdown: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsRenderMath),
    value: p.renderMathFormulas,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(renderMathFormulas: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsCollapseCode),
    value: p.autoCollapseCodeBlocks,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(autoCollapseCodeBlocks: v), quiet: true),
    ),
  ),
  (_) => BistreSettingRow(
    label: l10n.t(L10nKey.settingsPrefsSyntaxTheme),
    trailing: BistreDropdown<String>(
      key: const ValueKey<String>('prefs_syntax_theme_dropdown'),
      semanticsLabel: l10n.t(L10nKey.settingsPrefsSyntaxTheme),
      selected: theme.isDark ? p.codeSyntaxThemeDark : p.codeSyntaxThemeLight,
      preferAbove: true,
      onSelected: (id) => unawaited(
        ctrl.saveUiPrefs(
          theme.isDark
              ? p.copyWith(codeSyntaxThemeDark: id)
              : p.copyWith(codeSyntaxThemeLight: id),
          quiet: true,
        ),
      ),
      options: <BistreDropdownOption<String>>[
        BistreDropdownOption<String>(
          value: 'sepia_warm',
          label: l10n.t(L10nKey.settingsPrefsSyntaxThemeSepiaWarm),
        ),
        BistreDropdownOption<String>(
          value: 'github_light',
          label: l10n.t(L10nKey.settingsPrefsSyntaxThemeGithubLight),
        ),
        BistreDropdownOption<String>(
          value: 'espresso_amber',
          label: l10n.t(L10nKey.settingsPrefsSyntaxThemeEspressoAmber),
        ),
        BistreDropdownOption<String>(
          value: 'slate_dark',
          label: l10n.t(L10nKey.settingsPrefsSyntaxThemeSlateDark),
        ),
      ],
    ),
    bottom: Builder(
      builder: (context) {
        final activeSyntaxId = theme.isDark
            ? p.codeSyntaxThemeDark
            : p.codeSyntaxThemeLight;
        final palette = BistreSyntaxPalette.forId(
          activeSyntaxId,
          isDark: theme.isDark,
        );
        return DecoratedBox(
          decoration: BoxDecoration(
            color: palette.background,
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
        );
      },
    ),
  ),
];

List<WidgetBuilder> _behaviorRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => <WidgetBuilder>[
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsCollapseThinking),
    value: p.autoCollapseThinking,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(autoCollapseThinking: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsConfirmRegenerate),
    value: p.confirmBeforeRegenerating,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(confirmBeforeRegenerating: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsCollapseLong),
    value: p.collapseLongMessages,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(collapseLongMessages: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsFollowReplies),
    value: p.followWhileStreaming,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(followWhileStreaming: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsNewChatOnLaunch),
    value: p.newChatOnLaunch,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(newChatOnLaunch: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsNewChatOnAssistant),
    value: p.newChatOnAssistantSwitch,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(newChatOnAssistantSwitch: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsNewChatAfterDelete),
    value: p.newChatAfterDelete,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(newChatAfterDelete: v), quiet: true),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsPrefsConfirmDelete),
    value: p.confirmBeforeDeletingChat,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(confirmBeforeDeletingChat: v), quiet: true),
    ),
  ),
];

List<WidgetBuilder> _desktopRowBuilders(
  BistreLocalizationController l10n,
  FolioController ctrl,
  UiDisplayPrefs p,
) => <WidgetBuilder>[
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsDesktopNotify),
    value: p.desktopNotifyOnComplete,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) => unawaited(
      ctrl.saveUiPrefs(p.copyWith(desktopNotifyOnComplete: v), quiet: true),
    ),
  ),
  (_) => BistreSettingRow(
    label: l10n.t(L10nKey.settingsDesktopNotifySound),
    trailing: BistreSwitch(
      value: p.desktopNotifySound,
      semanticsLabel: l10n.t(L10nKey.settingsDesktopNotifySound),
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onChanged: (v) => unawaited(
        ctrl.saveUiPrefs(p.copyWith(desktopNotifySound: v), quiet: true),
      ),
    ),
    bottom: Align(
      alignment: AlignmentDirectional.centerStart,
      child: EngravedButton(
        label: l10n.t(L10nKey.settingsDesktopNotifyPreview),
        compact: true,
        onPressed: () => unawaited(BistreDesktopHost.playNotificationSound()),
      ),
    ),
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsDesktopRunStartup),
    value: p.runOnStartup,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) {
      unawaited(BistreDesktopHost.setAutoStart(v));
      unawaited(ctrl.saveUiPrefs(p.copyWith(runOnStartup: v), quiet: true));
    },
  ),
  (_) => _PrefToggle(
    label: l10n.t(L10nKey.settingsDesktopSystemTray),
    value: p.systemTrayEnabled,
    reduceMotion: ctrl.reduceMotionOverride,
    onChanged: (v) {
      unawaited(BistreDesktopHost.setTrayEnabled(v));
      unawaited(
        ctrl.saveUiPrefs(p.copyWith(systemTrayEnabled: v), quiet: true),
      );
    },
  ),
];

class _PrefToggle extends StatelessWidget {
  const _PrefToggle({
    required this.label,
    required this.value,
    required this.reduceMotion,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final bool reduceMotion;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return BistreSettingRow(
      label: label,
      trailing: BistreSwitch(
        value: value,
        semanticsLabel: label,
        reduceMotionOverride: reduceMotion,
        onChanged: onChanged,
      ),
    );
  }
}
