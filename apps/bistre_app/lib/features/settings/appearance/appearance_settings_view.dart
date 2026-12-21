import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/user_avatar_thumb.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart' show disposeNotifiers;
import '../shell/settings_rows.dart';
import '../shell/settings_search_registry.dart' show SettingsDisclosureIds;
import '../shell/settings_sub_tab_bar.dart';
import 'appearance_font_picker_row.dart';
import 'appearance_preferences_extra.dart';
import 'appearance_settings_rows.dart';
import 'appearance_theme_customizer.dart';
import 'language_settings_view.dart';
import 'shortcuts_settings_view.dart';

/// End-user Appearance & Typography Studio: ZERO forced presets:
/// - Live Typography & Accent Preview Card
/// - System | Light | Dark theme + Accent swatches & Custom Hex (#RRGGBB)
/// - Local OS Font Browser & Native `.ttf`/`.otf` Font Picker (Prose & Code)
/// - Continuous Font Size (`12..28px`), Line Spacing (`1.30..2.00`), Reading Width (`600..1120px`)
class AppearanceSettingsView extends StatefulWidget {
  const AppearanceSettingsView({super.key, required this.controller});

  final FolioController controller;

  @override
  State<AppearanceSettingsView> createState() => _AppearanceSettingsViewState();
}

class _AppearanceSettingsViewState extends State<AppearanceSettingsView>
    with SettingsSubTabMixin<AppearanceSettingsView, AppearanceSubTab> {
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _hexCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final FocusNode _nameFocus = FocusNode();
  final TextEditingController _fontSizeCtrl = TextEditingController();
  final TextEditingController _proseFilterCtrl = TextEditingController();
  final TextEditingController _monoFilterCtrl = TextEditingController();
  final FocusNode _hexFocus = FocusNode();
  final FocusNode _fontSizeFocus = FocusNode();
  final FocusNode _proseFilterFocus = FocusNode();
  final FocusNode _monoFilterFocus = FocusNode();

  bool _prosePickerOpen = false;
  bool _monoPickerOpen = false;
  bool _moreDisplayOpen = false;
  bool _hexInvalid = false;
  String _proseFilter = '';
  String _monoFilter = '';
  String _syncedName = '';
  int _syncedFontSize = 15;
  String _syncedHex = '';

  @override
  FolioController get subTabController => widget.controller;
  @override
  ScrollController get subTabScroll => _scrollCtrl;
  @override
  AppearanceSubTab get initialSubTab => AppearanceSubTab.typography;
  @override
  AppearanceSubTab? resolveSubTab({String? sectionKey, String? anchorKey}) =>
      resolveAppearanceSubTab(sectionKey: sectionKey, anchorKey: anchorKey);

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    unawaited(widget.controller.ensureSystemFontsLoaded());
    _syncFieldsFromSettings(force: true);
    _nameFocus.addListener(() {
      if (!_nameFocus.hasFocus) _commitName();
    });
    _fontSizeFocus.addListener(() {
      if (!_fontSizeFocus.hasFocus) _commitTypedFontSize();
    });
    _hexFocus.addListener(() {
      if (!_hexFocus.hasFocus) _applyCustomHex();
    });
    _syncTarget(fromInit: true);
  }

  @override
  void didUpdateWidget(covariant AppearanceSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _syncFieldsFromSettings(force: true);
    }
    _syncTarget();
  }

  @override
  void deactivate() {
    _commitName();
    _commitTypedFontSize();
    if (_hexCtrl.text.trim().toUpperCase() != _syncedHex) {
      _applyCustomHex(reportError: false);
    }
    super.deactivate();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _syncFieldsFromSettings();
    _syncTarget();
  }

  void _syncTarget({bool fromInit = false}) {
    syncSubTabTarget(fromInit: fromInit);
    if (!_moreDisplayOpen &&
        widget.controller.prefs.pendingSettingsDisclosureId ==
            SettingsDisclosureIds.moreDisplay) {
      if (fromInit) {
        _moreDisplayOpen = true;
      } else {
        setState(() => _moreDisplayOpen = true);
      }
    }
  }

  void _syncFieldsFromSettings({bool force = false}) {
    final s = widget.controller.settings;
    final desiredHex = s.customAccentHex.isNotEmpty
        ? s.customAccentHex
        : '#A83625';
    bool canSync(TextEditingController c, FocusNode f) =>
        force || (!f.hasFocus && !isImeComposing(c.value));
    if ((force || s.userDisplayName != _syncedName) &&
        canSync(_nameCtrl, _nameFocus)) {
      _syncedName = s.userDisplayName;
      _nameCtrl.text = s.userDisplayName;
    }
    if ((force || s.fontSizePx != _syncedFontSize) &&
        canSync(_fontSizeCtrl, _fontSizeFocus)) {
      _syncedFontSize = s.fontSizePx;
      _fontSizeCtrl.text = s.fontSizePx.toString();
    }
    if ((force || desiredHex != _syncedHex) && canSync(_hexCtrl, _hexFocus)) {
      _syncedHex = desiredHex;
      _hexCtrl.text = desiredHex;
    }
  }

  void _commitName() {
    final name = _nameCtrl.text.trim();
    if (name == widget.controller.settings.userDisplayName) return;
    _syncedName = name;
    unawaited(
      widget.controller.updateSettings(
        widget.controller.settings.copyWith(userDisplayName: name),
      ),
    );
  }

  void _commitTypedFontSize() {
    final parsed = int.tryParse(_fontSizeCtrl.text.trim());
    if (parsed == null) {
      _fontSizeCtrl.text = widget.controller.settings.fontSizePx.toString();
      return;
    }
    _commitFontSizePx(parsed);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    disposeNotifiers(<ChangeNotifier>[
      _scrollCtrl,
      _hexCtrl,
      _nameCtrl,
      _fontSizeCtrl,
      _proseFilterCtrl,
      _monoFilterCtrl,
      _nameFocus,
      _hexFocus,
      _fontSizeFocus,
      _proseFilterFocus,
      _monoFilterFocus,
    ]);
    super.dispose();
  }

  Future<void> _browseLocalFont({required bool isMono}) async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsAppearanceFontBrowse),
      filterLabel: l10n.t(L10nKey.settingsAppearanceFileFilterFonts),
      filterSpec: '*.ttf;*.otf',
    );
    if (chosen == null || chosen.isEmpty) return;
    final stem = chosen.split(Platform.pathSeparator).last;
    final cleanLabel = stem.replaceAll(
      RegExp(r'\.(ttf|otf)$', caseSensitive: false),
      '',
    );
    if (isMono) {
      await widget.controller.applyLocalMonoFont(
        familyLabel: cleanLabel,
        filePath: chosen,
      );
    } else {
      await widget.controller.applyLocalProseFont(
        familyLabel: cleanLabel,
        filePath: chosen,
      );
    }
  }

  void _applyCustomHex({bool reportError = true}) {
    final parsed = BistreAccentOption.tryParseHex(_hexCtrl.text);
    if (parsed == null) {
      if (reportError && mounted && !_hexInvalid) {
        setState(() => _hexInvalid = true);
      }
      return;
    }
    if (_hexInvalid && mounted) setState(() => _hexInvalid = false);
    final normalized =
        '#${_hexCtrl.text.trim().replaceFirst('#', '').toUpperCase()}';
    _hexCtrl.text = normalized;
    _syncedHex = normalized;
    unawaited(
      widget.controller.updateSettings(
        widget.controller.settings.copyWith(
          accentPreset: 'custom',
          customAccentHex: normalized,
        ),
      ),
    );
  }

  void _commitFontSizePx(int px) {
    final clamped = px.clamp(12, 28);
    _fontSizeCtrl.text = clamped.toString();
    if (clamped == widget.controller.settings.fontSizePx) return;
    _syncedFontSize = clamped;
    unawaited(
      widget.controller.updateSettings(
        widget.controller.settings.copyWith(fontSizePx: clamped),
        quiet: true,
      ),
    );
  }

  Future<void> _pickProfileAvatar() async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsProfileAvatar),
      filterLabel: l10n.t(L10nKey.settingsProvidersFileFilterImages),
      filterSpec: '*.png;*.webp;*.jpg;*.jpeg',
    );
    if (chosen == null || chosen.isEmpty) return;
    await widget.controller.setProfileAvatarPath(chosen);
  }

  void _patchSettings(EngineSettings next) =>
      unawaited(widget.controller.updateSettings(next, quiet: true));

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final tr = l10n.t;
    final ctrl = widget.controller;
    final s = ctrl.settings;
    final lineHeightVal = (s.lineHeightBps.clamp(13000, 20000)) / 10000.0;
    final pad = settingsPagePadding(context, top: 18, bottom: 36);

    final body = ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: CustomScrollView(
        controller: _scrollCtrl,
        scrollCacheExtent: const ScrollCacheExtent.pixels(960),
        slivers: [
          SliverPadding(
            padding: EdgeInsetsDirectional.only(
              start: pad.start,
              end: pad.end,
              top: pad.top,
              bottom: subTab == AppearanceSubTab.typography ? 0 : pad.bottom,
            ),
            sliver: SliverList.list(
              children: [
                SettingsSubTabBar<AppearanceSubTab>(
                  keyPrefix: 'appearance',
                  options: kAppearanceSubTabs,
                  selected: subTab,
                  onSelected: selectSubTab,
                  semanticsLabel: tr(L10nKey.settingsTabAppearance),
                ),
                const SizedBox(height: BistreSpacing.s16),
                if (subTab == AppearanceSubTab.typography) ...[
                  // Live Typography & Theme Preview Card (above the fold on 200% phones).
                  const AppearancePreviewCard(),
                  const SizedBox(height: BistreSpacing.s16),

                  // Section 1: Typography & Local Custom Fonts (directly under Live Preview).
                  BistreSettingsSection(
                    title: tr(L10nKey.settingsAppearanceTypographySection),
                    children: [
                      _buildFontRow(ctrl, isMono: false),
                      _buildFontRow(ctrl, isMono: true),
                      BistreSettingRow(
                        anchorKey: 'appearance.font_size',
                        label: tr(L10nKey.settingsAppearanceFontSize),
                        trailing: Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            SizedBox(
                              width: textScaledWidth(context, 72),
                              child: QuillInput(
                                controller: _fontSizeCtrl,
                                focusNode: _fontSizeFocus,
                                placeholder: '',
                                semanticsLabel: tr(
                                  L10nKey.settingsAppearanceFontSize,
                                ),
                                maxLines: 1,
                                submitOnEnter: false,
                                onSubmitted: _commitTypedFontSize,
                              ),
                            ),
                            if (s.fontSizePx != 15)
                              EngravedButton(
                                label: tr(L10nKey.settingsAppearanceFontReset),
                                compact: true,
                                onPressed: () => _commitFontSizePx(15),
                              ),
                          ],
                        ),
                        bottom: BistreSlider(
                          value: s.fontSizePx.clamp(12, 28).toDouble(),
                          min: 12,
                          max: 28,
                          step: 1,
                          semanticsLabel: tr(
                            L10nKey.settingsAppearanceFontSize,
                          ),
                          onChanged: (v) => _commitFontSizePx(v.round()),
                        ),
                      ),
                      _sliderSettingRow(
                        theme: theme,
                        l10n: l10n,
                        anchorKey: 'appearance.line_spacing',
                        label: tr(L10nKey.settingsAppearanceLineSpacing),
                        valueText: lineHeightVal.toStringAsFixed(2),
                        value: lineHeightVal,
                        min: 1.30,
                        max: 2.00,
                        step: 0.05,
                        onReset: s.lineHeightBps == 16000
                            ? null
                            : () => _patchSettings(
                                s.copyWith(lineHeightBps: 16000),
                              ),
                        onChanged: (v) => _patchSettings(
                          s.copyWith(lineHeightBps: (v * 10000).round()),
                        ),
                      ),
                      _sliderSettingRow(
                        theme: theme,
                        l10n: l10n,
                        anchorKey: 'appearance.reading_width',
                        label: tr(L10nKey.settingsAppearanceReadingWidthLabel),
                        valueText: tr(
                          L10nKey.settingsAppearancePixels,
                          <String, Object?>{'px': s.readingWidthPx},
                        ),
                        value: s.readingWidthPx.toDouble().clamp(
                          BistreSpacing.readingWidthMin,
                          BistreSpacing.readingWidthMax,
                        ),
                        min: BistreSpacing.readingWidthMin,
                        max: BistreSpacing.readingWidthMax,
                        step: 20,
                        onReset:
                            s.readingWidthPx ==
                                BistreSpacing.readingWidthDefault
                            ? null
                            : () => _patchSettings(
                                s.copyWith(
                                  readingWidthPx: BistreSpacing
                                      .readingWidthDefault
                                      .toInt(),
                                ),
                              ),
                        onChanged: (v) => _patchSettings(
                          s.copyWith(readingWidthPx: v.round()),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: BistreSpacing.s16),

                  // Section 2: Theme, Accent & Chat Layout
                  BistreSettingsSection(
                    title: tr(L10nKey.settingsAppearanceThemeSection),
                    children: [
                      SettingsDropdownRow<String>(
                        anchorKey: 'appearance.theme',
                        dropdownKey: const ValueKey<String>(
                          'appearance_theme_dropdown',
                        ),
                        label: tr(L10nKey.settingsAppearanceTheme),
                        selected: s.theme == 'system'
                            ? 'system'
                            : (ctrl.isDark ? 'night' : 'day'),
                        onSelected: (v) => _patchSettings(s.copyWith(theme: v)),
                        options: _iconOptions(l10n, const [
                          (
                            'system',
                            L10nKey.shellThemeSystem,
                            BistreUiIcon.systemTheme,
                          ),
                          ('day', L10nKey.shellThemeDay, BistreUiIcon.sun),
                          ('night', L10nKey.shellThemeNight, BistreUiIcon.moon),
                        ]),
                      ),
                      BistreSettingRow(
                        anchorKey: 'appearance.theme_presets',
                        label: tr(L10nKey.settingsAppearanceThemePresets),
                        bottom: ThemePresetChoices(
                          activePresetId: BistreThemePreset.activePresetId(
                            s.theme,
                            isDark: ctrl.isDark,
                          ),
                          l10n: l10n,
                          onSelectPreset: (presetId) => _patchSettings(
                            s.copyWith(theme: presetId, accentPreset: 'preset'),
                          ),
                        ),
                      ),
                      BistreSettingRow(
                        anchorKey: 'appearance.accent',
                        label: tr(L10nKey.settingsAppearanceAccent),
                        bottom: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final opt in BistreAccentOption.presets)
                                  AccentSwatchPill(
                                    label: _accentLabel(l10n, opt.id),
                                    swatch: theme.isDark
                                        ? opt.nightPrimary
                                        : opt.dayPrimary,
                                    selected: s.accentPreset == opt.id,
                                    onTap: () => _patchSettings(
                                      s.copyWith(accentPreset: opt.id),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                BistreColorPickerButton(
                                  key: const ValueKey<String>(
                                    'appearance_accent_picker_toggle',
                                  ),
                                  color:
                                      BistreAccentOption.tryParseHex(
                                        _hexCtrl.text,
                                      ) ??
                                      theme.accentWax,
                                  semanticsLabel: tr(
                                    L10nKey.settingsAppearancePickColor,
                                  ),
                                  contrastAgainst: theme.bgCanvas,
                                  reduceMotionOverride:
                                      ctrl.reduceMotionOverride,
                                  onChanged: (hex) {
                                    if (_hexInvalid) {
                                      setState(() => _hexInvalid = false);
                                    }
                                    if (!_hexFocus.hasFocus &&
                                        !isImeComposing(_hexCtrl.value)) {
                                      _hexCtrl.text = hex;
                                    }
                                    _patchSettings(
                                      s.copyWith(
                                        accentPreset: 'custom',
                                        customAccentHex: hex,
                                      ),
                                    );
                                  },
                                ),
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: textScaledWidth(context, 148),
                                  ),
                                  child: QuillInput(
                                    controller: _hexCtrl,
                                    focusNode: _hexFocus,
                                    placeholder: tr(
                                      L10nKey.placeholderHexColor,
                                    ),
                                    semanticsLabel: tr(
                                      L10nKey.settingsAppearanceCustomAccentHex,
                                    ),
                                    hasError: _hexInvalid,
                                    maxLines: 1,
                                    submitOnEnter: false,
                                    onChanged: (_) =>
                                        setState(() => _hexInvalid = false),
                                    onSubmitted: _applyCustomHex,
                                  ),
                                ),
                                EngravedButton(
                                  label: tr(L10nKey.settingsBudgetApplyAmount),
                                  compact: true,
                                  onPressed: _applyCustomHex,
                                ),
                              ],
                            ),
                            if (_hexInvalid)
                              SettingsInlineError(
                                message: tr(
                                  L10nKey.settingsAppearanceInvalidHexColor,
                                ),
                              ),
                          ],
                        ),
                      ),
                      AppearanceThemeCustomizer(controller: ctrl),
                      SettingsDropdownRow<String>(
                        anchorKey: 'appearance.layout',
                        dropdownKey: const ValueKey<String>(
                          'appearance_layout_dropdown',
                        ),
                        label: tr(L10nKey.settingsAppearanceLayout),
                        selected: s.layoutMode,
                        onSelected: (v) =>
                            _patchSettings(s.copyWith(layoutMode: v)),
                        options: _iconOptions(l10n, const [
                          (
                            'open_folio',
                            L10nKey.shellLayoutFolio,
                            BistreUiIcon.document,
                          ),
                          (
                            'bubbles',
                            L10nKey.shellLayoutBubbles,
                            BistreUiIcon.bubbles,
                          ),
                        ]),
                      ),
                      SettingsDropdownRow<String>(
                        anchorKey: 'appearance.code_wrap',
                        dropdownKey: const ValueKey<String>(
                          'appearance_code_wrap_dropdown',
                        ),
                        label: tr(L10nKey.settingsAppearanceCodeWrap),
                        description: tr(L10nKey.settingsAppearanceCodeWrapHint),
                        selected: s.codeWrapMode,
                        onSelected: (v) => unawaited(ctrl.setCodeWrapMode(v)),
                        options: settingsDropdownOptions<String>(
                          l10n,
                          const <(String, L10nKey)>[
                            ('auto', L10nKey.settingsAppearanceCodeWrapAuto),
                            ('on', L10nKey.settingsAppearanceCodeWrapOn),
                            ('off', L10nKey.settingsAppearanceCodeWrapOff),
                          ],
                        ),
                      ),
                      SettingsToggleRow(
                        anchorKey: 'appearance.show_tokens',
                        label: tr(L10nKey.settingsAppearanceShowTokens),
                        value: s.showTokenMetrics,
                        reduceMotionOverride: ctrl.reduceMotionOverride,
                        onChanged: (v) =>
                            _patchSettings(s.copyWith(showTokenMetrics: v)),
                      ),
                      SettingsDropdownRow<bool>(
                        anchorKey: 'appearance.motion',
                        dropdownKey: const ValueKey<String>(
                          'appearance_motion_dropdown',
                        ),
                        label: tr(L10nKey.settingsAppearanceMotion),
                        selected: s.reduceMotionOverride,
                        onSelected: (v) =>
                            _patchSettings(s.copyWith(reduceMotionOverride: v)),
                        options: settingsDropdownOptions<bool>(
                          l10n,
                          const <(bool, L10nKey)>[
                            (false, L10nKey.settingsAppearanceMotionSmooth),
                            (true, L10nKey.settingsAppearanceMotionReduced),
                          ],
                        ),
                      ),
                      SettingsToggleRow(
                        anchorKey: 'appearance.enter_sends',
                        label: tr(L10nKey.settingsAppearanceEnterSends),
                        description: s.sendOnEnter
                            ? null
                            : tr(L10nKey.settingsAppearanceEnterSendsOff),
                        value: s.sendOnEnter,
                        reduceMotionOverride: ctrl.reduceMotionOverride,
                        onChanged: (v) =>
                            _patchSettings(s.copyWith(sendOnEnter: v)),
                      ),
                    ],
                  ),
                  const SizedBox(height: BistreSpacing.s16),
                  PressableArea(
                    label: tr(L10nKey.settingsAppearanceMoreOptions),
                    expanded: _moreDisplayOpen,
                    onPressed: () =>
                        setState(() => _moreDisplayOpen = !_moreDisplayOpen),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.symmetric(
                        horizontal: 4,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          BistreIcon(
                            _moreDisplayOpen
                                ? BistreUiIcon.chevronDown
                                : BistreUiIcon.chevronEnd,
                            size: 13,
                            color: theme.inkMuted,
                          ),
                          const SizedBox(width: BistreSpacing.s8),
                          Expanded(
                            child: InkText(
                              tr(L10nKey.settingsAppearanceMoreOptions),
                              role: InkTextRole.labelStrong,
                              color: theme.inkSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (subTab == AppearanceSubTab.profile) ...[
                  BistreSettingsSection(
                    title: tr(L10nKey.settingsProfileSection),
                    children: [
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final nameField = QuillInput(
                            controller: _nameCtrl,
                            focusNode: _nameFocus,
                            placeholder: tr(L10nKey.settingsProfileName),
                            semanticsLabel: tr(L10nKey.settingsProfileName),
                            maxLines: 1,
                            compact: true,
                            onSubmitted: _commitName,
                          );
                          final stackField =
                              (constraints.maxWidth / textScaleOf(context)) <
                              BistreBreakpoints.compactPane;
                          return BistreSettingRow(
                            anchorKey: 'appearance.profile_name',
                            label: tr(L10nKey.settingsProfileName),
                            description: tr(L10nKey.settingsProfileNameHint),
                            trailing: stackField
                                ? null
                                : SizedBox(
                                    width: textScaledWidth(context, 220),
                                    child: nameField,
                                  ),
                            bottom: stackField ? nameField : null,
                          );
                        },
                      ),
                      BistreSettingRow(
                        anchorKey: 'appearance.profile_avatar',
                        label: tr(L10nKey.settingsProfileAvatar),
                        description: ctrl.profileAvatarPath.isNotEmpty
                            ? ctrl.profileAvatarPath
                            : null,
                        trailing: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            UserAvatarThumb(
                              path: ctrl.profileAvatarPath,
                              size: 34,
                            ),
                            EngravedButton(
                              label: tr(L10nKey.settingsProfileAvatarChoose),
                              compact: true,
                              onPressed: () => unawaited(_pickProfileAvatar()),
                            ),
                            if (ctrl.profileAvatarPath.isNotEmpty)
                              EngravedButton(
                                label: tr(L10nKey.settingsProfileAvatarClear),
                                compact: true,
                                onPressed: () =>
                                    unawaited(ctrl.setProfileAvatarPath('')),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: BistreSpacing.s16),
                  LanguageSettingsView(controller: ctrl, embedded: true),
                ],
                if (subTab == AppearanceSubTab.shortcuts)
                  ShortcutsSettingsView(controller: ctrl, embedded: true),
              ],
            ),
          ),
          if (subTab == AppearanceSubTab.typography)
            SliverPadding(
              padding: EdgeInsetsDirectional.only(
                start: pad.start,
                end: pad.end,
                bottom: pad.bottom,
              ),
              sliver: SliverDisclosureReveal(
                open: _moreDisplayOpen,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                sliver: buildAppearancePreferencesExtraSliver(context, ctrl),
              ),
            ),
        ],
      ),
    );
    return SettingsScrollAnchorHost(controller: _scrollCtrl, child: body);
  }

  /// A slider setting row showing its formatted value and optional Reset button.
  Widget _sliderSettingRow({
    required BistreThemeData theme,
    required BistreLocalizationController l10n,
    required String label,
    required String valueText,
    required double value,
    required double min,
    required double max,
    required double step,
    required VoidCallback? onReset,
    required ValueChanged<double> onChanged,
    String? anchorKey,
  }) => BistreSettingRow(
    anchorKey: anchorKey,
    label: label,
    trailing: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkText(
          valueText,
          role: InkTextRole.captionMeta,
          color: theme.inkSecondary,
        ),
        if (onReset != null) ...[
          const SizedBox(width: 8),
          EngravedButton(
            label: l10n.t(L10nKey.settingsAppearanceFontReset),
            compact: true,
            onPressed: onReset,
          ),
        ],
      ],
    ),
    bottom: BistreSlider(
      value: value,
      min: min,
      max: max,
      step: step,
      semanticsLabel: label,
      onChanged: onChanged,
    ),
  );

  static List<BistreDropdownOption<String>> _iconOptions(
    BistreLocalizationController l10n,
    List<(String, L10nKey, BistreUiIcon)> items,
  ) => [
    for (final (v, k, icon) in items)
      BistreDropdownOption(
        value: v,
        label: l10n.t(k),
        leading: BistreIcon(icon, size: 13),
      ),
  ];

  Widget _buildFontRow(FolioController ctrl, {required bool isMono}) =>
      AppearanceFontPickerRow(
        controller: ctrl,
        isMono: isMono,
        open: isMono ? _monoPickerOpen : _prosePickerOpen,
        filterCtrl: isMono ? _monoFilterCtrl : _proseFilterCtrl,
        filterFocus: isMono ? _monoFilterFocus : _proseFilterFocus,
        filter: isMono ? _monoFilter : _proseFilter,
        onToggleOpen: () => setState(() {
          if (isMono) {
            _monoPickerOpen = !_monoPickerOpen;
          } else {
            _prosePickerOpen = !_prosePickerOpen;
          }
        }),
        onFilterChanged: (q) => setState(() {
          final clean = q.trim().toLowerCase();
          if (isMono) {
            _monoFilter = clean;
          } else {
            _proseFilter = clean;
          }
        }),
        onBrowse: () => unawaited(_browseLocalFont(isMono: isMono)),
      );

  static String _accentLabel(BistreLocalizationController l10n, String id) =>
      switch (id) {
        'brass' => l10n.t(L10nKey.settingsAppearanceAccentBrass),
        'pine' => l10n.t(L10nKey.settingsAppearanceAccentPine),
        'cobalt' => l10n.t(L10nKey.settingsAppearanceAccentCobalt),
        'plum' => l10n.t(L10nKey.settingsAppearanceAccentPlum),
        _ => l10n.t(L10nKey.settingsAppearanceAccentWax),
      };
}
