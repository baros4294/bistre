import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/font_manager.dart';
import '../../chat/feed/plain_preview.dart';
import '../chrome/shortcut_combo.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'ui_prefs_store.dart';

/// Appearance, fonts, shortcuts, settings persistence, tabs, and navigation actions
/// of [FolioController].
mixin FolioNavigationMixin on FolioControllerBase {
  // --- Fonts, Pricing & Window Bounds ---

  Future<void> ensureSystemFontsLoaded() async {
    if (prefs.systemFonts.isNotEmpty || prefs.loadingSystemFonts) return;
    prefs.loadingSystemFonts = true;
    notify();
    prefs.systemFonts = await BistreFontManager.discoverSystemFonts();
    prefs.loadingSystemFonts = false;
    notify();
  }

  /// Starts a public price-list refresh now (Settings -> Safety & Budget).
  Future<void> refreshPrices() async {
    try {
      await gateway.refreshPrices();
    } catch (e) {
      fail(e);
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
    prefs.loadedProseFontFamily = loaded;
    await updateSettings(
      prefs.settings.copyWith(
        proseFontFamily: familyLabel,
        proseFontPath: filePath,
      ),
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
    prefs.loadedMonoFontFamily = loaded;
    await updateSettings(
      prefs.settings.copyWith(
        monoFontFamily: familyLabel,
        monoFontPath: filePath,
      ),
      quiet: true,
    );
    showToast(L10nKey.toastFontLoaded);
    return true;
  }

  Future<void> resetProseFont() async {
    prefs.loadedProseFontFamily = BistreTypography.fontProse;
    await updateSettings(
      prefs.settings.copyWith(proseFontFamily: '', proseFontPath: ''),
      quiet: true,
    );
    showToast(L10nKey.toastSettingsSaved);
  }

  Future<void> resetMonoFont() async {
    prefs.loadedMonoFontFamily = BistreTypography.fontMono;
    await updateSettings(
      prefs.settings.copyWith(monoFontFamily: '', monoFontPath: ''),
      quiet: true,
    );
    showToast(L10nKey.toastSettingsSaved);
  }

  /// The app is going to the background or closing: the bounds are saved at once.
  Future<void> persistCurrentWindowBounds() async {
    if (session.bootState != BootState.ready) return;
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
    if (session.bootState != BootState.ready) return;
    final encoded = bounds.toJsonString();
    if (encoded == prefs.settings.windowBoundsJson &&
        prefs.pendingQuietSettings == null)
      return;
    final seq = ++prefs.settingsSeq;
    final next = prefs.settings.copyWith(windowBoundsJson: encoded);
    prefs.settings = next;
    prefs.settingsSaveTimer?.cancel();
    if (immediate) {
      prefs.pendingQuietSettings = null;
      await _persistSettings(seq, next, quiet: true);
      return;
    }
    prefs.pendingQuietSettings = next;
    prefs.settingsSaveTimer = Timer(UiPrefsStore.settingsSaveDebounce, () {
      prefs.pendingQuietSettings = null;
      unawaited(_persistSettings(seq, next, quiet: true));
    });
  }

  // --- Shortcuts ---

  Map<String, String> get shortcutBindings {
    final result = <String, String>{
      for (final spec in ShortcutActionSpec.defaults)
        spec.id: spec.defaultCombo,
    };
    final raw = prefs.settings.customShortcutsJson.trim();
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
      prefs.settings.copyWith(customShortcutsJson: jsonEncode(next)),
    );
  }

  Future<void> resetShortcuts() async {
    await updateSettings(prefs.settings.copyWith(customShortcutsJson: ''));
  }

  void setSystemBrightness(bool isDark) {
    if (prefs.systemIsDark == isDark) return;
    prefs.systemIsDark = isDark;
    if (prefs.settings.theme == 'system') {
      notify();
    }
  }

  // --- Open Chat Tabs ---

  /// Open chats as tabs, skipping deleted ones.
  List<EngineThread> get openTabs => <EngineThread>[
    for (final id in threadStore.openTabIds)
      if (threadStore.threads.where((t) => t.id == id).firstOrNull
          case final t?)
        t,
  ];

  /// Closes a tab; closing the current one switches to its neighbour.
  Future<void> closeTab(String threadId) async {
    final index = threadStore.openTabIds.indexOf(threadId);
    if (index < 0) return;
    threadStore.openTabIds.removeAt(index);
    if (threadStore.activeThread?.id == threadId &&
        threadStore.openTabIds.isNotEmpty) {
      await selectThread(
        threadStore.openTabIds[index.clamp(
          0,
          threadStore.openTabIds.length - 1,
        )],
      );
      return;
    }
    notify();
  }

  /// Open non-active tabs that have no committed messages and are not streaming.
  List<EngineThread> get emptyOpenTabs => <EngineThread>[
    for (final tab in openTabs)
      if (tab.id != threadStore.activeThread?.id &&
          tab.activeHeadNodeId == null &&
          !isThreadStreaming(tab.id))
        tab,
  ];

  /// Closes every open empty tab at once.
  void closeEmptyTabs() {
    final emptyIds = <String>{for (final t in emptyOpenTabs) t.id};
    if (emptyIds.isEmpty) return;
    threadStore.openTabIds.removeWhere(emptyIds.contains);
    notify();
  }

  /// Cycles through open tabs (`Ctrl+Tab` / `Ctrl+Shift+Tab`).
  Future<void> cycleTab(int delta) async {
    final tabs = openTabs;
    if (tabs.length < 2) return;
    final activeId = threadStore.activeThread?.id;
    final here = tabs.indexWhere((t) => t.id == activeId);
    final start = here < 0 ? 0 : here;
    final next = (start + delta) % tabs.length;
    final wrapped = next < 0 ? next + tabs.length : next;
    await selectThread(tabs[wrapped].id);
  }

  void openTabSwitcher() {
    if (prefs.tabSwitcherOpen) return;
    prefs.tabSwitcherOpen = true;
    prefs.commandPaletteOpen = false;
    notify();
  }

  void closeTabSwitcher() {
    if (!prefs.tabSwitcherOpen) return;
    prefs.tabSwitcherOpen = false;
    notify();
  }

  // --- Navigation & Layout Controls ---

  void toggleSidebar() {
    prefs.sidebarOpen = !prefs.sidebarOpen;
    sidebarOpenNotifier.value = prefs.sidebarOpen;
    if (session.bootState != BootState.ready) return;
    final seq = ++prefs.settingsSeq;
    final next = prefs.settings.copyWith(sidebarOpen: prefs.sidebarOpen);
    prefs.settings = next;
    prefs.settingsSaveTimer?.cancel();
    prefs.pendingQuietSettings = next;
    // Wait until after the 240 ms sidebar slide settles before issuing the quiet SQLite write.
    prefs.settingsSaveTimer = Timer(UiPrefsStore.sidebarSaveDebounce, () {
      prefs.pendingQuietSettings = null;
      unawaited(_persistSettings(seq, next, quiet: true, notify: false));
    });
  }

  void toggleInspector() {
    prefs.inspectorOpen = !prefs.inspectorOpen;
    if (prefs.inspectorOpen) {
      prefs.studioPaneOpen = false;
      unawaited(refreshThreadSummary());
    }
    notify();
  }

  void toggleStudioPane() {
    prefs.studioPaneOpen = !prefs.studioPaneOpen;
    if (prefs.studioPaneOpen) {
      prefs.inspectorOpen = false;
      unawaited(refreshRunsAndPower());
      unawaited(refreshThreadSummary());
    }
    notify();
  }

  void setSidebarTab(SidebarTab tab) {
    if (prefs.sidebarTab == tab) return;
    prefs.sidebarTab = tab;
    notify();
  }

  void setSidebarFilter(String query) {
    sidebarFilterQuery.value = query;
  }

  void toggleSearchPanel() {
    prefs.searchPanelOpen = !prefs.searchPanelOpen;
    if (!prefs.searchPanelOpen) search.clear();
    notify();
  }

  void setSearchAllThreads(bool allThreads) {
    search.update(allThreads: allThreads);
    if (search.query.isNotEmpty) unawaited(updateSearch(search.query));
  }

  void openSettings([SettingsTab? tab]) {
    prefs.commandPaletteOpen = false;
    prefs.settingsOpenedExplicitly = tab != null;
    final target = tab ?? SettingsTab.providers;
    prefs.settingsTab = target;
    prefs.settingsOpen = true;
    if (target == SettingsTab.appearance) {
      unawaited(ensureSystemFontsLoaded());
    }
    notify();
  }

  void openAssistantEditor([String? assistantId]) {
    catalog.editingAssistantId = assistantId;
    openSettings(SettingsTab.assistants);
  }

  void closeSettings() {
    if (!prefs.settingsOpen) return;
    prefs.settingsOpen = false;
    notify();
  }

  void setSettingsTab(SettingsTab tab) {
    prefs.settingsTab = tab;
    if (tab == SettingsTab.appearance) {
      unawaited(ensureSystemFontsLoaded());
    }
    notify();
  }

  void toggleCommandPalette() {
    prefs.commandPaletteOpen = !prefs.commandPaletteOpen;
    notify();
  }

  void closeCommandPalette() {
    if (!prefs.commandPaletteOpen) return;
    prefs.commandPaletteOpen = false;
    notify();
  }

  void handleEscape() {
    if (media.previewingAttachment != null) {
      closeAttachmentPreview();
      return;
    }
    if (media.inspectingTurnNode != null) {
      closeTurnDetails();
      return;
    }
    if (prefs.pinnedPanelOpen) {
      closePinnedPanel();
      return;
    }
    if (prefs.tabSwitcherOpen) {
      closeTabSwitcher();
      return;
    }
    if (prefs.sessionTreeOpen) {
      closeSessionTree();
      return;
    }
    if (prefs.commandPaletteOpen) {
      closeCommandPalette();
      return;
    }
    if (prefs.settingsOpen) {
      closeSettings();
      return;
    }
    // Esc never stops a reply from here (it may come from any text field); only the
    // empty composer, the Stop button, and the stop shortcut do.
    if (threadStore.quotedExcerpt != null) {
      clearQuote();
      return;
    }
    if (prefs.searchPanelOpen) {
      toggleSearchPanel();
      return;
    }
    if (prefs.inspectorOpen) {
      toggleInspector();
      return;
    }
    if (prefs.studioPaneOpen) {
      toggleStudioPane();
    }
  }

  void replyToPassage(String content) {
    final compact = content.replaceAll(RegExp(r'\s+'), ' ').trim();
    threadStore.quotedExcerpt = clipText(compact, 96);
    notify();
  }

  void clearQuote() {
    threadStore.quotedExcerpt = null;
    notify();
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
    Duration? duration,
  }) {
    if (session.disposed) return;
    toast.show(
      ToastMessage(
        key,
        args: args,
        tone: tone,
        actionKey: actionKey,
        onAction: onAction,
      ),
      duration ?? ToastDuration.brief.value,
    );
  }

  // --- Settings Persistence ---

  /// Applies [next] at once. Quiet changes (sliders, toggles) are saved after
  /// [UiPrefsStore.settingsSaveDebounce] so a drag writes once; other changes
  /// save immediately.
  Future<void> updateSettings(EngineSettings next, {bool quiet = false}) async {
    if (session.bootState != BootState.ready) return;
    final seq = ++prefs.settingsSeq;
    prefs.settings = next;
    prefs.sidebarOpen = next.sidebarOpen;
    sidebarOpenNotifier.value = prefs.sidebarOpen;
    onLocaleSynced?.call(next.locale);
    notify();
    prefs.settingsSaveTimer?.cancel();
    if (quiet) {
      prefs.pendingQuietSettings = next;
      prefs.settingsSaveTimer = Timer(UiPrefsStore.settingsSaveDebounce, () {
        prefs.pendingQuietSettings = null;
        unawaited(_persistSettings(seq, next, quiet: true));
      });
      return;
    }
    prefs.pendingQuietSettings = null;
    await _persistSettings(seq, next, quiet: false);
  }

  Future<void> _persistSettings(
    int seq,
    EngineSettings next, {
    required bool quiet,
    bool notify = true,
  }) async {
    try {
      final saved = await gateway.saveSettings(next);
      // An older save's response never overwrites a newer value.
      if (seq != prefs.settingsSeq) return;
      prefs.settings = saved;
      if (!quiet) showToast(L10nKey.toastSettingsSaved);
      if (notify) this.notify();
    } catch (e) {
      fail(e);
    }
  }
}
