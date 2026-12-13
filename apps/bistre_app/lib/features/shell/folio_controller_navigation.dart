part of 'folio_controller.dart';

/// Appearance, fonts, shortcuts, settings persistence, tabs, and navigation actions
/// of [FolioController].
extension FolioNavigationAndSettingsActions on FolioController {
  // --- Fonts, Pricing & Window Bounds ---

  Future<void> ensureSystemFontsLoaded() async {
    if (_systemFonts.isNotEmpty || _loadingSystemFonts) return;
    _loadingSystemFonts = true;
    _notify();
    _systemFonts = await BistreFontManager.discoverSystemFonts();
    _loadingSystemFonts = false;
    _notify();
  }

  /// Starts a public price-list refresh now (Settings -> Safety & Budget).
  Future<void> refreshPrices() async {
    try {
      await _gateway.refreshPrices();
    } catch (e) {
      _fail(e);
    }
  }

  Future<bool> applyLocalProseFont({
    required String familyLabel,
    required String filePath,
  }) async {
    final loaded = await BistreFontManager.loadFontFromFile(
      filePath,
      preferredFamily: familyLabel,
    );
    if (loaded == null) return false;
    _loadedProseFontFamily = loaded;
    await updateSettings(
      _settings.copyWith(proseFontFamily: familyLabel, proseFontPath: filePath),
      quiet: true,
    );
    showToast(L10nKey.toastFontLoaded);
    return true;
  }

  Future<bool> applyLocalMonoFont({
    required String familyLabel,
    required String filePath,
  }) async {
    final loaded = await BistreFontManager.loadFontFromFile(
      filePath,
      preferredFamily: familyLabel,
    );
    if (loaded == null) return false;
    _loadedMonoFontFamily = loaded;
    await updateSettings(
      _settings.copyWith(monoFontFamily: familyLabel, monoFontPath: filePath),
      quiet: true,
    );
    showToast(L10nKey.toastFontLoaded);
    return true;
  }

  Future<void> resetProseFont() async {
    _loadedProseFontFamily = BistreTypography.fontProse;
    await updateSettings(
      _settings.copyWith(proseFontFamily: '', proseFontPath: ''),
      quiet: true,
    );
    showToast(L10nKey.toastSettingsSaved);
  }

  Future<void> resetMonoFont() async {
    _loadedMonoFontFamily = BistreTypography.fontMono;
    await updateSettings(
      _settings.copyWith(monoFontFamily: '', monoFontPath: ''),
      quiet: true,
    );
    showToast(L10nKey.toastSettingsSaved);
  }

  /// The app is going to the background or closing: the bounds are saved at once.
  Future<void> persistCurrentWindowBounds() async {
    if (_bootState != BootState.ready) return;
    final bounds = await BistreDesktopHost.readWindowBounds();
    if (bounds == null) return;
    await persistWindowBounds(bounds, immediate: true);
  }

  /// A resize sends bounds on every tick; they join the quiet, debounced settings save
  /// (one write after the window settles), and the save always carries the latest settings,
  /// so a change made meanwhile is never undone.
  Future<void> persistWindowBounds(
    DesktopWindowBounds bounds, {
    bool immediate = false,
  }) async {
    if (_bootState != BootState.ready) return;
    final encoded = bounds.toJsonString();
    if (encoded == _settings.windowBoundsJson && _pendingQuietSettings == null)
      return;
    final seq = ++_settingsSeq;
    final next = _settings.copyWith(windowBoundsJson: encoded);
    _settings = next;
    _settingsSaveTimer?.cancel();
    if (immediate) {
      _pendingQuietSettings = null;
      await _persistSettings(seq, next, quiet: true);
      return;
    }
    _pendingQuietSettings = next;
    _settingsSaveTimer = Timer(FolioController.settingsSaveDebounce, () {
      _pendingQuietSettings = null;
      unawaited(_persistSettings(seq, next, quiet: true));
    });
  }

  // --- Shortcuts ---

  Map<String, String> get shortcutBindings {
    final result = <String, String>{
      for (final spec in ShortcutActionSpec.defaults)
        spec.id: spec.defaultCombo,
    };
    final raw = _settings.customShortcutsJson.trim();
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, Object?>) {
          for (final kv in decoded.entries) {
            if (kv.value is String && (kv.value! as String).trim().isNotEmpty) {
              result[kv.key] = (kv.value! as String).trim();
            }
          }
        }
      } on FormatException {
        // Fallback safely to defaults.
      }
    }
    return result;
  }

  String shortcutFor(String actionId) =>
      shortcutBindings[actionId] ??
      ShortcutActionSpec.defaults
          .where((s) => s.id == actionId)
          .firstOrNull
          ?.defaultCombo ??
      '';

  Future<void> setShortcutBinding(String actionId, String combo) async {
    final next = Map<String, String>.from(shortcutBindings);
    next[actionId] = combo;
    await updateSettings(
      _settings.copyWith(customShortcutsJson: jsonEncode(next)),
    );
  }

  Future<void> resetShortcuts() async {
    await updateSettings(_settings.copyWith(customShortcutsJson: ''));
  }

  void setSystemBrightness(bool isDark) {
    if (_systemIsDark == isDark) return;
    _systemIsDark = isDark;
    if (_settings.theme == 'system') {
      _notify();
    }
  }

  // --- Open Chat Tabs ---

  /// Open chats as tabs, skipping deleted ones.
  List<EngineThread> get openTabs => <EngineThread>[
    for (final id in _openTabIds)
      if (_threads.where((t) => t.id == id).firstOrNull case final t?) t,
  ];

  /// Closes a tab; closing the current one switches to its neighbour.
  Future<void> closeTab(String threadId) async {
    final index = _openTabIds.indexOf(threadId);
    if (index < 0) return;
    _openTabIds.removeAt(index);
    if (_activeThread?.id == threadId && _openTabIds.isNotEmpty) {
      await selectThread(_openTabIds[index.clamp(0, _openTabIds.length - 1)]);
      return;
    }
    _notify();
  }

  /// Open non-active tabs that have no committed messages and are not streaming.
  List<EngineThread> get emptyOpenTabs => <EngineThread>[
    for (final tab in openTabs)
      if (tab.id != _activeThread?.id &&
          tab.activeHeadNodeId == null &&
          !isThreadStreaming(tab.id))
        tab,
  ];

  /// Closes every open empty tab at once.
  void closeEmptyTabs() {
    final emptyIds = <String>{for (final t in emptyOpenTabs) t.id};
    if (emptyIds.isEmpty) return;
    _openTabIds.removeWhere(emptyIds.contains);
    _notify();
  }

  /// Cycles through open tabs (`Ctrl+Tab` / `Ctrl+Shift+Tab`).
  Future<void> cycleTab(int delta) async {
    final tabs = openTabs;
    if (tabs.length < 2) return;
    final activeId = _activeThread?.id;
    final here = tabs.indexWhere((t) => t.id == activeId);
    final start = here < 0 ? 0 : here;
    final next = (start + delta) % tabs.length;
    final wrapped = next < 0 ? next + tabs.length : next;
    await selectThread(tabs[wrapped].id);
  }

  void openTabSwitcher() {
    if (_tabSwitcherOpen) return;
    _tabSwitcherOpen = true;
    _commandPaletteOpen = false;
    _notify();
  }

  void closeTabSwitcher() {
    if (!_tabSwitcherOpen) return;
    _tabSwitcherOpen = false;
    _notify();
  }

  // --- Navigation & Layout Controls ---

  void toggleSidebar() {
    _sidebarOpen = !_sidebarOpen;
    sidebarOpenNotifier.value = _sidebarOpen;
    if (_bootState != BootState.ready) return;
    final seq = ++_settingsSeq;
    final next = _settings.copyWith(sidebarOpen: _sidebarOpen);
    _settings = next;
    _settingsSaveTimer?.cancel();
    _pendingQuietSettings = next;
    // Wait until after the 240 ms sidebar slide settles before issuing the quiet SQLite write.
    _settingsSaveTimer = Timer(const Duration(milliseconds: 350), () {
      _pendingQuietSettings = null;
      unawaited(_persistSettings(seq, next, quiet: true, notify: false));
    });
  }

  void toggleInspector() {
    _inspectorOpen = !_inspectorOpen;
    if (_inspectorOpen) {
      _studioPaneOpen = false;
    }
    _notify();
  }

  void toggleStudioPane() {
    _studioPaneOpen = !_studioPaneOpen;
    if (_studioPaneOpen) {
      _inspectorOpen = false;
      unawaited(_refreshRunsAndPower());
    }
    _notify();
  }

  void setSidebarTab(SidebarTab tab) {
    if (_sidebarTab == tab) return;
    _sidebarTab = tab;
    _notify();
  }

  void setSidebarFilter(String query) {
    sidebarFilterQuery.value = query;
  }

  void toggleSearchPanel() {
    _searchPanelOpen = !_searchPanelOpen;
    if (!_searchPanelOpen) search.clear();
    _notify();
  }

  void setSearchAllThreads(bool allThreads) {
    search.update(allThreads: allThreads);
    if (search.query.isNotEmpty) unawaited(updateSearch(search.query));
  }

  void openSettings([SettingsTab? tab]) {
    _commandPaletteOpen = false;
    _settingsOpenedExplicitly = tab != null;
    final target = tab ?? SettingsTab.providers;
    _settingsTab = target;
    _settingsOpen = true;
    if (target == SettingsTab.appearance) {
      unawaited(ensureSystemFontsLoaded());
    }
    _notify();
  }

  void openAssistantEditor([String? assistantId]) {
    _editingAssistantId = assistantId;
    openSettings(SettingsTab.assistants);
  }

  void closeSettings() {
    if (!_settingsOpen) return;
    _settingsOpen = false;
    _notify();
  }

  void setSettingsTab(SettingsTab tab) {
    _settingsTab = tab;
    if (tab == SettingsTab.appearance) {
      unawaited(ensureSystemFontsLoaded());
    }
    _notify();
  }

  void toggleCommandPalette() {
    _commandPaletteOpen = !_commandPaletteOpen;
    _notify();
  }

  void closeCommandPalette() {
    if (!_commandPaletteOpen) return;
    _commandPaletteOpen = false;
    _notify();
  }

  void handleEscape() {
    if (_previewingAttachment != null) {
      closeAttachmentPreview();
      return;
    }
    if (_inspectingTurnNode != null) {
      closeTurnDetails();
      return;
    }
    if (_pinnedPanelOpen) {
      closePinnedPanel();
      return;
    }
    if (_tabSwitcherOpen) {
      closeTabSwitcher();
      return;
    }
    if (_sessionTreeOpen) {
      closeSessionTree();
      return;
    }
    if (_commandPaletteOpen) {
      closeCommandPalette();
      return;
    }
    if (_settingsOpen) {
      closeSettings();
      return;
    }
    // Esc never stops a reply from here (it may come from any text field); only the
    // empty composer, the Stop button, and the stop shortcut do.
    if (_quotedExcerpt != null) {
      clearQuote();
      return;
    }
    if (_searchPanelOpen) {
      toggleSearchPanel();
      return;
    }
    if (_inspectorOpen) {
      toggleInspector();
      return;
    }
    if (_studioPaneOpen) {
      toggleStudioPane();
    }
  }

  void replyToPassage(String content) {
    final compact = content.replaceAll(RegExp(r'\s+'), ' ').trim();
    _quotedExcerpt = clipText(compact, 96);
    _notify();
  }

  void clearQuote() {
    _quotedExcerpt = null;
    _notify();
  }

  /// Opens a web source in the default browser, and says so when none opened it.
  Future<void> openWebLink(String url) async {
    if (!await BistreDesktopHost.openWebLink(url)) {
      showToast(L10nKey.chatSourceOpenFailed, tone: ToastTone.error);
    }
  }

  Future<void> copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    showToast(L10nKey.toastCopied);
  }

  void showToast(
    L10nKey key, {
    Map<String, Object?>? args,
    ToastTone tone = ToastTone.info,
    L10nKey? actionKey,
    VoidCallback? onAction,
    Duration duration = const Duration(milliseconds: 2800),
  }) {
    if (_disposed) return;
    toast.show(
      ToastMessage(
        key,
        args: args,
        tone: tone,
        actionKey: actionKey,
        onAction: onAction,
      ),
      duration,
    );
  }

  void dismissToast() {
    if (_disposed) return;
    toast.dismiss();
  }

  // --- Settings Persistence ---

  /// Applies [next] at once. Quiet changes (sliders, toggles) are saved after
  /// [FolioController.settingsSaveDebounce] so a drag writes once; other changes
  /// save immediately.
  Future<void> updateSettings(EngineSettings next, {bool quiet = false}) async {
    if (_bootState != BootState.ready) return;
    final seq = ++_settingsSeq;
    _settings = next;
    _sidebarOpen = next.sidebarOpen;
    sidebarOpenNotifier.value = _sidebarOpen;
    _onLocaleSynced?.call(next.locale);
    _notify();
    _settingsSaveTimer?.cancel();
    if (quiet) {
      _pendingQuietSettings = next;
      _settingsSaveTimer = Timer(FolioController.settingsSaveDebounce, () {
        _pendingQuietSettings = null;
        unawaited(_persistSettings(seq, next, quiet: true));
      });
      return;
    }
    _pendingQuietSettings = null;
    await _persistSettings(seq, next, quiet: false);
  }

  Future<void> _persistSettings(
    int seq,
    EngineSettings next, {
    required bool quiet,
    bool notify = true,
  }) async {
    try {
      final saved = await _gateway.saveSettings(next);
      // An older save's response never overwrites a newer value.
      if (seq != _settingsSeq) return;
      _settings = saved;
      if (!quiet) {
        showToast(L10nKey.toastSettingsSaved);
      }
      if (notify) _notify();
    } catch (e) {
      _fail(e);
    }
  }

  void toggleTheme() {
    final nextTheme = isDark ? 'day' : 'night';
    unawaited(
      updateSettings(_settings.copyWith(theme: nextTheme), quiet: true),
    );
  }

  void toggleLayoutMode() {
    unawaited(
      updateSettings(
        _settings.copyWith(
          layoutMode: layoutMode == FolioLayoutMode.openFolio
              ? 'bubbles'
              : 'open_folio',
        ),
        quiet: true,
      ),
    );
  }

  void syncLocale(String locale) {
    unawaited(updateSettings(_settings.copyWith(locale: locale), quiet: true));
  }
}
