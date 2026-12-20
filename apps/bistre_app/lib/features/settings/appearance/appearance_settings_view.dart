import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/press_feedback.dart';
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
import '../shell/settings_helpers.dart'
    show disposeNotifiers, scrollToPendingSettingsSection;
import '../shell/settings_rows.dart';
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

class _AppearanceSettingsViewState extends State<AppearanceSettingsView> {
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey _shortcutsKey = GlobalKey();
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
  String _proseFilter = '';
  String _monoFilter = '';
  String _syncedName = '';
  int _syncedFontSize = 15;
  String _syncedHex = '';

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
    _maybeScrollToPendingSection();
  }

  @override
  void didUpdateWidget(covariant AppearanceSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _syncFieldsFromSettings(force: true);
    }
    _maybeScrollToPendingSection();
  }

  @override
  void deactivate() {
    _commitName();
    _commitTypedFontSize();
    if (_hexCtrl.text.trim().toUpperCase() != _syncedHex) _applyCustomHex();
    super.deactivate();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _syncFieldsFromSettings();
    _maybeScrollToPendingSection();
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

  void _maybeScrollToPendingSection() => scrollToPendingSettingsSection(
    contextOf: () => context,
    isMounted: () => mounted,
    pendingKey: () => widget.controller.pendingSettingsSectionKey,
    expectedKey: 'shortcuts',
    targetKey: _shortcutsKey,
    scrollController: () => _scrollCtrl,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    clearPending: widget.controller.clearPendingSettingsSectionKey,
  );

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

  void _applyCustomHex() {
    final parsed = BistreAccentOption.tryParseHex(_hexCtrl.text);
    if (parsed == null) return;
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final s = ctrl.settings;
    final lineHeightVal = (s.lineHeightBps.clamp(13000, 20000)) / 10000.0;
    final pad = settingsPagePadding(context, top: 18, bottom: 36);

    return ScrollEdgeFade(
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
            ),
            sliver: SliverList.list(
              children: [
                // Live Typography & Theme Preview Card (above the fold on 200% phones).
                const AppearancePreviewCard(),
                const SizedBox(height: BistreSpacing.s16),

                // Section 1: Typography & Local Custom Fonts (directly under Live Preview).
                BistreSettingsSection(
                  title: l10n.t(L10nKey.settingsAppearanceTypographySection),
                  children: [
                    _buildFontRow(theme, l10n, ctrl, isMono: false),
                    _buildFontRow(theme, l10n, ctrl, isMono: true),
                    BistreSettingRow(
                      label: l10n.t(L10nKey.settingsAppearanceFontSize),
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
                              maxLines: 1,
                              submitOnEnter: false,
                              onSubmitted: _commitTypedFontSize,
                            ),
                          ),
                          if (s.fontSizePx != 15)
                            EngravedButton(
                              label: l10n.t(
                                L10nKey.settingsAppearanceFontReset,
                              ),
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
                        semanticsLabel: l10n.t(
                          L10nKey.settingsAppearanceFontSize,
                        ),
                        onChanged: (v) => _commitFontSizePx(v.round()),
                      ),
                    ),
                    _sliderSettingRow(
                      theme: theme,
                      l10n: l10n,
                      label: l10n.t(L10nKey.settingsAppearanceLineSpacing),
                      valueText: lineHeightVal.toStringAsFixed(2),
                      value: lineHeightVal,
                      min: 1.30,
                      max: 2.00,
                      step: 0.05,
                      onReset: s.lineHeightBps == 16000
                          ? null
                          : () => unawaited(
                              ctrl.updateSettings(
                                s.copyWith(lineHeightBps: 16000),
                                quiet: true,
                              ),
                            ),
                      onChanged: (v) => unawaited(
                        ctrl.updateSettings(
                          s.copyWith(lineHeightBps: (v * 10000).round()),
                          quiet: true,
                        ),
                      ),
                    ),
                    _sliderSettingRow(
                      theme: theme,
                      l10n: l10n,
                      label: l10n.t(
                        L10nKey.settingsAppearanceReadingWidthLabel,
                      ),
                      valueText: l10n.t(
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
                          s.readingWidthPx == BistreSpacing.readingWidthDefault
                          ? null
                          : () => unawaited(
                              ctrl.updateSettings(
                                s.copyWith(
                                  readingWidthPx: BistreSpacing
                                      .readingWidthDefault
                                      .toInt(),
                                ),
                                quiet: true,
                              ),
                            ),
                      onChanged: (v) => unawaited(
                        ctrl.updateSettings(
                          s.copyWith(readingWidthPx: v.round()),
                          quiet: true,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: BistreSpacing.s16),
                BistreSettingsSection(
                  title: l10n.t(L10nKey.settingsProfileSection),
                  children: [
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final nameField = QuillInput(
                          controller: _nameCtrl,
                          focusNode: _nameFocus,
                          placeholder: l10n.t(L10nKey.settingsProfileName),
                          maxLines: 1,
                          compact: true,
                          onSubmitted: _commitName,
                        );
                        final stackField =
                            (constraints.maxWidth / textScaleOf(context)) <
                            BistreBreakpoints.compactPane;
                        return BistreSettingRow(
                          label: l10n.t(L10nKey.settingsProfileName),
                          description: l10n.t(L10nKey.settingsProfileNameHint),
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
                      label: l10n.t(L10nKey.settingsProfileAvatar),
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
                            label: l10n.t(L10nKey.settingsProfileAvatarChoose),
                            compact: true,
                            onPressed: () => unawaited(_pickProfileAvatar()),
                          ),
                          if (ctrl.profileAvatarPath.isNotEmpty)
                            EngravedButton(
                              label: l10n.t(L10nKey.settingsProfileAvatarClear),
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
                const SizedBox(height: BistreSpacing.s24),

                // Section 2: Theme, Accent & Chat Layout
                BistreSettingsSection(
                  title: l10n.t(L10nKey.settingsAppearanceThemeSection),
                  children: [
                    SettingsDropdownRow<String>(
                      dropdownKey: const ValueKey<String>(
                        'appearance_theme_dropdown',
                      ),
                      label: l10n.t(L10nKey.settingsAppearanceTheme),
                      selected: s.theme == 'system'
                          ? 'system'
                          : (ctrl.isDark ? 'night' : 'day'),
                      onSelected: (v) => unawaited(
                        ctrl.updateSettings(s.copyWith(theme: v), quiet: true),
                      ),
                      options: <BistreDropdownOption<String>>[
                        for (final (v, k, icon) in const [
                          (
                            'system',
                            L10nKey.shellThemeSystem,
                            BistreUiIcon.systemTheme,
                          ),
                          ('day', L10nKey.shellThemeDay, BistreUiIcon.sun),
                          ('night', L10nKey.shellThemeNight, BistreUiIcon.moon),
                        ])
                          BistreDropdownOption<String>(
                            value: v,
                            label: l10n.t(k),
                            leading: BistreIcon(icon, size: 13),
                          ),
                      ],
                    ),
                    BistreSettingRow(
                      label: l10n.t(L10nKey.settingsAppearanceThemePresets),
                      bottom: ThemePresetChoices(
                        activePresetId: BistreThemePreset.activePresetId(
                          s.theme,
                          isDark: ctrl.isDark,
                        ),
                        l10n: l10n,
                        onSelectPreset: (presetId) => unawaited(
                          ctrl.updateSettings(
                            s.copyWith(theme: presetId, accentPreset: 'preset'),
                            quiet: true,
                          ),
                        ),
                      ),
                    ),
                    BistreSettingRow(
                      label: l10n.t(L10nKey.settingsAppearanceAccent),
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
                                  onTap: () => unawaited(
                                    ctrl.updateSettings(
                                      s.copyWith(accentPreset: opt.id),
                                      quiet: true,
                                    ),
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
                                semanticsLabel: l10n.t(
                                  L10nKey.settingsAppearancePickColor,
                                ),
                                contrastAgainst: theme.bgCanvas,
                                reduceMotionOverride: ctrl.reduceMotionOverride,
                                onChanged: (hex) {
                                  if (!_hexFocus.hasFocus &&
                                      !isImeComposing(_hexCtrl.value)) {
                                    _hexCtrl.text = hex;
                                  }
                                  unawaited(
                                    ctrl.updateSettings(
                                      s.copyWith(
                                        accentPreset: 'custom',
                                        customAccentHex: hex,
                                      ),
                                      quiet: true,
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
                                  placeholder: l10n.t(
                                    L10nKey.placeholderHexColor,
                                  ),
                                  maxLines: 1,
                                  submitOnEnter: false,
                                  onChanged: (_) => setState(() {}),
                                  onSubmitted: _applyCustomHex,
                                ),
                              ),
                              EngravedButton(
                                label: l10n.t(
                                  L10nKey.settingsBudgetApplyAmount,
                                ),
                                compact: true,
                                onPressed: _applyCustomHex,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    AppearanceThemeCustomizer(controller: ctrl),
                    SettingsDropdownRow<String>(
                      dropdownKey: const ValueKey<String>(
                        'appearance_layout_dropdown',
                      ),
                      label: l10n.t(L10nKey.settingsAppearanceLayout),
                      selected: s.layoutMode,
                      onSelected: (v) => unawaited(
                        ctrl.updateSettings(
                          s.copyWith(layoutMode: v),
                          quiet: true,
                        ),
                      ),
                      options: <BistreDropdownOption<String>>[
                        for (final (v, k, icon) in const [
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
                        ])
                          BistreDropdownOption<String>(
                            value: v,
                            label: l10n.t(k),
                            leading: BistreIcon(icon, size: 13),
                          ),
                      ],
                    ),
                    SettingsDropdownRow<String>(
                      dropdownKey: const ValueKey<String>(
                        'appearance_code_wrap_dropdown',
                      ),
                      label: l10n.t(L10nKey.settingsAppearanceCodeWrap),
                      description: l10n.t(
                        L10nKey.settingsAppearanceCodeWrapHint,
                      ),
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
                      label: l10n.t(L10nKey.settingsAppearanceShowTokens),
                      value: s.showTokenMetrics,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onChanged: (v) => unawaited(
                        ctrl.updateSettings(
                          s.copyWith(showTokenMetrics: v),
                          quiet: true,
                        ),
                      ),
                    ),
                    SettingsDropdownRow<bool>(
                      dropdownKey: const ValueKey<String>(
                        'appearance_motion_dropdown',
                      ),
                      label: l10n.t(L10nKey.settingsAppearanceMotion),
                      selected: s.reduceMotionOverride,
                      onSelected: (v) => unawaited(
                        ctrl.updateSettings(
                          s.copyWith(reduceMotionOverride: v),
                          quiet: true,
                        ),
                      ),
                      options: settingsDropdownOptions<bool>(
                        l10n,
                        const <(bool, L10nKey)>[
                          (false, L10nKey.settingsAppearanceMotionSmooth),
                          (true, L10nKey.settingsAppearanceMotionReduced),
                        ],
                      ),
                    ),
                    SettingsToggleRow(
                      label: l10n.t(L10nKey.settingsAppearanceEnterSends),
                      description: s.sendOnEnter
                          ? null
                          : l10n.t(L10nKey.settingsAppearanceEnterSendsOff),
                      value: s.sendOnEnter,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onChanged: (v) => unawaited(
                        ctrl.updateSettings(
                          s.copyWith(sendOnEnter: v),
                          quiet: true,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: BistreSpacing.s16),
                PressableArea(
                  label: l10n.t(L10nKey.settingsAppearanceMoreOptions),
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
                            l10n.t(L10nKey.settingsAppearanceMoreOptions),
                            role: InkTextRole.labelStrong,
                            color: theme.inkSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          SliverPadding(
            padding: EdgeInsetsDirectional.only(start: pad.start, end: pad.end),
            sliver: SliverDisclosureReveal(
              open: _moreDisplayOpen,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              sliver: buildAppearancePreferencesExtraSliver(context, ctrl),
            ),
          ),
          SliverPadding(
            padding: EdgeInsetsDirectional.fromSTEB(
              pad.start,
              BistreSpacing.s24,
              pad.end,
              pad.bottom,
            ),
            sliver: SliverToBoxAdapter(
              child: ShortcutsSettingsView(
                key: _shortcutsKey,
                controller: ctrl,
                embedded: true,
              ),
            ),
          ),
        ],
      ),
    );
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
  }) => BistreSettingRow(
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

  Widget _buildFontRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required bool isMono,
  }) {
    final s = ctrl.settings;
    final label = l10n.t(
      isMono
          ? L10nKey.settingsAppearanceMonoFont
          : L10nKey.settingsAppearanceProseFont,
    );
    final selectedFamily = isMono ? s.monoFontFamily : s.proseFontFamily;
    final defaultFamily = isMono
        ? BistreTypography.fontMono
        : BistreTypography.fontProse;
    final open = isMono ? _monoPickerOpen : _prosePickerOpen;
    return BistreSettingRow(
      label: label,
      // The picker names the font in use (state on the control); its list holds
      // the bundled default, installed fonts, and Choose file.
      trailing: EngravedButton(
        label: selectedFamily.isNotEmpty ? selectedFamily : defaultFamily,
        semanticsLabel: label,
        compact: true,
        trailing: BistreIcon(
          open ? BistreUiIcon.chevronUp : BistreUiIcon.chevronDown,
          size: 12,
          color: theme.inkSecondary,
        ),
        onPressed: () => setState(() {
          if (isMono) {
            _monoPickerOpen = !_monoPickerOpen;
          } else {
            _prosePickerOpen = !_prosePickerOpen;
          }
        }),
      ),
      bottom: open
          ? AppearanceFontPickerList(
              fonts: isMono
                  ? ctrl.systemFonts
                        .where((f) => f.isMonospaceHint)
                        .toList(growable: false)
                  : ctrl.systemFonts,
              filterCtrl: isMono ? _monoFilterCtrl : _proseFilterCtrl,
              filterFocus: isMono ? _monoFilterFocus : _proseFilterFocus,
              filter: isMono ? _monoFilter : _proseFilter,
              selectedFamily: selectedFamily,
              onFilterChanged: (q) => setState(() {
                final clean = q.trim().toLowerCase();
                if (isMono) {
                  _monoFilter = clean;
                } else {
                  _proseFilter = clean;
                }
              }),
              onReset: () => unawaited(
                isMono ? ctrl.resetMonoFont() : ctrl.resetProseFont(),
              ),
              onBrowse: () => unawaited(_browseLocalFont(isMono: isMono)),
              onPickFont: (f) => unawaited(
                isMono
                    ? ctrl.applyLocalMonoFont(
                        familyLabel: f.familyName,
                        filePath: f.filePath,
                      )
                    : ctrl.applyLocalProseFont(
                        familyLabel: f.familyName,
                        filePath: f.filePath,
                      ),
              ),
            )
          : null,
    );
  }

  static String _accentLabel(BistreLocalizationController l10n, String id) =>
      switch (id) {
        'brass' => l10n.t(L10nKey.settingsAppearanceAccentBrass),
        'pine' => l10n.t(L10nKey.settingsAppearanceAccentPine),
        'cobalt' => l10n.t(L10nKey.settingsAppearanceAccentCobalt),
        'plum' => l10n.t(L10nKey.settingsAppearanceAccentPlum),
        _ => l10n.t(L10nKey.settingsAppearanceAccentWax),
      };
}
