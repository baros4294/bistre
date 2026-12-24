import 'package:flutter/foundation.dart' show immutable;

import '../../../design/theme/bistre_theme.dart';
import '../chrome/shortcut_combo.dart' show kDefaultQuickEntryShortcut;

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
    this.quickEntryShortcut = kDefaultQuickEntryShortcut,
    this.computerUseEnabled = false,
    this.newChatOnLaunch = false,
    this.newChatOnAssistantSwitch = false,
    this.newChatAfterDelete = false,
    this.followWhileStreaming = true,
    this.customTheme = BistreCustomThemeOverrides.empty,
  });

  final ChatDensity chatDensity;
  final String messageNavVisibility, codeSyntaxThemeLight, codeSyntaxThemeDark;
  final String quickEntryShortcut;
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
    String? quickEntryShortcut,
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

  /// Deterministic migration from legacy 9-boolean `settings.ui_prefs` JSON.
  static ChatDensity _migrateLegacyDensity(Map<String, Object?> m) {
    if (ChatDensity.tryParse(m['chatDensity']) case final d?) return d;
    if (m['showUserTimestamp'] == true) return ChatDensity.detailed;
    return const [
          'showModelIcon',
          'showProviderAfterModel',
          'showThinkingCards',
          'showToolCards',
          'showChatListDates',
          'showUserName',
        ].any((k) => m[k] == false)
        ? ChatDensity.compact
        : ChatDensity.balanced;
  }

  static UiDisplayPrefs fromJson(Map<String, Object?> m) {
    bool b(String k, bool d) => m[k] as bool? ?? d;
    final light = m['codeSyntaxThemeLight'] as String? ?? '';
    final dark = m['codeSyntaxThemeDark'] as String? ?? '';
    final legacy =
        m['syntaxThemeAutoMigrated'] != true &&
        light == 'sepia_warm' &&
        dark == 'espresso_amber';
    return UiDisplayPrefs(
      chatDensity: _migrateLegacyDensity(m),
      messageNavVisibility:
          m['messageNavVisibility'] as String? ?? 'while_scrolling',
      showUserAvatar: b('showUserAvatar', true),
      renderUserMarkdown: b('renderUserMarkdown', true),
      renderMathFormulas: b('renderMathFormulas', true),
      autoCollapseCodeBlocks: b('autoCollapseCodeBlocks', false),
      autoCollapseThinking: b('autoCollapseThinking', true),
      collapseLongMessages: b('collapseLongMessages', false),
      confirmBeforeDeletingChat: b('confirmBeforeDeletingChat', false),
      confirmBeforeRegenerating: b('confirmBeforeRegenerating', false),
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
