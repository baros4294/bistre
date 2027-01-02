import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/controls/resize_divider.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart'
    show folioFloatingSheet, folioScrollHeaderCastShadows, textScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_layout_surface.dart' show SettingsErrorBanner;
import 'settings_mobile.dart';
import 'settings_nav_rail.dart';

/// Settings pages in list order (wide nav and phone list): 7 focused pages.
const List<(SettingsTab, L10nKey, BistreUiIcon)> kSettingsTabs =
    <(SettingsTab, L10nKey, BistreUiIcon)>[
      (SettingsTab.general, L10nKey.settingsTabGeneral, BistreUiIcon.sliders),
      (
        SettingsTab.appearance,
        L10nKey.settingsTabAppearance,
        BistreUiIcon.palette,
      ),
      (SettingsTab.providers, L10nKey.settingsTabProviders, BistreUiIcon.key),
      (
        SettingsTab.defaultModels,
        L10nKey.settingsTabDefaultModels,
        BistreUiIcon.think,
      ),
      (SettingsTab.trust, L10nKey.settingsTabTrust, BistreUiIcon.shield),
      (SettingsTab.agent, L10nKey.settingsTabAgent, BistreUiIcon.terminal),
      (SettingsTab.data, L10nKey.settingsTabData, BistreUiIcon.server),
    ];

/// Localized 1-line summary for each top-level Settings tab (shared by desktop nav & phone list).
String settingsTabSummary(
  BistreLocalizationController l10n,
  FolioController ctrl,
  SettingsTab tab,
) => switch (tab) {
  SettingsTab.general => l10n.t(L10nKey.settingsSubGeneral),
  SettingsTab.appearance => l10n.t(L10nKey.settingsSubAppearance),
  SettingsTab.providers => l10n.joinMeta([
    if (ctrl.activeProvider?.name.isNotEmpty ?? false)
      ctrl.activeProvider!.name,
    l10n.t(L10nKey.settingsSubProviders, {'count': ctrl.providers.length}),
  ]),
  SettingsTab.defaultModels => l10n.t(L10nKey.settingsSubDefaultModels),
  SettingsTab.trust => l10n.t(L10nKey.settingsSubTrust),
  SettingsTab.agent => l10n.t(L10nKey.settingsSubAgent),
  SettingsTab.data => l10n.t(L10nKey.settingsSubUpdates),
};

/// Canonical responsive Studio Atelier Settings Workspace for Desktop and Android.
///
/// At 720 px and wider the searchable navigation rail sits beside a zero-flash
/// [FolioSurfaceDeck.indexed] page deck with one shared editorial page header.
/// Narrower viewports use the phone drill-down layout (`settings_mobile.dart`)
/// with Android back and start-edge swipe stepping.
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
  final Map<SettingsTab, bool Function()> _subpageBacks =
      <SettingsTab, bool Function()>{};
  final KeyedFocusNodes _tabHeaderFocus = KeyedFocusNodes(
    'settings_tab_header',
  );
  final ValueNotifier<double> _settingsHeaderDepth = ValueNotifier<double>(0.0);
  double? _customNavWidth;

  void _setSettingsHeaderDepth(double next) {
    if (_settingsHeaderDepth.value == next) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _settingsHeaderDepth.value != next) {
          _settingsHeaderDepth.value = next;
        }
      });
      return;
    }
    _settingsHeaderDepth.value = next;
  }

  @override
  void Function(bool Function()? handler) backRegistrarFor(SettingsTab tab) =>
      (handler) {
        if (handler == null) {
          _subpageBacks.remove(tab);
        } else {
          _subpageBacks[tab] = handler;
        }
      };

  @override
  void initState() {
    super.initState();
    widget.onRegisterBackHandler?.call(handleBack);
    if (controller.settingsController.settingsProjection.sections.isEmpty) {
      unawaited(controller.settingsController.refreshSettingsProjection());
    }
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
    _subpageBacks.clear();
    _tabHeaderFocus.dispose();
    _settingsHeaderDepth.dispose();
    disposeMobile();
    super.dispose();
  }

  /// Android back order: active sub-page, mobile search, mobile page, then close Settings.
  @override
  bool handleBack() {
    if (!mounted) return false;
    if (_subpageBacks[controller.settingsTab]?.call() == true) return true;
    if (stepBack()) return true;
    controller.settingsController.closeSettings();
    return true;
  }

  Widget _buildDesktopHeader(
    BuildContext context,
    BistreLocalizationController l10n,
    (SettingsTab, L10nKey, BistreUiIcon) tab,
  ) {
    final compact = textScaleOf(context) >= 1.5;
    return settingsPagePadding(
      context,
      top: compact ? 14 : 20,
      bottom: compact ? 2 : 4,
    ).pad(
      SettingsPageHeader(
        title: l10n.t(tab.$2),
        role: compact ? InkTextRole.titleLarge : InkTextRole.displayHero,
        focusNode: _tabHeaderFocus.nodeFor(tab.$1.name),
      ).align(AlignmentDirectional.centerStart).rail(),
    );
  }

  Widget _buildDesktopTabPane(
    BuildContext context,
    BistreLocalizationController l10n,
    FolioController ctrl,
    (SettingsTab, L10nKey, BistreUiIcon) tab, {
    required bool active,
  }) => buildAnchorScope(
    l10n,
    ctrl,
    active: active,
    child: NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (active && n.depth == 0 && n.metrics.axis == Axis.vertical) {
          final raw = (n.metrics.extentBefore / 16.0).clamp(0.0, 1.0);
          final next = (raw * 20.0).round() / 20.0;
          _setSettingsHeaderDepth(next);
        }
        return false;
      },
      child: bistreColumn([
        _buildDesktopHeader(context, l10n, tab),
        buildActivePage(ctrl, tab.$1).exp,
      ], max: true),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;
    final sc = ctrl.settingsController;
    final activeTab = ctrl.settingsTab;
    final activeIndex = math.max(
      0,
      kSettingsTabs.indexWhere((t) => t.$1 == activeTab),
    );

    return FocusScope(
      autofocus: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isWide =
              constraints.maxWidth >= BistreBreakpoints.inspectorDock ||
              (constraints.maxWidth / textScaleOf(context)) >=
                  BistreBreakpoints.phone;
          wideLayout = isWide;
          if (!isWide) {
            return ColoredBox(
              color: theme.bgCanvas,
              child: buildMobile(context),
            );
          }
          final baseNav = (constraints.maxWidth * 0.22).clamp(248.0, 340.0);
          final maxNavWidth = math
              .min(
                BistreSpacing.settingsNavMaxWidth,
                math.max(
                  BistreSpacing.settingsNavMinWidth,
                  constraints.maxWidth - 420.0,
                ),
              )
              .clamp(
                BistreSpacing.settingsNavMinWidth,
                BistreSpacing.settingsNavMaxWidth,
              );
          final defaultNavWidth = math
              .min(
                baseNav * math.min(textScaleOf(context), 1.35),
                constraints.maxWidth * 0.36,
              )
              .clamp(BistreSpacing.settingsNavMinWidth, maxNavWidth);
          final navWidth = (_customNavWidth ?? defaultNavWidth).clamp(
            BistreSpacing.settingsNavMinWidth,
            maxNavWidth,
          );
          final settingsSheet = folioFloatingSheet(
            theme,
            padding: const EdgeInsetsDirectional.fromSTEB(0, 8, 12, 0),
            child: FocusTraversalGroup(
              child: BistreSafeArea(
                top: false,
                start: false,
                includeKeyboard: true,
                child: SettingsErrorBanner.wrapPane(
                  ctrl,
                  child: RepaintBoundary(
                    child: FolioSurfaceDeck.indexed(
                      index: activeIndex,
                      itemCount: kSettingsTabs.length,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      itemBuilder: (ctx, i) => _buildDesktopTabPane(
                        ctx,
                        l10n,
                        ctrl,
                        kSettingsTabs[i],
                        active: i == activeIndex,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          return ColoredBox(
            color: theme.bgSurface,
            child: bistreColumn([
              _buildTopBar(theme, l10n, ctrl),
              Stack(
                clipBehavior: Clip.none,
                children: [
                  bistreRow(
                    [
                      FocusTraversalGroup(
                        child: SizedBox(
                          width: navWidth,
                          child: ColoredBox(
                            color: theme.bgSurface,
                            child: BistreSafeArea(
                              top: false,
                              end: false,
                              includeKeyboard: true,
                              child: SearchableSettingsNav(
                                key: const ValueKey<String>(
                                  'settings.nav_rail',
                                ),
                                tabs: kSettingsTabs,
                                selected: activeTab,
                                projection: sc.settingsProjection,
                                highlightedAnchorKey:
                                    ctrl.highlightedSettingKey,
                                reduceMotionOverride: ctrl.reduceMotionOverride,
                                onSelected: (tab, [match]) {
                                  final targetTab = match?.entry.tab ?? tab;
                                  sc.openSettingsAt(
                                    targetTab,
                                    sectionKey: match?.entry.sectionKey,
                                    settingKey: match?.entry.anchorKey,
                                    anchorKey: match?.entry.anchorKey,
                                    disclosureId: match?.entry.disclosureId,
                                  );
                                  restoreFocusNextFrame(
                                    _tabHeaderFocus.nodeFor(targetTab.name),
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                      ),
                      settingsSheet.exp,
                    ],
                    max: true,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                  ),
                  PositionedDirectional(
                    start: navWidth,
                    top: 0,
                    bottom: 0,
                    child: ResizeDivider(
                      key: const ValueKey<String>(
                        'settings.nav_resize_divider',
                      ),
                      width: navWidth,
                      defaultWidth: defaultNavWidth,
                      minWidth: BistreSpacing.settingsNavMinWidth,
                      maxWidth: maxNavWidth,
                      paneSide: ResizePaneSide.leading,
                      hideIdleLine: true,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      semanticsLabel: l10n.t(L10nKey.shellResizeSettingsNav),
                      semanticsHint: l10n.t(L10nKey.shellResizeHint),
                      onChanged: (next) => setState(() {
                        _customNavWidth = (next - defaultNavWidth).abs() < 0.25
                            ? null
                            : next;
                      }),
                    ),
                  ),
                ],
              ).exp,
            ], max: true),
          );
        },
      ),
    );
  }

  Widget _buildTopBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => ValueListenableBuilder<double>(
    valueListenable: _settingsHeaderDepth,
    builder: (_, depth, child) => DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface,
        boxShadow: folioScrollHeaderCastShadows(theme, depth),
      ),
      child: child,
    ),
    child: BistreSafeArea(
      bottom: false,
      child: ConstrainedBox(
        key: const ValueKey<String>('settings.top_bar_band'),
        constraints: const BoxConstraints(
          minHeight: BistreSpacing.topBarHeight,
        ),
        child: BistreSpacing.xy(BistreSpacing.s16, 8).pad(
          bistreRow(
            [
              EngravedButton(
                label: l10n.t(L10nKey.settingsBackToChat),
                quiet: true,
                compact: true,
                icon: BistreUiIcon.arrowBack,
                iconSize: 14,
                iconColor: theme.inkSecondary,
                onPressed: ctrl.settingsController.closeSettings,
              ),
              SizedBox(
                height: 18,
                width: 1,
                child: ColoredBox(color: theme.borderHairline),
              ),
              SettingsPageHeader(
                title: l10n.t(L10nKey.settingsTitle),
                role: InkTextRole.titleMedium,
                fontWeight: FontWeight.w600,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ).exp,
            ],
            spacing: 14,
            max: true,
          ),
        ),
      ),
    ),
  );
}
