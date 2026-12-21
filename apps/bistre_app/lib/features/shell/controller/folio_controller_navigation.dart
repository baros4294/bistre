import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show Listenable;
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
import 'kv_persistence_helper.dart';
import 'ui_prefs_store.dart';

/// Appearance, fonts, shortcuts, settings persistence, tabs, and navigation actions
/// of [FolioController].
mixin FolioNavigationMixin on FolioControllerBase {
  // --- Fonts, Pricing & Window Bounds ---

  Future<void> ensureSystemFontsLoaded() async {
    if (prefs.systemFontsLoaded || prefs.loadingSystemFonts) return;
    prefs.loadingSystemFonts = true;
    final fonts = await BistreFontManager.discoverSystemFonts();
    prefs.systemFonts = fonts;
    prefs.systemFontsLoaded = true;
    prefs.loadingSystemFonts = false;
    if (!session.disposed) notify(StoreMask.prefs);
  }

  /// Listenable for the active sidebar tab's inner list (filter query, plus catalog on assistants tab).
  Listenable get sidebarList =>
      stores.sidebarList(prefs.sidebarTab == SidebarTab.assistant);

  /// Starts a public price-list refresh now (Settings -> Safety & Budget).
  Future<void> refreshPrices() => guardVoid(gateway.refreshPrices);

  Future<void> _commitFont(
    bool mono,
    String loaded,
    String family,
    String path,
    L10nKey toast,
  ) async {
    if (mono) {
      prefs.loadedMonoFontFamily = loaded;
    } else {
      prefs.loadedProseFontFamily = loaded;
    }
    await applySettingsPatch(
      (s) => mono
          ? s.copyWith(monoFontFamily: family, monoFontPath: path)
          : s.copyWith(proseFontFamily: family, proseFontPath: path),
      quiet: true,
    );
    showToast(toast);
  }

  Future<bool> _applyFont(bool mono, String family, String path) async {
    final loaded = await BistreFontManager.loadFontFromFile(
      path,
      preferredFamily: family,
    );
    if (loaded == null) return false;
    await _commitFont(mono, loaded, family, path, L10nKey.toastFontLoaded);
    return true;
  }

  Future<bool> applyLocalProseFont({
    required String familyLabel,
    required String filePath,
  }) => _applyFont(false, familyLabel, filePath);

  Future<bool> applyLocalMonoFont({
    required String familyLabel,
    required String filePath,
  }) => _applyFont(true, familyLabel, filePath);

  Future<void> _resetFont(bool mono) => _commitFont(
    mono,
    mono ? BistreTypography.fontMono : BistreTypography.fontProse,
    '',
    '',
    L10nKey.toastSettingsSaved,
  );

  Future<void> resetProseFont() => _resetFont(false);
  Future<void> resetMonoFont() => _resetFont(true);

  /// The app is going to the background or closing: the bounds are saved at once.
  Future<void> persistCurrentWindowBounds() async {
    if (session.bootState != BootState.ready) return;
    final bounds = await BistreDesktopHost.readWindowBounds();
    if (bounds == null) return;
    await persistWindowBounds(bounds, immediate: true);
  }

  /// A resize sends bounds on every tick; they join the serialized settings patch pipeline
  /// so a change made meanwhile is never undone (`A-045`).
  Future<void> persistWindowBounds(
    DesktopWindowBounds bounds, {
    bool immediate = false,
  }) async {
    if (session.bootState != BootState.ready) return;
    final encoded = bounds.toJsonString();
    if (encoded == prefs.settings.windowBoundsJson &&
        prefs.pendingQuietSettings == null) {
      return;
    }
    await applySettingsPatch(
      (s) => s.copyWith(windowBoundsJson: encoded),
      quiet: !immediate,
      notifyUi: false,
      showSavedToast: false,
    );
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

  String shortcutFor(String actionId) => shortcutBindings[actionId] ?? '';

  Future<void> setShortcutBinding(String actionId, String combo) =>
      updateSettings(
        prefs.settings.copyWith(
          customShortcutsJson: jsonEncode(<String, String>{
            ...shortcutBindings,
            actionId: combo,
          }),
        ),
      );

  Future<void> resetShortcuts() =>
      updateSettings(prefs.settings.copyWith(customShortcutsJson: ''));

  void setSystemBrightness(bool isDark) {
    if (prefs.systemIsDark == isDark) return;
    prefs.systemIsDark = isDark;
    if (prefs.settings.theme == 'system') {
      notify(StoreMask.prefsAppearance);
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
    notify(StoreMask.thread);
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
    notify(StoreMask.thread);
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

  void _setBoolFlag(bool current, void Function() update) {
    if (!current) return;
    update();
    notify(StoreMask.prefs);
  }

  void openTabSwitcher() => _setBoolFlag(!prefs.tabSwitcherOpen, () {
    prefs.tabSwitcherOpen = true;
    prefs.commandPaletteOpen = false;
  });

  void closeTabSwitcher() =>
      _setBoolFlag(prefs.tabSwitcherOpen, () => prefs.tabSwitcherOpen = false);

  // --- Navigation & Layout Controls ---

  void toggleSidebar() {
    final nextOpen = !prefs.sidebarOpen;
    prefs.sidebarOpen = nextOpen;
    sidebarOpenNotifier.value = nextOpen;
    if (session.bootState != BootState.ready) return;
    // Wait until after the 240 ms sidebar slide settles before issuing the quiet SQLite write.
    unawaited(
      applySettingsPatch(
        (s) => s.copyWith(sidebarOpen: nextOpen),
        quiet: true,
        notifyUi: false,
        showSavedToast: false,
        debounce: UiPrefsStore.sidebarSaveDebounce,
      ),
    );
  }

  void toggleInspector() {
    prefs.inspectorOpen = !prefs.inspectorOpen;
    if (prefs.inspectorOpen) {
      prefs.studioPaneOpen = false;
      unawaited(refreshThreadSummary());
    }
    notify(StoreMask.prefs);
  }

  void openStudioPane() {
    if (!prefs.studioPaneOpen) toggleStudioPane();
  }

  void toggleStudioPane() {
    prefs.studioPaneOpen = !prefs.studioPaneOpen;
    if (prefs.studioPaneOpen) {
      prefs.inspectorOpen = false;
      unawaited(refreshRunsAndPower());
      unawaited(refreshThreadSummary());
    }
    notify(StoreMask.prefs);
  }

  void setSidebarTab(SidebarTab tab) =>
      _setBoolFlag(prefs.sidebarTab != tab, () => prefs.sidebarTab = tab);

  void setSidebarFilter(String query) => sidebarFilterQuery.value = query;

  void toggleSearchPanel() {
    prefs.searchPanelOpen = !prefs.searchPanelOpen;
    if (!prefs.searchPanelOpen) search.clear();
    notify(StoreMask.prefs);
  }

  void setSearchAllThreads(bool allThreads) {
    search.update(allThreads: allThreads);
    if (search.query.isNotEmpty) unawaited(updateSearch(search.query));
  }

  String? get pendingSettingsSectionKey => prefs.pendingSettingsSectionKey;

  void clearPendingSettingsSectionKey() =>
      prefs.pendingSettingsSectionKey = null;

  /// Resolves the native window title, hiding sensitive chat titles when privacy masking is on.
  String effectiveWindowTitle({
    required String appTitle,
    String? defaultThreadTitle,
  }) {
    if (prefs.settings.maskWindowTitleAndNotifications || prefs.settingsOpen) {
      return appTitle;
    }
    final raw = threadStore.activeThread?.title.trim() ?? '';
    final def = defaultThreadTitle ?? threadStore.defaultThreadTitle;
    if (raw.isEmpty || raw == def) return appTitle;
    return '$raw — $appTitle';
  }

  void syncPrivacyWindowTitle({required String appTitle}) {
    final masked = prefs.settings.maskWindowTitleAndNotifications;
    final key =
        '$masked|${prefs.settingsOpen}|${threadStore.activeThread?.title ?? ''}';
    if (prefs.lastWindowTitleKey == key) return;
    final wasMasked = prefs.lastWindowTitleKey?.startsWith('true|') ?? false;
    prefs.lastWindowTitleKey = key;
    if (!masked && !wasMasked) return;
    unawaited(
      BistreDesktopHost.setWindowTitle(
        effectiveWindowTitle(appTitle: appTitle),
      ),
    );
  }

  void openSettings([SettingsTab? tab]) {
    prefs.openSettingsState(tab: tab, clearTarget: true);
    setSettingsTab(prefs.settingsTab);
  }

  void openSettingsAt(
    SettingsTab tab, {
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
  }) {
    prefs.openSettingsState(
      tab: tab,
      sectionKey: sectionKey,
      anchorKey: anchorKey,
      disclosureId: disclosureId,
      settingKey: settingKey,
    );
    setSettingsTab(tab);
  }

  bool Function()? _projectEditorCloseGuard;
  bool Function()? _assistantEditorCloseGuard;

  void registerProjectEditorCloseGuard(bool Function()? guard) =>
      _projectEditorCloseGuard = guard;

  void registerAssistantEditorCloseGuard(bool Function()? guard) =>
      _assistantEditorCloseGuard = guard;

  void openProjectEditor(String projectId) {
    catalog.editingProjectId = projectId;
    prefs.assistantEditorOpen = false;
    prefs.projectEditorOpen = true;
    notify(StoreMask.catalog | StoreMask.prefs);
  }

  void closeProjectEditor() => _setBoolFlag(
    prefs.projectEditorOpen,
    () => prefs.projectEditorOpen = false,
  );

  void requestCloseProjectEditor() {
    if (!prefs.projectEditorOpen) return;
    if (_projectEditorCloseGuard?.call() == true) return;
    closeProjectEditor();
  }

  void openProjectSettings([String? projectId]) {
    if (projectId != null) catalog.editingProjectId = projectId;
    prefs.projectEditorOpen = false;
    openSettings(SettingsTab.projects);
  }

  void openAssistantEditor([String? assistantId]) {
    catalog.editingAssistantId = assistantId;
    prefs.projectEditorOpen = false;
    prefs.assistantEditorOpen = true;
    notify(StoreMask.catalog | StoreMask.prefs);
  }

  void closeAssistantEditor() => _setBoolFlag(
    prefs.assistantEditorOpen,
    () => prefs.assistantEditorOpen = false,
  );

  void requestCloseAssistantEditor() {
    if (!prefs.assistantEditorOpen) return;
    if (_assistantEditorCloseGuard?.call() == true) return;
    closeAssistantEditor();
  }

  void openAssistantSettings([String? assistantId]) {
    if (assistantId != null) catalog.editingAssistantId = assistantId;
    prefs.assistantEditorOpen = false;
    openSettings(SettingsTab.assistants);
  }

  void closeSettings() =>
      _setBoolFlag(prefs.settingsOpen, () => prefs.settingsOpen = false);

  void setSettingsTab(SettingsTab tab) {
    prefs.settingsTab = tab;
    if (tab == SettingsTab.appearance) unawaited(ensureSystemFontsLoaded());
    notify(StoreMask.prefs);
  }

  void toggleCommandPalette() {
    prefs.commandPaletteOpen = !prefs.commandPaletteOpen;
    notify(StoreMask.prefs);
  }

  void closeCommandPalette() => _setBoolFlag(
    prefs.commandPaletteOpen,
    () => prefs.commandPaletteOpen = false,
  );

  /// Answers Escape across open modals, quote, search, and side panes (`handleEscape`).
  void handleEscape() {
    final actions = <(bool, VoidCallback)>[
      (media.previewingAttachment != null, closeAttachmentPreview),
      (media.inspectingTurnNode != null, closeTurnDetails),
      (prefs.projectEditorOpen, requestCloseProjectEditor),
      (prefs.assistantEditorOpen, requestCloseAssistantEditor),
      (prefs.pinnedPanelOpen, closePinnedPanel),
      (prefs.tabSwitcherOpen, closeTabSwitcher),
      (prefs.sessionTreeOpen, closeSessionTree),
      (prefs.commandPaletteOpen, closeCommandPalette),
      (prefs.settingsOpen, closeSettings),
      (threadStore.quotedExcerpt != null, clearQuote),
      (prefs.searchPanelOpen, toggleSearchPanel),
      (prefs.inspectorOpen, toggleInspector),
      (prefs.studioPaneOpen, toggleStudioPane),
    ];
    for (final (open, dismiss) in actions) {
      if (open) {
        dismiss();
        return;
      }
    }
  }

  void replyToPassage(String content) {
    final compact = content.replaceAll(RegExp(r'\s+'), ' ').trim();
    threadStore.quotedExcerpt = clipText(compact, 96);
    notify(StoreMask.thread);
  }

  void clearQuote() {
    threadStore.quotedExcerpt = null;
    notify(StoreMask.thread);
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

  /// Applies [patch] to the latest settings state (merging any pending quiet update) and
  /// serializes writes through `prefs.settingsSaveChain` keyed by `prefs.settingsSeq` (`A-045`).
  Future<bool> applySettingsPatch(
    EngineSettings Function(EngineSettings current) patch, {
    bool quiet = false,
    bool notifyUi = true,
    bool? showSavedToast,
    Duration? debounce,
  }) async {
    if (session.bootState != BootState.ready) return false;
    final prevSettings = prefs.settings;
    final prevLocale = prevSettings.locale;
    final base = prefs.pendingQuietSettings ?? prevSettings;
    final next = patch(base);
    final seq = ++prefs.settingsSeq;
    prefs.settings = next;
    prefs.sidebarOpen = next.sidebarOpen;
    sidebarOpenNotifier.value = prefs.sidebarOpen;
    if (next.locale != prevLocale) await onLocaleSynced?.call(next.locale);
    if (notifyUi) notify(StoreMask.prefsAppearance);
    prefs.settingsSaveTimer?.cancel();
    final toast = showSavedToast ?? !quiet;
    if (quiet) {
      prefs.pendingQuietSettings = next;
      prefs.settingsSaveTimer = Timer(
        debounce ?? UiPrefsStore.settingsSaveDebounce,
        () {
          final latest = prefs.pendingQuietSettings;
          final latestSeq = prefs.settingsSeq;
          prefs.pendingQuietSettings = null;
          if (latest != null) {
            unawaited(
              _enqueueSettingsPersist(
                latestSeq,
                latest,
                showSavedToast: toast,
                notifyUi: notifyUi,
              ),
            );
          }
        },
      );
      return true;
    }
    prefs.pendingQuietSettings = null;
    return _enqueueSettingsPersist(
      seq,
      next,
      showSavedToast: toast,
      notifyUi: notifyUi,
      prevSettings: prevSettings,
    );
  }

  /// Applies [next] at once through the serialized settings patch pipeline (`A-045`).
  Future<bool> updateSettings(EngineSettings next, {bool quiet = false}) =>
      applySettingsPatch((_) => next, quiet: quiet);

  Future<bool> _enqueueSettingsPersist(
    int seq,
    EngineSettings next, {
    required bool showSavedToast,
    required bool notifyUi,
    EngineSettings? prevSettings,
  }) {
    final prev = prefs.settingsSaveChain;
    Future<bool> run() async {
      if (session.disposed || seq != prefs.settingsSeq) return false;
      try {
        final saved = await gateway.saveSettings(next);
        // An older save's response never overwrites a newer value.
        if (seq != prefs.settingsSeq) return false;
        prefs.settings = saved;
        if (showSavedToast) showToast(L10nKey.toastSettingsSaved);
        if (notifyUi) notify(StoreMask.prefsAppearance);
        return true;
      } catch (e) {
        if (prevSettings != null &&
            !session.disposed &&
            seq == prefs.settingsSeq) {
          prefs.settings = prevSettings;
          prefs.sidebarOpen = prevSettings.sidebarOpen;
          sidebarOpenNotifier.value = prevSettings.sidebarOpen;
        }
        failControllerWithToast(this, e);
        return false;
      }
    }

    late final Future<bool> op;
    op = (prev == null ? run() : prev.then((_) => run())).whenComplete(() {
      if (identical(prefs.settingsSaveChain, op)) {
        prefs.settingsSaveChain = null;
      }
    });
    prefs.settingsSaveChain = op;
    return op;
  }
}
