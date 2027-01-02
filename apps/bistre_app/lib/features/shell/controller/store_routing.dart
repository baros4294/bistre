import 'package:flutter/foundation.dart'
    show ChangeNotifier, Listenable, VoidCallback;

import 'catalog_store.dart';
import 'media_voice_store.dart';
import 'session_store.dart';
import 'thread_store.dart';
import 'ui_prefs_store.dart';

export 'stores/render_projection_sync.dart';

/// Bitmask flags selecting which domain stores and side-effects a controller mutation notifies.
abstract final class StoreMask {
  static const int session = 1 << 0, feed = 1 << 1, sidebarRun = 1 << 2;
  static const int composerSession = 1 << 3, thread = 1 << 4;
  static const int catalog = 1 << 5, composerCatalog = 1 << 6, media = 1 << 7;
  static const int prefs = 1 << 8, appearance = 1 << 9;
  static const int contextUsage = 1 << 10, panel = 1 << 11;
  static const int settingsPanel = 1 << 12;

  static const int run = session | feed | sidebarRun | composerSession;
  static const int threadSwitch = thread | run;
  static const int threadCtx = thread | contextUsage;
  static const int catalogComposer = catalog | composerCatalog;
  static const int provider = catalogComposer;
  static const int providerSync = provider | session | composerSession;
  static const int providerSettings = providerSync | prefs;
  static const int sessionComposer = session | composerSession;
  static const int prefsAppearance = prefs | appearance;
  static const int all = threadSwitch | provider | media | prefs;
}

/// Cached per-region merged [Listenable]s and targeted notification router for the five stores.
final class ShellStoreBindings {
  ShellStoreBindings(
    SessionStore session,
    ThreadStore thread,
    CatalogStore catalog,
    MediaVoiceStore media,
    UiPrefsStore prefs,
  ) : _session = session,
      _prefs = prefs,
      _stores = <ChangeNotifier>[session, thread, catalog, media, prefs],
      _routes = <(int, VoidCallback)>[
        (StoreMask.session, session.notify),
        (StoreMask.feed, session.notifyFeed),
        (StoreMask.sidebarRun, session.notifySidebarRun),
        (StoreMask.composerSession, session.notifyComposer),
        (StoreMask.thread, thread.notify),
        (StoreMask.catalog, catalog.notify),
        (StoreMask.composerCatalog, catalog.notifyComposer),
        (StoreMask.media, media.notify),
        (StoreMask.prefs, () => prefs.notify(syncAppearance: false)),
        (StoreMask.panel, prefs.notifyPanel),
        (StoreMask.settingsPanel, prefs.notifySettingsPanel),
      ],
      feed = Listenable.merge([
        thread,
        session.feedRevision,
        catalog.composerRevision,
        prefs,
      ]),
      feedUpdates = Listenable.merge([thread, session.feedRevision]),
      composer = Listenable.merge([
        thread,
        session.composerRevision,
        catalog.composerRevision,
        media,
        prefs,
      ]),
      header = Listenable.merge([
        thread,
        session,
        catalog,
        prefs,
        prefs.panelRevision,
      ]),
      sidebar = Listenable.merge([
        thread,
        session.sidebarRunRevision,
        prefs,
        prefs.sidebarTabNotifier,
        prefs.sidebarThreadScopeNotifier,
      ]),
      sidebarFilter = prefs.sidebarFilterQuery,
      sidebarAssistants = Listenable.merge([prefs.sidebarFilterQuery, catalog]),
      workspace = Listenable.merge([
        thread,
        session.feedRevision,
        thread.search,
        catalog.composerRevision,
        prefs,
      ]),
      panes = Listenable.merge([prefs, prefs.panelRevision]),
      modal = Listenable.merge([prefs, prefs.panelRevision, media]),
      settings = Listenable.merge([
        prefs,
        prefs.settingsRevision,
        prefs.settingsTabNotifier,
        catalog,
        session.settingsDiagnosticRevision,
      ]),
      windowTitle = Listenable.merge([
        thread,
        session.sidebarRunRevision,
        prefs,
        prefs.panelRevision,
      ]),
      modelPicker = Listenable.merge([catalog, prefs]);

  final SessionStore _session;
  final UiPrefsStore _prefs;
  final List<ChangeNotifier> _stores;
  final List<(int, VoidCallback)> _routes;

  final Listenable feed, feedUpdates, composer, header, sidebar;
  final Listenable sidebarFilter, sidebarAssistants, workspace, panes;
  final Listenable modal, settings, windowTitle, modelPicker;

  Listenable sidebarList(bool assistantTab) =>
      assistantTab ? sidebarAssistants : sidebarFilter;

  /// Dispatches [mask] notifications to only the owning domain stores and gated side-effects.
  void dispatch(
    int mask, {
    required VoidCallback onAttachments,
    required VoidCallback onContextUsage,
    required VoidCallback onAggregate,
  }) {
    if (_session.disposed || mask == 0) return;
    if ((mask & (StoreMask.media | StoreMask.catalog)) != 0) onAttachments();
    if ((mask & StoreMask.appearance) != 0) _prefs.syncAppearance();
    if ((mask & StoreMask.contextUsage) != 0) onContextUsage();
    for (final (bit, notify) in _routes) {
      if ((mask & bit) != 0) notify();
    }
    onAggregate();
  }

  /// Disposes all five bound domain stores.
  void dispose() {
    for (final store in _stores) {
      store.dispose();
    }
  }
}
