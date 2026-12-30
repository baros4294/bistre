import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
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
import '../shared/settings_search.dart';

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
  static const List<(SettingsTab, L10nKey, BistreUiIcon)> _tabs = [
    (SettingsTab.general, L10nKey.settingsTabGeneral, BistreUiIcon.settings),
    (
      SettingsTab.appearance,
      L10nKey.settingsTabAppearance,
      BistreUiIcon.palette,
    ),
    (SettingsTab.providers, L10nKey.settingsTabProviders, BistreUiIcon.key),
    (
      SettingsTab.defaultModels,
      L10nKey.settingsTabDefaultModels,
      BistreUiIcon.sliders,
    ),
    (SettingsTab.trust, L10nKey.settingsTabTrust, BistreUiIcon.shield),
  ];

  final TextEditingController _queryCtrl = TextEditingController();
  final FocusNode _queryFocus = FocusNode();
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
    _queryCtrl.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  void _syncRequestedTab() {
    final ctrl = widget.controller;
    final target = ctrl.settingsTab;
    if ((ctrl.pendingSettingsSectionKey != null ||
            ctrl.prefs.pendingSettingsAnchorKey != null) &&
        _tabs.any((t) => t.$1 == target)) {
      _activeTab = target;
    }
  }

  bool _handleBack() {
    if (_subpageBackHandler?.call() == true) return true;
    if (_activeTab == null && _queryCtrl.text.isNotEmpty) {
      setState(_queryCtrl.clear);
      return true;
    }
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

  void _openTab(SettingsTab tab, [SettingsSearchMatch? match]) {
    widget.controller.openSettingsAt(
      tab,
      sectionKey: match?.entry.sectionKey,
      settingKey: match?.entry.anchorKey,
      anchorKey: match?.entry.anchorKey,
      disclosureId: match?.entry.disclosureId,
    );
    setState(() {
      _activeTab = tab;
      _navigatedBack = false;
      _transitionGen++;
      _subpageBackHandler = null;
      _queryCtrl.clear();
    });
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final active = _activeTab;
    final title = active == null
        ? l10n.t(L10nKey.settingsTitle)
        : l10n.t(_tabs.firstWhere((t) => t.$1 == active).$2);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.borderHairline)),
      ),
      child: BistreSpacing.xy(12, 10).pad(
        bistreColumn([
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
          if (active == null)
            BistreSearchField(
              controller: _queryCtrl,
              focusNode: _queryFocus,
              placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
              semanticsLabel: l10n.t(L10nKey.settingsSearchPlaceholder),
              clearSemanticsLabel: l10n.t(L10nKey.settingsClearSearch),
              compact: true,
              onChanged: (_) => setState(() {}),
              onClear: () => setState(_queryCtrl.clear),
            ),
        ], spacing: BistreSpacing.s8),
      ),
    );
  }

  Widget _buildHub(BistreThemeData theme, BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    final q = _queryCtrl.text.trim();
    final visible = [
      for (final t in _tabs)
        if (settingsTabMatches(l10n, ctrl.settingsProjection, t, q)) t,
    ];
    if (visible.isEmpty) {
      return FolioEmptyState(
        icon: BistreUiIcon.search,
        title: l10n.t(L10nKey.settingsSearchEmpty),
        actionLabel: q.isNotEmpty ? l10n.t(L10nKey.settingsClearSearch) : null,
        onAction: q.isNotEmpty ? () => setState(_queryCtrl.clear) : null,
        announce: true,
      );
    }
    return ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: SingleChildScrollView(
        padding: BistreSpacing.xy(16, 16),
        child: BistreSettingsSection(
          children: [
            for (final (tab, labelKey, icon) in visible) ...[
              SettingsDrilldownRow(
                icon: icon,
                label: l10n.t(labelKey),
                onTap: () => _openTab(tab),
              ),
              if (q.isNotEmpty)
                for (final m in settingsMatchingEntries(
                  l10n,
                  ctrl.settingsProjection,
                  tab,
                  q,
                ).take(kSettingsSearchCollapsedLimit))
                  SettingsDrilldownRow(
                    label: m.label,
                    onTap: () => _openTab(tab, m),
                  ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPage(
    BistreLocalizationController l10n,
    FolioController ctrl,
    SettingsTab tab,
  ) {
    final page = switch (tab) {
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
    return SettingsAnchorScope(
      pendingAnchorKey: ctrl.prefs.pendingSettingsAnchorKey,
      navigationSeq: ctrl.prefs.settingsNavigationSeq,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onAnchorConsumed: ctrl.prefs.clearSettingsTarget,
      onHighlightCleared: ctrl.clearHighlightedSetting,
      announcementForAnchor: (anchorKey) {
        final entry = settingsSearchEntryByAnchor(
          ctrl.settingsProjection,
          anchorKey,
        );
        return entry == null
            ? null
            : l10n.t(L10nKey.settingsSearchRevealed, {
                'label': settingsSearchEntryLabel(l10n, entry),
              });
      },
      child: page,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final activeChild = _activeTab == null
        ? _buildHub(theme, l10n)
        : _buildPage(l10n, ctrl, _activeTab!);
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
