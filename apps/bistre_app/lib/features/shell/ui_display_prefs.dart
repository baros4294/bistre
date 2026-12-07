part of 'folio_controller.dart';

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
    this.codeSyntaxThemeLight = 'sepia_warm',
    this.codeSyntaxThemeDark = 'espresso_amber',
    this.desktopNotifyOnComplete = true,
    this.desktopNotifySound = false,
    this.runOnStartup = false,
    this.systemTrayEnabled = false,
    this.quickEntryShortcut = kDefaultQuickEntryShortcut,
    this.computerUseEnabled = false,
    this.textSizePercent = 100,
    this.newChatOnLaunch = false,
    this.newChatOnAssistantSwitch = false,
    this.newChatAfterDelete = false,
    this.followWhileStreaming = true,
    this.codeTextPercent = 100,
    this.customTheme = BistreCustomThemeOverrides.empty,
  });

  /// The text sizes Settings > Appearance offers for the whole app, in percent of the
  /// system text size.
  static const List<int> textSizes = <int>[90, 100, 115, 130];

  final String messageNavVisibility; // always | while_scrolling | hidden
  final bool showUserAvatar;
  final bool showUserName;
  final bool showUserTimestamp;
  final bool showModelIcon;
  final bool showModelName;
  final bool showProviderAfterModel;
  final bool showThinkingCards;
  final bool showToolCards;
  final bool showSentFiles;
  final bool renderUserMarkdown;
  final bool renderMathFormulas;
  final bool autoCollapseCodeBlocks;
  final bool autoCollapseThinking;
  final bool collapseLongMessages;
  final bool confirmBeforeDeletingChat;
  final bool confirmBeforeRegenerating;
  final bool showChatListDates;
  final String codeSyntaxThemeLight;
  final String codeSyntaxThemeDark;
  final bool desktopNotifyOnComplete;
  final bool desktopNotifySound;
  final bool runOnStartup;
  final bool systemTrayEnabled;

  /// The system-wide shortcut to a new chat (Windows), saved as `Ctrl+Alt+Shift+B`; `''`
  /// turns it off.
  final String quickEntryShortcut;
  final bool computerUseEnabled;

  /// Every text in the app at this percent of the system text size.
  final int textSizePercent;

  /// Bistre opens a new chat at launch instead of the last one (an empty last chat is reused).
  final bool newChatOnLaunch;

  /// Choosing another assistant in a chat with messages opens a new chat with it.
  final bool newChatOnAssistantSwitch;

  /// Deleting the open chat opens a new chat instead of the next one.
  final bool newChatAfterDelete;

  /// The chat scrolls with a reply while it is written (scrolling up still stops it).
  final bool followWhileStreaming;

  /// Code blocks at this percent of the code size that goes with the text size ([textSizes]).
  final int codeTextPercent;

  /// Optional per-surface custom theme color overrides.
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
    bool? desktopNotifySound,
    bool? runOnStartup,
    bool? systemTrayEnabled,
    String? quickEntryShortcut,
    bool? computerUseEnabled,
    int? textSizePercent,
    bool? newChatOnLaunch,
    bool? newChatOnAssistantSwitch,
    bool? newChatAfterDelete,
    bool? followWhileStreaming,
    int? codeTextPercent,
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
    desktopNotifySound: desktopNotifySound ?? this.desktopNotifySound,
    runOnStartup: runOnStartup ?? this.runOnStartup,
    systemTrayEnabled: systemTrayEnabled ?? this.systemTrayEnabled,
    quickEntryShortcut: quickEntryShortcut ?? this.quickEntryShortcut,
    computerUseEnabled: computerUseEnabled ?? this.computerUseEnabled,
    textSizePercent: textSizePercent ?? this.textSizePercent,
    newChatOnLaunch: newChatOnLaunch ?? this.newChatOnLaunch,
    newChatOnAssistantSwitch:
        newChatOnAssistantSwitch ?? this.newChatOnAssistantSwitch,
    newChatAfterDelete: newChatAfterDelete ?? this.newChatAfterDelete,
    followWhileStreaming: followWhileStreaming ?? this.followWhileStreaming,
    codeTextPercent: codeTextPercent ?? this.codeTextPercent,
    customTheme: customTheme ?? this.customTheme,
  );

  Map<String, Object?> toJson() => <String, Object?>{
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
    'desktopNotifyOnComplete': desktopNotifyOnComplete,
    'desktopNotifySound': desktopNotifySound,
    'runOnStartup': runOnStartup,
    'systemTrayEnabled': systemTrayEnabled,
    'quickEntryShortcut': quickEntryShortcut,
    'computerUseEnabled': computerUseEnabled,
    'textSizePercent': textSizePercent,
    'newChatOnLaunch': newChatOnLaunch,
    'newChatOnAssistantSwitch': newChatOnAssistantSwitch,
    'newChatAfterDelete': newChatAfterDelete,
    'followWhileStreaming': followWhileStreaming,
    'codeTextPercent': codeTextPercent,
    if (!customTheme.isEmpty || !customTheme.autoContrast)
      'customTheme': customTheme.toJson(),
  };

  static UiDisplayPrefs fromJson(Map<String, Object?> m) => UiDisplayPrefs(
    messageNavVisibility:
        m['messageNavVisibility'] as String? ?? 'while_scrolling',
    showUserAvatar: m['showUserAvatar'] as bool? ?? true,
    showUserName: m['showUserName'] as bool? ?? true,
    showUserTimestamp: m['showUserTimestamp'] as bool? ?? false,
    showModelIcon: m['showModelIcon'] as bool? ?? true,
    showModelName: m['showModelName'] as bool? ?? true,
    showProviderAfterModel: m['showProviderAfterModel'] as bool? ?? true,
    showThinkingCards: m['showThinkingCards'] as bool? ?? true,
    showToolCards: m['showToolCards'] as bool? ?? true,
    showSentFiles: m['showSentFiles'] as bool? ?? true,
    renderUserMarkdown: m['renderUserMarkdown'] as bool? ?? true,
    renderMathFormulas: m['renderMathFormulas'] as bool? ?? true,
    autoCollapseCodeBlocks: m['autoCollapseCodeBlocks'] as bool? ?? false,
    autoCollapseThinking: m['autoCollapseThinking'] as bool? ?? true,
    collapseLongMessages: m['collapseLongMessages'] as bool? ?? false,
    confirmBeforeDeletingChat: m['confirmBeforeDeletingChat'] as bool? ?? false,
    confirmBeforeRegenerating: m['confirmBeforeRegenerating'] as bool? ?? false,
    showChatListDates: m['showChatListDates'] as bool? ?? true,
    codeSyntaxThemeLight: m['codeSyntaxThemeLight'] as String? ?? 'sepia_warm',
    codeSyntaxThemeDark:
        m['codeSyntaxThemeDark'] as String? ?? 'espresso_amber',
    desktopNotifyOnComplete: m['desktopNotifyOnComplete'] as bool? ?? true,
    desktopNotifySound: m['desktopNotifySound'] as bool? ?? false,
    runOnStartup: m['runOnStartup'] as bool? ?? false,
    systemTrayEnabled: m['systemTrayEnabled'] as bool? ?? false,
    quickEntryShortcut:
        m['quickEntryShortcut'] as String? ?? kDefaultQuickEntryShortcut,
    computerUseEnabled: m['computerUseEnabled'] as bool? ?? false,
    // A size no longer offered falls back to the system size.
    textSizePercent: switch ((m['textSizePercent'] as num?)?.toInt()) {
      final int v when textSizes.contains(v) => v,
      _ => 100,
    },
    newChatOnLaunch: m['newChatOnLaunch'] as bool? ?? false,
    newChatOnAssistantSwitch: m['newChatOnAssistantSwitch'] as bool? ?? false,
    newChatAfterDelete: m['newChatAfterDelete'] as bool? ?? false,
    followWhileStreaming: m['followWhileStreaming'] as bool? ?? true,
    codeTextPercent: switch ((m['codeTextPercent'] as num?)?.toInt()) {
      final int v when textSizes.contains(v) => v,
      _ => 100,
    },
    customTheme: BistreCustomThemeOverrides.fromJson(m['customTheme']),
  );
}
