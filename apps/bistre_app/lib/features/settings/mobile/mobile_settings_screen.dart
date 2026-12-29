import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../appearance/appearance_settings_view.dart';
import '../general/general_settings_view.dart';
import '../providers/budget_safety_settings_view.dart';
import '../providers/default_models_settings_view.dart';
import '../providers/providers_settings_view.dart';
import '../shared/settings_error_banner.dart';
import '../shared/settings_master_detail.dart' show SettingsDrilldownRow;

/// Lean mobile Settings screen mounted by the Android entrypoint.
///
/// Imports only cross-platform settings views (General, Appearance, Providers,
/// Default Models, Trust) so desktop-only `features/settings/shell` and
/// `features/settings/agent` trees are excluded from the Android AOT snapshot.
class MobileSettingsScreen extends StatefulWidget {
  const MobileSettingsScreen({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<MobileSettingsScreen> createState() => _MobileSettingsScreenState();
}

class _MobileSettingsScreenState extends State<MobileSettingsScreen> {
  static const List<(SettingsTab, BistreUiIcon, L10nKey)> _tabs = [
    (SettingsTab.general, BistreUiIcon.settings, L10nKey.settingsTabGeneral),
    (
      SettingsTab.appearance,
      BistreUiIcon.palette,
      L10nKey.settingsTabAppearance,
    ),
    (SettingsTab.providers, BistreUiIcon.key, L10nKey.settingsTabProviders),
    (
      SettingsTab.defaultModels,
      BistreUiIcon.sliders,
      L10nKey.settingsTabDefaultModels,
    ),
    (SettingsTab.trust, BistreUiIcon.shield, L10nKey.settingsTabTrust),
  ];

  SettingsTab? _activeTab;
  bool _navigatedBack = false;
  int _transitionGen = 0;
  bool Function()? _subpageBackHandler;

  @override
  void initState() {
    super.initState();
    _syncRequestedTab();
    widget.onRegisterBackHandler?.call(_handleBack);
  }

  @override
  void didUpdateWidget(covariant MobileSettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncRequestedTab();
    widget.onRegisterBackHandler?.call(_handleBack);
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    super.dispose();
  }

  void _syncRequestedTab() {
    final target = widget.controller.settingsTab;
    if (widget.controller.pendingSettingsSectionKey != null) {
      if (_tabs.any((t) => t.$1 == target)) _activeTab = target;
    }
  }

  bool _handleBack() {
    if (_subpageBackHandler?.call() == true) return true;
    if (_activeTab != null) {
      setState(() {
        _activeTab = null;
        _navigatedBack = true;
        _transitionGen++;
        _subpageBackHandler = null;
      });
      return true;
    }
    return false;
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final active = _activeTab;
    final title = active == null
        ? l10n.t(L10nKey.settingsTitle)
        : l10n.t(_tabs.firstWhere((t) => t.$1 == active).$3);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.borderHairline)),
      ),
      child: BistreSpacing.xy(12, 10).pad(
        bistreRow([
          BistreIconButton(
            icon: BistreUiIcon.arrowBack,
            semanticsLabel: active == null
                ? l10n.t(L10nKey.settingsBackToChat)
                : l10n.t(L10nKey.settingsTitle),
            onPressed: () {
              if (!_handleBack()) widget.controller.closeSettings();
            },
          ),
          InkText.title(title, singleLine: true).exp,
        ], spacing: 8),
      ),
    );
  }

  Widget _buildHub(BistreThemeData theme, BistreLocalizationController l10n) =>
      ScrollEdgeFade(
        fadeColor: theme.bgCanvas,
        child: SingleChildScrollView(
          padding: BistreSpacing.xy(16, 16),
          child: BistreSettingsSection(
            children: [
              for (final (tab, icon, labelKey) in _tabs)
                SettingsDrilldownRow(
                  icon: icon,
                  label: l10n.t(labelKey),
                  onTap: () {
                    widget.controller.setSettingsTab(tab);
                    setState(() {
                      _activeTab = tab;
                      _navigatedBack = false;
                      _transitionGen++;
                      _subpageBackHandler = null;
                    });
                  },
                ),
            ],
          ),
        ),
      );

  Widget _buildPage(FolioController ctrl, SettingsTab tab) => switch (tab) {
    SettingsTab.general => GeneralSettingsView(
      controller: ctrl,
      onRegisterBackHandler: (h) => _subpageBackHandler = h,
    ),
    SettingsTab.appearance => AppearanceSettingsView(
      controller: ctrl,
      onRegisterBackHandler: (h) => _subpageBackHandler = h,
    ),
    SettingsTab.providers => ProvidersSettingsView(
      controller: ctrl,
      onRegisterBackHandler: (h) => _subpageBackHandler = h,
    ),
    SettingsTab.defaultModels => DefaultModelsSettingsView(controller: ctrl),
    SettingsTab.trust => BudgetSafetySettingsView(controller: ctrl),
    SettingsTab.agent || SettingsTab.data => GeneralSettingsView(
      controller: ctrl,
      onRegisterBackHandler: (h) => _subpageBackHandler = h,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final activeChild = _activeTab == null
        ? _buildHub(theme, l10n)
        : _buildPage(ctrl, _activeTab!);
    final slideOffset = _transitionGen == 0
        ? Offset.zero
        : (_navigatedBack ? const Offset(-0.04, 0) : const Offset(0.04, 0));
    return ColoredBox(
      color: theme.bgCanvas,
      child: BistreSafeArea(
        child: bistreColumn([
          _buildHeader(theme, l10n),
          SettingsErrorBanner.padded(ctrl, horizontal: BistreSpacing.s16),
          FolioFadeSlide(
            key: ValueKey<Object?>(_activeTab ?? 'hub'),
            beginOffset: slideOffset,
            fade: _transitionGen > 0,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: activeChild,
          ).exp,
        ]),
      ),
    );
  }
}
