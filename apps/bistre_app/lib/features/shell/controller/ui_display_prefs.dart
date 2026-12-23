import 'package:flutter/foundation.dart' show immutable;

import '../../../design/theme/bistre_theme.dart';
import '../chrome/shortcut_combo.dart' show kDefaultQuickEntryShortcut;

/// Extended Preferences & Desktop App configuration (`kv_meta` key: `settings.ui_prefs`).
@immutable
class UiDisplayPrefs {
  const UiDisplayPrefs({
    this.messageNavVisibility = 'while_scrolling',
    this.showUserAvatar = true,
    this.showUserName = true,
    this.showUserTimestamp = false,
    this.showModelIcon = true,
    this.showModelName = true,
    this.showProviderAfterModel = true,
    this.showThinkingCards = true,
    this.showToolCards = true,
    this.showSentFiles = true,
    this.renderUserMarkdown = true,
    this.renderMathFormulas = true,
    this.autoCollapseCodeBlocks = false,
    this.autoCollapseThinking = true,
    this.collapseLongMessages = false,
    this.confirmBeforeDeletingChat = false,
    this.confirmBeforeRegenerating = false,
    this.showChatListDates = true,
    this.codeSyntaxThemeLight = '',
    this.codeSyntaxThemeDark = '',
    this.desktopNotifyOnComplete = true,
    this.desktopNotifyOnApproval = true,
    this.desktopNotifyOnFailure = true,
    this.desktopNotifySound = true,
    this.runOnStartup = false,
    this.systemTrayEnabled = false,
    this.quickEntryShortcut = kDefaultQuickEntryShortcut,
    this.computerUseEnabled = false,
    this.newChatOnLaunch = false,
    this.newChatOnAssistantSwitch = false,
    this.newChatAfterDelete = false,
    this.followWhileStreaming = true,
    this.customTheme = BistreCustomThemeOverrides.empty,
  });

  final String messageNavVisibility, codeSyntaxThemeLight, codeSyntaxThemeDark;
  final String quickEntryShortcut;
  final bool showUserAvatar, showUserName, showUserTimestamp, showModelIcon;
  final bool showModelName, showProviderAfterModel, showThinkingCards;
  final bool showToolCards, showSentFiles, renderUserMarkdown;
  final bool renderMathFormulas, autoCollapseCodeBlocks, autoCollapseThinking;
  final bool collapseLongMessages, confirmBeforeDeletingChat;
  final bool confirmBeforeRegenerating, showChatListDates;
  final bool desktopNotifyOnComplete, desktopNotifyOnApproval;
  final bool desktopNotifyOnFailure, desktopNotifySound, runOnStartup;
  final bool systemTrayEnabled, computerUseEnabled, newChatOnLaunch;
  final bool newChatOnAssistantSwitch, newChatAfterDelete;
  final bool followWhileStreaming;
  final BistreCustomThemeOverrides customTheme;

  UiDisplayPrefs copyWith({
    String? messageNavVisibility,
    bool? showUserAvatar,
    bool? showUserName,
    bool? showUserTimestamp,
    bool? showModelIcon,
    bool? showModelName,
    bool? showProviderAfterModel,
    bool? showThinkingCards,
    bool? showToolCards,
    bool? showSentFiles,
    bool? renderUserMarkdown,
    bool? renderMathFormulas,
    bool? autoCollapseCodeBlocks,
    bool? autoCollapseThinking,
    bool? collapseLongMessages,
    bool? confirmBeforeDeletingChat,
    bool? confirmBeforeRegenerating,
    bool? showChatListDates,
    String? codeSyntaxThemeLight,
    String? codeSyntaxThemeDark,
    bool? desktopNotifyOnComplete,
    bool? desktopNotifyOnApproval,
    bool? desktopNotifyOnFailure,
    bool? desktopNotifySound,
    bool? runOnStartup,
    bool? systemTrayEnabled,
    String? quickEntryShortcut,
    bool? computerUseEnabled,
    bool? newChatOnLaunch,
    bool? newChatOnAssistantSwitch,
    bool? newChatAfterDelete,
    bool? followWhileStreaming,
    BistreCustomThemeOverrides? customTheme,
  }) => UiDisplayPrefs(
    messageNavVisibility: messageNavVisibility ?? this.messageNavVisibility,
    showUserAvatar: showUserAvatar ?? this.showUserAvatar,
    showUserName: showUserName ?? this.showUserName,
    showUserTimestamp: showUserTimestamp ?? this.showUserTimestamp,
    showModelIcon: showModelIcon ?? this.showModelIcon,
    showModelName: showModelName ?? this.showModelName,
    showProviderAfterModel:
        showProviderAfterModel ?? this.showProviderAfterModel,
    showThinkingCards: showThinkingCards ?? this.showThinkingCards,
    showToolCards: showToolCards ?? this.showToolCards,
    showSentFiles: showSentFiles ?? this.showSentFiles,
    renderUserMarkdown: renderUserMarkdown ?? this.renderUserMarkdown,
    renderMathFormulas: renderMathFormulas ?? this.renderMathFormulas,
    autoCollapseCodeBlocks:
        autoCollapseCodeBlocks ?? this.autoCollapseCodeBlocks,
    autoCollapseThinking: autoCollapseThinking ?? this.autoCollapseThinking,
    collapseLongMessages: collapseLongMessages ?? this.collapseLongMessages,
    confirmBeforeDeletingChat:
        confirmBeforeDeletingChat ?? this.confirmBeforeDeletingChat,
    confirmBeforeRegenerating:
        confirmBeforeRegenerating ?? this.confirmBeforeRegenerating,
    showChatListDates: showChatListDates ?? this.showChatListDates,
    codeSyntaxThemeLight: codeSyntaxThemeLight ?? this.codeSyntaxThemeLight,
    codeSyntaxThemeDark: codeSyntaxThemeDark ?? this.codeSyntaxThemeDark,
    desktopNotifyOnComplete:
        desktopNotifyOnComplete ?? this.desktopNotifyOnComplete,
    desktopNotifyOnApproval:
        desktopNotifyOnApproval ?? this.desktopNotifyOnApproval,
    desktopNotifyOnFailure:
        desktopNotifyOnFailure ?? this.desktopNotifyOnFailure,
    desktopNotifySound: desktopNotifySound ?? this.desktopNotifySound,
    runOnStartup: runOnStartup ?? this.runOnStartup,
    systemTrayEnabled: systemTrayEnabled ?? this.systemTrayEnabled,
    quickEntryShortcut: quickEntryShortcut ?? this.quickEntryShortcut,
    computerUseEnabled: computerUseEnabled ?? this.computerUseEnabled,
    newChatOnLaunch: newChatOnLaunch ?? this.newChatOnLaunch,
    newChatOnAssistantSwitch:
        newChatOnAssistantSwitch ?? this.newChatOnAssistantSwitch,
    newChatAfterDelete: newChatAfterDelete ?? this.newChatAfterDelete,
    followWhileStreaming: followWhileStreaming ?? this.followWhileStreaming,
    customTheme: customTheme ?? this.customTheme,
  );

  Map<String, Object?> toJson() => {
    'messageNavVisibility': messageNavVisibility,
    'showUserAvatar': showUserAvatar,
    'showUserName': showUserName,
    'showUserTimestamp': showUserTimestamp,
    'showModelIcon': showModelIcon,
    'showModelName': showModelName,
    'showProviderAfterModel': showProviderAfterModel,
    'showThinkingCards': showThinkingCards,
    'showToolCards': showToolCards,
    'showSentFiles': showSentFiles,
    'renderUserMarkdown': renderUserMarkdown,
    'renderMathFormulas': renderMathFormulas,
    'autoCollapseCodeBlocks': autoCollapseCodeBlocks,
    'autoCollapseThinking': autoCollapseThinking,
    'collapseLongMessages': collapseLongMessages,
    'confirmBeforeDeletingChat': confirmBeforeDeletingChat,
    'confirmBeforeRegenerating': confirmBeforeRegenerating,
    'showChatListDates': showChatListDates,
    'codeSyntaxThemeLight': codeSyntaxThemeLight,
    'codeSyntaxThemeDark': codeSyntaxThemeDark,
    'syntaxThemeAutoMigrated': true,
    'desktopNotifyOnComplete': desktopNotifyOnComplete,
    'desktopNotifyOnApproval': desktopNotifyOnApproval,
    'desktopNotifyOnFailure': desktopNotifyOnFailure,
    'desktopNotifySound': desktopNotifySound,
    'runOnStartup': runOnStartup,
    'systemTrayEnabled': systemTrayEnabled,
    'quickEntryShortcut': quickEntryShortcut,
    'computerUseEnabled': computerUseEnabled,
    'newChatOnLaunch': newChatOnLaunch,
    'newChatOnAssistantSwitch': newChatOnAssistantSwitch,
    'newChatAfterDelete': newChatAfterDelete,
    'followWhileStreaming': followWhileStreaming,
    if (!customTheme.isEmpty || !customTheme.autoContrast)
      'customTheme': customTheme.toJson(),
  };

  static UiDisplayPrefs fromJson(Map<String, Object?> m) {
    bool b(String k, bool d) => m[k] as bool? ?? d;
    final light = m['codeSyntaxThemeLight'] as String? ?? '';
    final dark = m['codeSyntaxThemeDark'] as String? ?? '';
    final legacy =
        m['syntaxThemeAutoMigrated'] != true &&
        light == 'sepia_warm' &&
        dark == 'espresso_amber';
    return UiDisplayPrefs(
      messageNavVisibility:
          m['messageNavVisibility'] as String? ?? 'while_scrolling',
      showUserAvatar: b('showUserAvatar', true),
      showUserName: b('showUserName', true),
      showUserTimestamp: b('showUserTimestamp', false),
      showModelIcon: b('showModelIcon', true),
      showModelName: b('showModelName', true),
      showProviderAfterModel: b('showProviderAfterModel', true),
      showThinkingCards: b('showThinkingCards', true),
      showToolCards: b('showToolCards', true),
      showSentFiles: b('showSentFiles', true),
      renderUserMarkdown: b('renderUserMarkdown', true),
      renderMathFormulas: b('renderMathFormulas', true),
      autoCollapseCodeBlocks: b('autoCollapseCodeBlocks', false),
      autoCollapseThinking: b('autoCollapseThinking', true),
      collapseLongMessages: b('collapseLongMessages', false),
      confirmBeforeDeletingChat: b('confirmBeforeDeletingChat', false),
      confirmBeforeRegenerating: b('confirmBeforeRegenerating', false),
      showChatListDates: b('showChatListDates', true),
      codeSyntaxThemeLight: legacy ? '' : light,
      codeSyntaxThemeDark: legacy ? '' : dark,
      desktopNotifyOnComplete: b('desktopNotifyOnComplete', true),
      desktopNotifyOnApproval: b('desktopNotifyOnApproval', true),
      desktopNotifyOnFailure: b('desktopNotifyOnFailure', true),
      desktopNotifySound: b('desktopNotifySound', true),
      runOnStartup: b('runOnStartup', false),
      systemTrayEnabled: b('systemTrayEnabled', false),
      quickEntryShortcut:
          m['quickEntryShortcut'] as String? ?? kDefaultQuickEntryShortcut,
      computerUseEnabled: b('computerUseEnabled', false),
      newChatOnLaunch: b('newChatOnLaunch', false),
      newChatOnAssistantSwitch: b('newChatOnAssistantSwitch', false),
      newChatAfterDelete: b('newChatAfterDelete', false),
      followWhileStreaming: b('followWhileStreaming', true),
      customTheme: BistreCustomThemeOverrides.fromJson(m['customTheme']),
    );
  }
}
