import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/host_bridge.dart';
import 'folio_controller.dart';

/// Fonts, desktop window bounds, keyboard shortcuts, privacy title, links,
/// clipboard, and toast operations mixed into [SettingsController].
mixin SettingsHostPrefsMixin on SettingsControllerBase {
  // --- Fonts ---

  Future<void> ensureSystemFontsLoaded() async {
    if (prefs.systemFontsLoaded || prefs.loadingSystemFonts) return;
    prefs.loadingSystemFonts = true;
    prefs
      ..systemFonts = await BistreFontManager.discoverSystemFonts()
      ..systemFontsLoaded = true
      ..loadingSystemFonts = false;
    if (!session.disposed) folio.notify(StoreMask.settingsPanel);
  }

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
    final famOk = await applySettingMutation(
      EngineSettingMutation.textValue(
        mono ? 'mono_font_family' : 'prose_font_family',
        family,
      ),
      quiet: true,
      notifyUi: false,
    );
    final pathOk = await applySettingMutation(
      EngineSettingMutation.textValue(
        mono ? 'mono_font_path' : 'prose_font_path',
        path,
      ),
      quiet: true,
    );
    if (famOk && pathOk) folio.showToast(toast);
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

  Future<void> applyBundledProseFont(String family) =>
      _commitFont(false, family, family, '', L10nKey.toastSettingsSaved);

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

  // --- Window Bounds & Privacy Title ---

  Future<void> persistCurrentWindowBounds() async {
    if (session.bootState != BootState.ready) return;
    final bounds = await BistreHostBridge.desktop?.readWindowBounds();
    if (bounds != null) await persistWindowBounds(bounds, immediate: true);
  }

  Future<void> persistWindowBounds(
    DesktopWindowBounds bounds, {
    bool immediate = false,
  }) async {
    if (session.bootState != BootState.ready) return;
    final encoded = bounds.encodeWire();
    if (encoded == prefs.settings.windowBoundsJson &&
        pendingWindowBoundsJson == null) {
      return;
    }
    pendingWindowBoundsJson = encoded;
    if (immediate) {
      windowBoundsFlushScheduled = false;
      final latest = pendingWindowBoundsJson;
      pendingWindowBoundsJson = null;
      if (latest != null && latest != prefs.settings.windowBoundsJson) {
        await applySettingMutation(
          EngineSettingMutation.textValue('window_bounds_json', latest),
          quiet: true,
          notifyUi: false,
        );
      }
      return;
    }
    if (windowBoundsFlushScheduled) return;
    windowBoundsFlushScheduled = true;
    await Future<void>.microtask(() async {
      windowBoundsFlushScheduled = false;
      final latest = pendingWindowBoundsJson;
      pendingWindowBoundsJson = null;
      if (session.disposed ||
          latest == null ||
          latest == prefs.settings.windowBoundsJson) {
        return;
      }
      await applySettingMutation(
        EngineSettingMutation.textValue('window_bounds_json', latest),
        quiet: true,
        notifyUi: false,
      );
    });
  }

  String effectiveWindowTitle({
    required String appTitle,
    String? defaultThreadTitle,
  }) {
    if (prefs.settings.maskWindowTitleAndNotifications || prefs.settingsOpen) {
      return appTitle;
    }
    final raw = threadStore.activeThread?.title.trim() ?? '';
    final def = defaultThreadTitle ?? threadStore.defaultThreadTitle;
    return raw.isEmpty || raw == def ? appTitle : '$raw - $appTitle';
  }

  void syncPrivacyWindowTitle({required String appTitle}) {
    final masked = prefs.settings.maskWindowTitleAndNotifications;
    final key =
        '$masked|${prefs.settingsOpen}|${threadStore.activeThread?.title ?? ''}';
    if (prefs.lastWindowTitleKey == key) return;
    final wasMasked = prefs.lastWindowTitleKey?.startsWith('true|') ?? false;
    prefs.lastWindowTitleKey = key;
    if (!masked && !wasMasked) return;
    final desktop = BistreHostBridge.desktop;
    if (desktop != null) {
      unawaited(
        desktop.setWindowTitle(effectiveWindowTitle(appTitle: appTitle)),
      );
    }
  }

  // --- Shortcuts ---

  Map<String, String> get shortcutBindings {
    final result = <String, String>{
      for (final spec in ShortcutActionSpec.defaults)
        spec.id: spec.defaultCombo,
    };
    if (tryDecodeJsonMap(prefs.settings.customShortcutsJson) case final m?) {
      for (final kv in m.entries) {
        if (kv.value is String && (kv.value! as String).trim().isNotEmpty) {
          result[kv.key] = (kv.value! as String).trim();
        }
      }
    }
    return result;
  }

  String shortcutFor(String actionId) => shortcutBindings[actionId] ?? '';

  Future<void> setShortcutBinding(String actionId, String combo) =>
      applySettingMutation(
        EngineSettingMutation.textValue(
          'custom_shortcuts_json',
          jsonEncode(<String, String>{...shortcutBindings, actionId: combo}),
        ),
      );

  Future<void> resetShortcuts() => applySettingMutation(
    const EngineSettingMutation.textValue('custom_shortcuts_json', ''),
  );

  // --- Links, Clipboard & Toasts ---

  Future<void> openWebLink(String url) async {
    if (!await BistreHostBridge.openWebLink(url)) {
      folio.showToast(L10nKey.chatSourceOpenFailed, tone: ToastTone.error);
    }
  }

  Future<void> copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    folio.showToast(L10nKey.toastCopied);
  }

  void showToast(
    L10nKey key, {
    Map<String, Object?>? args,
    String? detail,
    ToastTone tone = ToastTone.info,
    L10nKey? actionKey,
    VoidCallback? onAction,
    Duration? duration,
  }) {
    if (session.disposed) return;
    folio.toast.show(
      ToastMessage(
        key,
        args: args,
        detail: detail,
        tone: tone,
        actionKey: actionKey,
        onAction: onAction,
      ),
      duration ?? ToastDuration.brief.value,
    );
  }
}
