import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_text_style.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../assistants/assistant_icon_catalog.dart';
import '../controller/folio_controller.dart';

/// Projected command palette item across built-in actions, chats, assistants,
/// and models.
typedef CommandPaletteEntry = ({
  String section,
  ActionSourceKind source,
  BistreUiIcon icon,
  String label,
  String shortcut,
  bool isKeyCombo,
  VoidCallback onRun,
});

/// Builds and fuzzy-ranks all [CommandPaletteEntry] rows via the Rust action
/// stream projection without capping unlimited collections.
List<CommandPaletteEntry> buildCommandPaletteEntries({
  required BistreLocalizationController l10n,
  required FolioController ctrl,
  required String query,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required VoidCallback onToggleSidebar,
  VoidCallback? onTriggerExport,
}) {
  final actionsSec = l10n.t(L10nKey.paletteSectionActions);
  final chatsSec = l10n.t(L10nKey.paletteSectionFolios);
  final assistantsSec = l10n.t(L10nKey.paletteSectionAssistants);
  final modelsSec = l10n.t(L10nKey.paletteSectionModels);
  final actionSpecs = <(BistreUiIcon, L10nKey, VoidCallback, String?)>[
    (
      BistreUiIcon.newChat,
      L10nKey.shortcutNewFolio,
      () => unawaited(ctrl.createNewFolio()),
      'new_chat',
    ),
    (
      BistreUiIcon.search,
      L10nKey.shortcutFindInChat,
      onTriggerFindInChat,
      'find_in_chat',
    ),
    (BistreUiIcon.chat, L10nKey.shortcutSearch, onTriggerSearch, 'search'),
    (BistreUiIcon.server, L10nKey.studioTitle, ctrl.toggleWorkbench, null),
    (BistreUiIcon.sidebar, L10nKey.shortcutSidebar, onToggleSidebar, 'sidebar'),
    if (ctrl.activeThread != null &&
        ctrl.visibleBranchNodes.isNotEmpty &&
        onTriggerExport != null)
      (
        BistreUiIcon.exportIcon,
        L10nKey.paletteExportChat,
        onTriggerExport,
        null,
      ),
    (BistreUiIcon.key, L10nKey.shortcutSettings, ctrl.openSettings, 'settings'),
    (
      BistreUiIcon.think,
      L10nKey.settingsTabDefaultModels,
      () => ctrl.openSettings(SettingsTab.defaultModels),
      null,
    ),
    (
      BistreUiIcon.keyboard,
      L10nKey.shortcutShortcuts,
      ctrl.openShortcutsOverlay,
      'shortcuts',
    ),
    (
      BistreUiIcon.download,
      L10nKey.settingsSubtabUpdatesUpdates,
      () => ctrl.openSettingsAt(SettingsTab.data, sectionKey: 'updates'),
      null,
    ),
  ];
  final all = <CommandPaletteEntry>[
    for (final (icon, key, onRun, sid) in actionSpecs)
      (
        section: actionsSec,
        source: ActionSourceKind.builtinCommand,
        icon: icon,
        label: l10n.t(key),
        shortcut: sid == null ? '' : ctrl.shortcutFor(sid),
        isKeyCombo: sid != null,
        onRun: onRun,
      ),
    for (final thread in ctrl.threads)
      (
        section: chatsSec,
        source: ActionSourceKind.thread,
        icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.chat,
        label: thread.title,
        shortcut: '',
        isKeyCombo: false,
        onRun: () => unawaited(ctrl.selectThread(thread.id)),
      ),
    for (final assistant in ctrl.assistants)
      (
        section: assistantsSec,
        source: ActionSourceKind.assistant,
        icon: resolveAssistantIcon(assistant.iconSlug),
        label: assistant.name,
        shortcut: assistant.roleSubtitle,
        isKeyCombo: false,
        onRun: () => unawaited(
          ctrl.assistantCatalogController.selectAssistant(assistant.id),
        ),
      ),
    for (final p in ctrl.providers)
      if (p.isReady)
        ..._modelEntries(ctrl, modelsSec, p.id, p.name, p.defaultModel),
  ];
  final byId = <String, CommandPaletteEntry>{};
  final inputs = <ActionItemInput>[
    for (var i = 0; i < all.length; i++)
      () {
        final e = all[i];
        byId['p:$i'] = e;
        return ActionItemInput(
          id: 'p:$i',
          trigger: ActionTriggerKind.palette,
          source: e.source,
          label: e.label,
          section: e.section,
          shortcut: e.shortcut,
          isKeyCombo: e.isKeyCombo,
        );
      }(),
  ];
  final proj = queryActionStream(
    trigger: ActionTriggerKind.palette,
    query: query,
    limit: math.max(1, all.length),
    items: inputs,
  );
  return <CommandPaletteEntry>[
    for (final item in proj.items)
      if (byId[item.id] case final entry?) entry,
  ];
}

Iterable<CommandPaletteEntry> _modelEntries(
  FolioController ctrl,
  String section,
  String providerId,
  String providerName,
  String defaultModel,
) {
  final loaded = ctrl.modelsForProvider(providerId);
  final ids = loaded.isNotEmpty
      ? loaded.map((m) => m.id)
      : (defaultModel.trim().isEmpty
            ? const <String>[]
            : <String>[defaultModel.trim()]);
  return [
    for (final id in ids)
      (
        section: section,
        source: ActionSourceKind.builtinCommand,
        icon: BistreUiIcon.sliders,
        label: id,
        shortcut: providerName,
        isKeyCombo: false,
        onRun: () => unawaited(
          ctrl.providerCatalogController.setActiveProviderAndModel(
            providerId,
            id,
            forOpenChat: true,
          ),
        ),
      ),
  ];
}

double _measureLineHeight(
  String sample,
  TextStyle style,
  TextScaler scaler,
  TextDirection dir,
) {
  final p = TextPainter(
    text: TextSpan(text: sample.isEmpty ? 'Ag' : sample, style: style),
    textDirection: dir,
    textScaler: scaler,
    maxLines: 1,
  );
  try {
    p.layout();
    return p.height;
  } finally {
    p.dispose();
  }
}

/// Computes a row-aligned viewport height so bottom rows never bisect mid-line.
/// Returns `null` when rows stack trailing labels (e.g. 200% text scale).
double? snapCommandPaletteViewportHeight({
  required double availableHeight,
  required double listTopPad,
  required BistreThemeData theme,
  required List<CommandPaletteEntry> entries,
  required TextScaler scaler,
  required TextDirection dir,
  required bool showKeycaps,
  required bool stackTrailing,
}) {
  if (stackTrailing ||
      !availableHeight.isFinite ||
      availableHeight <= 0 ||
      entries.isEmpty) {
    return null;
  }
  TextStyle st(InkTextRole r, Color c) =>
      resolveInkTextStyle(r, theme, color: c, boldText: false);
  final eyebrowStyle = st(InkTextRole.sectionEyebrow, theme.inkMuted);
  final captionH = _measureLineHeight(
    '9',
    st(InkTextRole.captionMeta, theme.inkMuted),
    scaler,
    dir,
  );
  final rowStyle = st(InkTextRole.bodyCompact, theme.inkPrimary);
  final kbdH = _measureLineHeight(
    'Esc',
    BistreTypography.kbdKey(theme.inkSecondary, config: theme.typography),
    scaler,
    dir,
  );
  final capH = math.max(20.0, kbdH + (theme.reducedEffects ? 7.0 : 6.0));
  var used = listTopPad, snapped = 0.0;
  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final headerH = i == 0 || entries[i - 1].section != e.section
        ? (i == 0 ? 12.0 : 21.0) +
              math.max(
                _measureLineHeight(e.section, eyebrowStyle, scaler, dir),
                captionH,
              )
        : 0.0;
    final rowH = math.max(
      18.0,
      _measureLineHeight(e.label, rowStyle, scaler, dir),
    );
    final hasCaps = e.shortcut.isNotEmpty && e.isKeyCombo && showKeycaps;
    final itemH = headerH + (hasCaps ? math.max(rowH, capH) : rowH) + 18.0;
    if (used + itemH <= availableHeight + 0.5) {
      used += itemH;
      snapped = used;
    } else {
      return snapped > 0 ? math.min(snapped, availableHeight) : null;
    }
  }
  return null;
}
