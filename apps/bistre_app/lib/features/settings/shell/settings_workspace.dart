import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'diagnostic_log_card.dart' show HighlightedSettingBanner;
import 'settings_helpers.dart' show SettingsHoverTile;
import 'settings_mobile.dart';
import 'settings_rows.dart' show SettingsSearchField;

export 'diagnostic_log_card.dart' show HighlightedSettingBanner;

/// Settings pages in list order (wide nav and phone list): 7 focused pages (ADR-0022).
const List<(SettingsTab, L10nKey, BistreUiIcon)> kSettingsTabs =
    <(SettingsTab, L10nKey, BistreUiIcon)>[
      (SettingsTab.providers, L10nKey.settingsTabProviders, BistreUiIcon.key),
      (
        SettingsTab.assistants,
        L10nKey.settingsTabAssistants,
        BistreUiIcon.assistant,
      ),
      (SettingsTab.projects, L10nKey.settingsTabProjects, BistreUiIcon.folder),
      (
        SettingsTab.appearance,
        L10nKey.settingsTabAppearance,
        BistreUiIcon.palette,
      ),
      (SettingsTab.trust, L10nKey.settingsTabTrust, BistreUiIcon.shield),
      (SettingsTab.agent, L10nKey.settingsTabAgent, BistreUiIcon.code),
      (SettingsTab.updates, L10nKey.settingsTabUpdates, BistreUiIcon.download),
    ];

/// Full-window Studio Atelier Settings Workspace replacing the cramped modal popup.
/// Provides generous breathing room for Providers & Keys, Assistants, Appearance/Fonts,
/// Safety & Unlimited Budget, Updates & Local Storage, Language, and Custom Shortcuts.
///
/// At 720 px and wider the page list sits beside the page. Narrower windows (phones, large
/// text) use the compact phone layout (`settings_mobile.dart`): a card list of pages,
/// one page at a time, with Android back and a start-edge swipe stepping back.
class SettingsWorkspace extends StatefulWidget {
  const SettingsWorkspace({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<SettingsWorkspace> createState() => _SettingsWorkspaceState();
}

class _SettingsWorkspaceState extends State<SettingsWorkspace>
    with MobileSettingsMixin {
  FolioController get controller => widget.controller;
  bool Function()? _subpageBack;

  @override
  void registerSubpageBack(bool Function()? handler) {
    _subpageBack = handler;
  }

  @override
  void initState() {
    super.initState();
    widget.onRegisterBackHandler?.call(handleBack);
  }

  @override
  void didUpdateWidget(covariant SettingsWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onRegisterBackHandler != widget.onRegisterBackHandler) {
      oldWidget.onRegisterBackHandler?.call(null);
      widget.onRegisterBackHandler?.call(handleBack);
    }
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    _subpageBack = null;
    disposeMobile();
    super.dispose();
  }

  /// Android back order: active sub-page, mobile search, mobile page, then close Settings.
  @override
  bool handleBack() {
    if (!mounted) return false;
    if (_subpageBack?.call() == true) return true;
    if (stepBack()) return true;
    controller.closeSettings();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;

    return ColoredBox(
      color: theme.bgCanvas,
      child: FolioFadeSlide(
        beginOffset: const Offset(0, 0.015),
        fade: false,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isWide =
                (constraints.maxWidth / textScaleOf(context)) >=
                BistreBreakpoints.phone;
            wideLayout = isWide;
            if (!isWide) return buildMobile(context);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsTopBar(
                  title: l10n.t(L10nKey.settingsTitle),
                  backLabel: l10n.t(L10nKey.settingsBackToChat),
                  onBack: ctrl.closeSettings,
                ),
                const FolioDivider(),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: textScaledWidth(context, 256),
                        child: ColoredBox(
                          color: theme.bgSurface.withValues(
                            alpha: theme.isDark ? 0.55 : 0.65,
                          ),
                          child: BistreSafeArea(
                            top: false,
                            end: false,
                            includeKeyboard: true,
                            child: _SearchableSettingsNav(
                              tabs: kSettingsTabs,
                              selected: ctrl.settingsTab,
                              onSelected: (tab, [label]) =>
                                  ctrl.openSettingsAt(tab, settingKey: label),
                            ),
                          ),
                        ),
                      ),
                      const FolioDivider(vertical: true),
                      Expanded(
                        child: BistreSafeArea(
                          top: false,
                          start: false,
                          includeKeyboard: true,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (ctrl.highlightedSettingKey != null &&
                                  ctrl.highlightedSettingKey!.isNotEmpty)
                                HighlightedSettingBanner(
                                  label: ctrl.highlightedSettingKey!,
                                  onDismiss: ctrl.clearHighlightedSetting,
                                ),
                              Expanded(
                                child: FolioFadeSlide(
                                  key: ValueKey<SettingsTab>(ctrl.settingsTab),
                                  beginOffset: const Offset(0, 0.012),
                                  fade: false,
                                  reduceMotionOverride:
                                      ctrl.reduceMotionOverride,
                                  child: buildActivePage(
                                    ctrl,
                                    ctrl.settingsTab,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SettingsTopBar extends StatelessWidget {
  const _SettingsTopBar({
    required this.title,
    required this.backLabel,
    required this.onBack,
  });

  final String title;
  final String backLabel;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return ColoredBox(
      color: theme.bgCanvas,
      child: BistreSafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: BistreSpacing.s16,
            vertical: 10,
          ),
          child: Row(
            children: [
              EngravedButton(
                label: backLabel,
                compact: true,
                leading: BistreIcon(
                  BistreUiIcon.arrowBack,
                  size: 14,
                  color: theme.inkPrimary,
                ),
                onPressed: onBack,
              ),
              const SizedBox(width: 14),
              SizedBox(
                height: 18,
                width: 1,
                child: ColoredBox(color: theme.borderHairline),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: InkText(
                  title,
                  role: InkTextRole.titleMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsNavTile extends StatelessWidget {
  const _SettingsNavTile({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final BistreUiIcon icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SettingsHoverTile(
      label: label,
      selected: selected,
      borderRadius: BistreRadius.card,
      onTap: onTap,
      builder: (_, hovered) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.bgElevated
              : (hovered ? theme.hoverTint : null),
          borderRadius: BistreRadius.card,
          border: selected ? Border.all(color: theme.borderHairline) : null,
          boxShadow: selected ? theme.cardShadow : null,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 11,
            vertical: 9,
          ),
          child: Row(
            children: [
              // Active category: the single bold rubric mark.
              if (selected)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 8),
                  child: SizedBox(
                    width: kRubricMarkWidth,
                    height: 16,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.accentWax,
                        borderRadius: BistreRadius.tiny,
                      ),
                    ),
                  ),
                ),
              BistreIcon(
                icon,
                size: 15,
                color: selected ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: InkText(
                  label,
                  role: selected
                      ? InkTextRole.labelStrong
                      : InkTextRole.bodyCompact,
                  color: selected ? theme.inkPrimary : theme.inkSecondary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Catalog key prefixes whose text belongs to each settings page; searching matches the page
/// name and every label on it.
const Map<SettingsTab, List<String>> settingsSearchPrefixes =
    <SettingsTab, List<String>>{
      SettingsTab.providers: <String>[
        'provider.',
        'settings.provider',
        'settings.model',
        'settings.default_models',
        'settings.history_limit',
        'settings.tab.providers',
        'settings.tab.default_models',
        'chat.reasoning_effort',
      ],
      SettingsTab.assistants: <String>[
        'settings.assistant',
        'settings.presets.',
        'settings.tab.assistants',
        'assistant.',
      ],
      SettingsTab.projects: <String>[
        'settings.projects',
        'settings.tab.projects',
      ],
      SettingsTab.appearance: <String>[
        'settings.appearance',
        'settings.prefs',
        'settings.desktop',
        'settings.profile',
        'settings.language',
        'settings.tab.appearance',
        'settings.tab.shortcuts',
        'shortcut.',
        'shortcuts.',
        'shell.theme.',
        'shell.layout.',
      ],
      SettingsTab.trust: <String>[
        'settings.trust',
        'settings.budget',
        'settings.prices',
        'settings.tab.trust',
      ],
      SettingsTab.agent: <String>[
        'settings.agent',
        'settings.sleep',
        'settings.tab.agent',
        'settings.tab.memory',
        'chat.persistent_mode',
        'memory.',
        'automations.',
        'skills.',
      ],
      SettingsTab.updates: <String>[
        'settings.ota',
        'settings.storage',
        'settings.sync',
        'settings.engine',
        'settings.updates',
        'settings.tab.updates',
      ],
    };

/// Whether [tab] matches the lower-cased query by its name or any label on it.
bool settingsTabMatches(
  BistreLocalizationController l10n,
  (SettingsTab, L10nKey, BistreUiIcon) tab,
  String q,
) {
  if (q.isEmpty || l10n.t(tab.$2).toLowerCase().contains(q)) return true;
  final prefixes = settingsSearchPrefixes[tab.$1] ?? const <String>[];
  return L10nKey.values.any(
    (k) =>
        prefixes.any(k.key.startsWith) && l10n.t(k).toLowerCase().contains(q),
  );
}

/// The settings on [tab] whose label matches [q] (short labels only, not hints), so the
/// results say which setting matched.
List<String> settingsMatchingLabels(
  BistreLocalizationController l10n,
  SettingsTab tab,
  String q,
) {
  if (q.isEmpty) return const <String>[];
  final prefixes = settingsSearchPrefixes[tab] ?? const <String>[];
  final out = <String>{};
  for (final k in L10nKey.values) {
    if (!prefixes.any(k.key.startsWith)) continue;
    final text = l10n.t(k);
    if (text.length > 48 || text.contains('{')) continue;
    if (text.toLowerCase().contains(q)) out.add(text);
    if (out.length == 3) break;
  }
  return out.toList();
}

class _SearchableSettingsNav extends StatefulWidget {
  const _SearchableSettingsNav({
    required this.tabs,
    required this.selected,
    required this.onSelected,
  });

  final List<(SettingsTab, L10nKey, BistreUiIcon)> tabs;
  final SettingsTab selected;
  final void Function(SettingsTab tab, [String? matchLabel]) onSelected;

  @override
  State<_SearchableSettingsNav> createState() => _SearchableSettingsNavState();
}

class _SearchableSettingsNavState extends State<_SearchableSettingsNav> {
  final TextEditingController _query = TextEditingController();
  final FocusNode _focus = FocusNode();

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final q = _query.text.trim().toLowerCase();
    final visible = widget.tabs
        .where((t) => settingsTabMatches(l10n, t, q))
        .toList();
    return ScrollEdgeFade(
      fadeColor: theme.bgSurface,
      child: ListView(
        primary: false,
        padding: const EdgeInsetsDirectional.fromSTEB(12, 16, 12, 20),
        children: [
          SettingsSearchField(
            controller: _query,
            focusNode: _focus,
            placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
            onSubmitted: () {
              if (visible.isNotEmpty) widget.onSelected(visible.first.$1);
            },
            onChanged: () => setState(() {}),
          ),
          const SizedBox(height: BistreSpacing.s12),
          for (final t in visible) ...[
            _SettingsNavTile(
              icon: t.$3,
              label: l10n.t(t.$2),
              selected: widget.selected == t.$1,
              onTap: () => widget.onSelected(t.$1),
            ),
            const SizedBox(height: 3),
            for (final label in settingsMatchingLabels(l10n, t.$1, q))
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 36, bottom: 3),
                child: PressFeedback(
                  pressScale: kRowPressScale,
                  hoverScale: 1,
                  child: PressableArea(
                    label: label,
                    onPressed: () => widget.onSelected(t.$1, label),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        vertical: 4,
                      ),
                      child: InkText(
                        label,
                        role: InkTextRole.captionMeta,
                        color: theme.inkSecondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
              ),
          ],
          if (visible.isEmpty)
            Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: InkText(
                l10n.t(L10nKey.settingsSearchEmpty),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            ),
        ],
      ),
    );
  }
}
