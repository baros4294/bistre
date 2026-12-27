import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/wire_map_helpers.dart';
import '../../../design/theme/bistre_theme.dart';

/// Chat chrome density preset replacing 9 granular visibility micro-toggles.
enum ChatDensity {
  compact,
  balanced,
  detailed;

  static ChatDensity? tryParse(Object? raw) => switch (raw) {
    'compact' => ChatDensity.compact,
    'balanced' => ChatDensity.balanced,
    'detailed' => ChatDensity.detailed,
    _ => null,
  };
}

/// Extended Preferences & Desktop App configuration (`kv_meta` key: `settings.ui_prefs`).
@immutable
class UiDisplayPrefs {
  const UiDisplayPrefs({
    this.chatDensity = ChatDensity.balanced,
    this.messageNavVisibility = 'while_scrolling',
    this.showUserAvatar = true,
    this.renderUserMarkdown = true,
    this.renderMathFormulas = true,
    this.autoCollapseCodeBlocks = false,
    this.autoCollapseThinking = true,
    this.collapseLongMessages = false,
    this.confirmBeforeDeletingChat = false,
    this.confirmBeforeRegenerating = false,
    this.codeSyntaxThemeLight = '',
    this.codeSyntaxThemeDark = '',
    this.desktopNotifyOnComplete = true,
    this.desktopNotifyOnApproval = true,
    this.desktopNotifyOnFailure = true,
    this.desktopNotifySound = true,
    this.runOnStartup = false,
    this.systemTrayEnabled = false,
    this.computerUseEnabled = false,
    this.newChatOnLaunch = false,
    this.newChatOnAssistantSwitch = false,
    this.newChatAfterDelete = false,
    this.followWhileStreaming = true,
    this.customTheme = BistreCustomThemeOverrides.empty,
  });

  final ChatDensity chatDensity;
  final String messageNavVisibility, codeSyntaxThemeLight, codeSyntaxThemeDark;
  final bool showUserAvatar;
  final bool renderUserMarkdown, renderMathFormulas, autoCollapseCodeBlocks;
  final bool autoCollapseThinking, collapseLongMessages;
  final bool confirmBeforeDeletingChat, confirmBeforeRegenerating;
  final bool desktopNotifyOnComplete, desktopNotifyOnApproval;
  final bool desktopNotifyOnFailure, desktopNotifySound, runOnStartup;
  final bool systemTrayEnabled, computerUseEnabled, newChatOnLaunch;
  final bool newChatOnAssistantSwitch, newChatAfterDelete;
  final bool followWhileStreaming;
  final BistreCustomThemeOverrides customTheme;

  bool get showUserName => chatDensity != ChatDensity.compact;
  bool get showUserTimestamp => chatDensity == ChatDensity.detailed;
  bool get showModelIcon => chatDensity != ChatDensity.compact;
  bool get showModelName => true;
  bool get showProviderAfterModel => chatDensity != ChatDensity.compact;
  bool get showThinkingCards => chatDensity != ChatDensity.compact;
  bool get showToolCards => chatDensity != ChatDensity.compact;
  bool get showSentFiles => true;
  bool get showChatListDates => chatDensity != ChatDensity.compact;

  UiDisplayPrefs copyWith({
    ChatDensity? chatDensity,
    String? messageNavVisibility,
    bool? showUserAvatar,
    bool? renderUserMarkdown,
    bool? renderMathFormulas,
    bool? autoCollapseCodeBlocks,
    bool? autoCollapseThinking,
    bool? collapseLongMessages,
    bool? confirmBeforeDeletingChat,
    bool? confirmBeforeRegenerating,
    String? codeSyntaxThemeLight,
    String? codeSyntaxThemeDark,
    bool? desktopNotifyOnComplete,
    bool? desktopNotifyOnApproval,
    bool? desktopNotifyOnFailure,
    bool? desktopNotifySound,
    bool? runOnStartup,
    bool? systemTrayEnabled,
    bool? computerUseEnabled,
    bool? newChatOnLaunch,
    bool? newChatOnAssistantSwitch,
    bool? newChatAfterDelete,
    bool? followWhileStreaming,
    BistreCustomThemeOverrides? customTheme,
  }) => UiDisplayPrefs(
    chatDensity: chatDensity ?? this.chatDensity,
    messageNavVisibility: messageNavVisibility ?? this.messageNavVisibility,
    showUserAvatar: showUserAvatar ?? this.showUserAvatar,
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
    computerUseEnabled: computerUseEnabled ?? this.computerUseEnabled,
    newChatOnLaunch: newChatOnLaunch ?? this.newChatOnLaunch,
    newChatOnAssistantSwitch:
        newChatOnAssistantSwitch ?? this.newChatOnAssistantSwitch,
    newChatAfterDelete: newChatAfterDelete ?? this.newChatAfterDelete,
    followWhileStreaming: followWhileStreaming ?? this.followWhileStreaming,
    customTheme: customTheme ?? this.customTheme,
  );

  Map<String, Object?> toWireMap() => {
    'chatDensity': chatDensity.name,
    'messageNavVisibility': messageNavVisibility,
    'showUserAvatar': showUserAvatar,
    'renderUserMarkdown': renderUserMarkdown,
    'renderMathFormulas': renderMathFormulas,
    'autoCollapseCodeBlocks': autoCollapseCodeBlocks,
    'autoCollapseThinking': autoCollapseThinking,
    'collapseLongMessages': collapseLongMessages,
    'confirmBeforeDeletingChat': confirmBeforeDeletingChat,
    'confirmBeforeRegenerating': confirmBeforeRegenerating,
    'codeSyntaxThemeLight': codeSyntaxThemeLight,
    'codeSyntaxThemeDark': codeSyntaxThemeDark,
    'desktopNotifyOnComplete': desktopNotifyOnComplete,
    'desktopNotifyOnApproval': desktopNotifyOnApproval,
    'desktopNotifyOnFailure': desktopNotifyOnFailure,
    'desktopNotifySound': desktopNotifySound,
    'runOnStartup': runOnStartup,
    'systemTrayEnabled': systemTrayEnabled,
    'computerUseEnabled': computerUseEnabled,
    'newChatOnLaunch': newChatOnLaunch,
    'newChatOnAssistantSwitch': newChatOnAssistantSwitch,
    'newChatAfterDelete': newChatAfterDelete,
    'followWhileStreaming': followWhileStreaming,
    if (!customTheme.isEmpty || !customTheme.autoContrast)
      'customTheme': customTheme.toWireMap(),
  };

  static UiDisplayPrefs fromWireMap(Map<String, Object?> m) => UiDisplayPrefs(
    chatDensity:
        ChatDensity.tryParse(m['chatDensity']) ?? ChatDensity.balanced,
    messageNavVisibility: wireStr(
      m['messageNavVisibility'],
      'while_scrolling',
    ),
    showUserAvatar: wireBool(m['showUserAvatar'], true),
    renderUserMarkdown: wireBool(m['renderUserMarkdown'], true),
    renderMathFormulas: wireBool(m['renderMathFormulas'], true),
    autoCollapseCodeBlocks: wireBool(m['autoCollapseCodeBlocks']),
    autoCollapseThinking: wireBool(m['autoCollapseThinking'], true),
    collapseLongMessages: wireBool(m['collapseLongMessages']),
    confirmBeforeDeletingChat: wireBool(m['confirmBeforeDeletingChat']),
    confirmBeforeRegenerating: wireBool(m['confirmBeforeRegenerating']),
    codeSyntaxThemeLight: wireStr(m['codeSyntaxThemeLight']),
    codeSyntaxThemeDark: wireStr(m['codeSyntaxThemeDark']),
    desktopNotifyOnComplete: wireBool(m['desktopNotifyOnComplete'], true),
    desktopNotifyOnApproval: wireBool(m['desktopNotifyOnApproval'], true),
    desktopNotifyOnFailure: wireBool(m['desktopNotifyOnFailure'], true),
    desktopNotifySound: wireBool(m['desktopNotifySound'], true),
    runOnStartup: wireBool(m['runOnStartup']),
    systemTrayEnabled: wireBool(m['systemTrayEnabled']),
    computerUseEnabled: wireBool(m['computerUseEnabled']),
    newChatOnLaunch: wireBool(m['newChatOnLaunch']),
    newChatOnAssistantSwitch: wireBool(m['newChatOnAssistantSwitch']),
    newChatAfterDelete: wireBool(m['newChatAfterDelete']),
    followWhileStreaming: wireBool(m['followWhileStreaming'], true),
    customTheme: BistreCustomThemeOverrides.fromWireMap(m['customTheme']),
  );
}
