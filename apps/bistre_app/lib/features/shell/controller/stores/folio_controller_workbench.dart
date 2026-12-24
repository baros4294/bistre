import 'dart:async';

import '../folio_controller_base.dart';
import '../folio_controller_models.dart';

/// Unified right-side Workbench dock state and tab switching for [FolioController].
mixin FolioWorkbenchMixin on FolioControllerBase {
  bool get workbenchOpen => prefs.workbenchOpen;
  WorkbenchTab get workbenchTab => prefs.workbenchTab;
  bool get studioPaneOpen => prefs.studioPaneOpen;
  bool get inspectorOpen => prefs.inspectorOpen;

  void _refreshForWorkbenchTab(WorkbenchTab tab) {
    if (tab == WorkbenchTab.work) unawaited(refreshRunsAndPower());
    if (tab == WorkbenchTab.files) {
      unawaited(refreshChatFiles());
      unawaited(refreshCheckpoints());
    }
    unawaited(refreshThreadSummary());
  }

  void toggleWorkbench({WorkbenchTab? tab}) {
    if (prefs.toggleWorkbenchState(tab: tab)) {
      _refreshForWorkbenchTab(prefs.workbenchTab);
    }
    notify(StoreMask.prefs);
  }

  void openWorkbenchTab(WorkbenchTab tab) {
    if (prefs.openWorkbenchState(tab)) _refreshForWorkbenchTab(tab);
    notify(StoreMask.prefs);
  }

  void setWorkbenchTab(WorkbenchTab tab) {
    if (prefs.workbenchTab == tab) return;
    prefs.workbenchTab = tab;
    if (prefs.workbenchOpen) _refreshForWorkbenchTab(tab);
    notify(StoreMask.prefs);
  }

  void closeWorkbench() {
    if (!prefs.workbenchOpen) return;
    prefs.workbenchOpen = false;
    notify(StoreMask.prefs);
  }

  void toggleInspector() => toggleWorkbench(tab: WorkbenchTab.chat);
  void openStudioPane() => openWorkbenchTab(WorkbenchTab.work);
  void toggleStudioPane() => toggleWorkbench(tab: WorkbenchTab.work);
}
