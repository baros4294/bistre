import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart'
    show SettingsControllerListenerMixin, SettingsHubMixin, SettingsTextFields;
import '../shell/settings_rows.dart';
import 'appearance_font_picker_row.dart';
import 'appearance_preferences_extra.dart';
import 'appearance_settings_rows.dart';
import 'appearance_theme_customizer.dart';

/// Appearance Studio: Theme, Typography, Chat layout (including Chat density),
/// and an opt-in Custom surface colors drill-down subpage.
class AppearanceSettingsView extends StatefulWidget {
  const AppearanceSettingsView({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<AppearanceSettingsView> createState() => _AppearanceSettingsViewState();
}

class _AppearanceSettingsViewState extends State<AppearanceSettingsView>
    with
        SettingsControllerListenerMixin<AppearanceSettingsView>,
        SettingsHubMixin<AppearanceSettingsView, bool> {
  // Indices: 0=hex, 1=fontSize, 2=proseFilter, 3=monoFilter.
  final SettingsTextFields _fields = SettingsTextFields(4);

  bool _prosePickerOpen = false, _monoPickerOpen = false, _hexInvalid = false;
  String _proseFilter = '', _monoFilter = '', _syncedHex = '';
  int _syncedFontSize = 15;

  @override
  FolioController get hubController => widget.controller;
  @override
  SettingsTab get hubTab => SettingsTab.appearance;
  @override
  void onListenedControllerChanged() {
    if (!mounted) return;
    _syncFieldsFromSettings();
    syncHubTarget();
  }

  @override
  void Function(bool Function()? handler)? get backHandlerRegistrar =>
      widget.onRegisterBackHandler;

  @override
  bool? resolveHubPage(String? sec, String? anc) {
    if (sec == 'custom_surfaces' || anc == 'appearance.prefs.syntax_theme') {
      return true;
    }
    if (sec != null || (anc != null && anc.isNotEmpty)) closeSubpage();
    return null;
  }

  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.ensureSystemFontsLoaded());
    _syncFieldsFromSettings(force: true);
    for (final (f, cb) in [
      (_fields.focus[1], _commitTypedFontSize),
      (_fields.focus[0], _applyCustomHex),
    ]) {
      f.addListener(() => f.hasFocus ? null : cb());
    }
    syncHubTarget(fromInit: true);
  }

  @override
  void didUpdateWidget(covariant AppearanceSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _syncFieldsFromSettings(force: true);
    }
    syncHubTarget();
  }

  @override
  void deactivate() {
    _commitTypedFontSize();
    if (_fields.ctrls[0].text.trim().toUpperCase() != _syncedHex) {
      _applyCustomHex(reportError: false);
    }
    super.deactivate();
  }

  @override
  void dispose() {
    disposeHub();
    _fields.dispose();
    super.dispose();
  }

  void _clearHexInvalid() =>
      _hexInvalid ? setState(() => _hexInvalid = false) : null;

  void _syncFieldsFromSettings({bool force = false}) {
    final s = widget.controller.settings;
    final hex = s.customAccentHex.isNotEmpty ? s.customAccentHex : '#A83625';
    String sync(int i, String v, String prev) {
      if (!force &&
          (v == prev ||
              _fields.focus[i].hasFocus ||
              isImeComposing(_fields.ctrls[i].value))) {
        return prev;
      }
      _fields.ctrls[i].text = v;
      return v;
    }

    _syncedFontSize = int.parse(sync(1, '${s.fontSizePx}', '$_syncedFontSize'));
    _syncedHex = sync(0, hex, _syncedHex);
  }

  void _commitTypedFontSize() {
    final parsed = int.tryParse(_fields.ctrls[1].text.trim());
    if (parsed == null) {
      _fields.ctrls[1].text = widget.controller.settings.fontSizePx.toString();
      return;
    }
    _commitFontSizePx(parsed);
  }

  Future<void> _browseLocalFont({required bool isMono}) async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreDesktopHost.pickLocalFile(
      title: l10n.t(L10nKey.settingsAppearanceFontBrowse),
      filterLabel: l10n.t(L10nKey.settingsAppearanceFileFilterFonts),
      filterSpec: '*.ttf;*.otf',
    );
    if (chosen == null || chosen.isEmpty) return;
    final cleanLabel = chosen
        .split(Platform.pathSeparator)
        .last
        .replaceAll(RegExp(r'\.(ttf|otf)$', caseSensitive: false), '');
    final apply = isMono
        ? widget.controller.applyLocalMonoFont
        : widget.controller.applyLocalProseFont;
    await apply(familyLabel: cleanLabel, filePath: chosen);
  }

  void _applyCustomHex({bool reportError = true}) {
    final parsed = BistreAccentOption.tryParseHex(_fields.ctrls[0].text);
    if (parsed == null) {
      if (reportError && mounted && !_hexInvalid) {
        setState(() => _hexInvalid = true);
      }
      return;
    }
    if (_hexInvalid && mounted) setState(() => _hexInvalid = false);
    final normalized =
        '#${_fields.ctrls[0].text.trim().replaceFirst('#', '').toUpperCase()}';
    _fields.ctrls[0].text = normalized;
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
    _fields.ctrls[1].text = clamped.toString();
    if (clamped == widget.controller.settings.fontSizePx) return;
    _syncedFontSize = clamped;
    unawaited(
      widget.controller.updateSettings(
        widget.controller.settings.copyWith(fontSizePx: clamped),
        quiet: true,
      ),
    );
  }

  void _patchSettings(EngineSettings next) =>
      unawaited(widget.controller.updateSettings(next, quiet: true));

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    return buildHubScrollView(
      context,
      top: 18,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: BistreSpacing.s16,
          children: activeSubpage == true
              ? [
                  SettingsSubpageHeader(
                    title: l10n.t(L10nKey.settingsAppearanceCustomizeSurfaces),
                    onBack: closeSubpage,
                    headingFocusNode: subpageHeadingFocus,
                  ),
                  AppearanceThemeCustomizer(controller: ctrl),
                  BistreSettingsSection(
                    children: [buildSyntaxThemeRow(context, ctrl)],
                  ),
                ]
              : _buildAppearanceRoot(context, theme, l10n, ctrl),
        ),
      ],
    );
  }

  List<Widget> _buildAppearanceRoot(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tr = l10n.t, s = ctrl.settings;
    final lineHeightVal = (s.lineHeightBps.clamp(13000, 20000)) / 10000.0;
    return [
      const AppearancePreviewCard(),
      BistreSettingsSection(
        title: tr(L10nKey.settingsAppearanceThemeSection),
        children: [
          settingsDropdownRow<String>(
            anchorKey: 'appearance.theme',
            dropdownKey: const ValueKey('appearance_theme_dropdown'),
            label: tr(L10nKey.settingsAppearanceTheme),
            selected: s.theme == 'system'
                ? 'system'
                : (ctrl.isDark ? 'night' : 'day'),
            onSelected: (v) => _patchSettings(s.copyWith(theme: v)),
            options: _iconOptions(l10n, const [
              ('system', L10nKey.shellThemeSystem, BistreUiIcon.systemTheme),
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
              onSelectPreset: (id) =>
                  _patchSettings(s.copyWith(theme: id, accentPreset: 'preset')),
            ),
          ),
          BistreSettingRow(
            anchorKey: 'appearance.accent',
            label: tr(L10nKey.settingsAppearanceAccent),
            bottom: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final opt in BistreAccentOption.presets)
                      AccentSwatchPill(
                        label: appearanceAccentLabel(l10n, opt.id),
                        swatch: theme.isDark
                            ? opt.nightPrimary
                            : opt.dayPrimary,
                        selected: s.accentPreset == opt.id,
                        onTap: () =>
                            _patchSettings(s.copyWith(accentPreset: opt.id)),
                      ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: _hexInvalid
                      ? WrapCrossAlignment.start
                      : WrapCrossAlignment.center,
                  children: [
                    BistreColorPickerButton(
                      key: const ValueKey('appearance_accent_picker_toggle'),
                      color:
                          BistreAccentOption.tryParseHex(
                            _fields.ctrls[0].text,
                          ) ??
                          theme.accentWax,
                      semanticsLabel: tr(L10nKey.settingsAppearancePickColor),
                      contrastAgainst: theme.bgCanvas,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onChanged: (hex) {
                        _clearHexInvalid();
                        if (!_fields.focus[0].hasFocus &&
                            !isImeComposing(_fields.ctrls[0].value)) {
                          _fields.ctrls[0].text = hex;
                        }
                        _patchSettings(
                          s.copyWith(
                            accentPreset: 'custom',
                            customAccentHex: hex,
                          ),
                        );
                      },
                    ),
                    QuillInput(
                      controller: _fields.ctrls[0],
                      focusNode: _fields.focus[0],
                      placeholder: tr(L10nKey.placeholderHexColor),
                      semanticsLabel: tr(
                        L10nKey.settingsAppearanceCustomAccentHex,
                      ),
                      errorText: _hexInvalid
                          ? tr(L10nKey.settingsAppearanceInvalidHexColor)
                          : null,
                      maxLines: 1,
                      submitOnEnter: false,
                      textDirection: TextDirection.ltr,
                      onChanged: (_) => _clearHexInvalid(),
                      onSubmitted: _applyCustomHex,
                    ).constrain(maxWidth: textScaledWidth(context, 148)),
                    EngravedButton(
                      label: tr(L10nKey.settingsBudgetApplyAmount),
                      compact: true,
                      onPressed: _applyCustomHex,
                    ),
                  ],
                ),
              ],
            ),
          ),
          SettingsDrilldownRow(
            key: const ValueKey<String>('appearance_customize_surfaces_toggle'),
            anchorKey: 'appearance.custom_surfaces',
            label: tr(L10nKey.settingsAppearanceCustomizeSurfaces),
            description: tr(L10nKey.settingsAppearanceCustomSurfacesHint),
            onTap: () => openSubpage(true),
          ),
        ],
      ),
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
                    controller: _fields.ctrls[1],
                    focusNode: _fields.focus[1],
                    placeholder: '',
                    semanticsLabel: tr(L10nKey.settingsAppearanceFontSize),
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
              semanticsLabel: tr(L10nKey.settingsAppearanceFontSize),
              onChanged: (v) => _commitFontSizePx(v.round()),
            ),
          ),
          appearanceSliderSettingRow(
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
                : () => _patchSettings(s.copyWith(lineHeightBps: 16000)),
            onChanged: (v) =>
                _patchSettings(s.copyWith(lineHeightBps: (v * 10000).round())),
          ),
          appearanceSliderSettingRow(
            theme: theme,
            l10n: l10n,
            anchorKey: 'appearance.reading_width',
            label: tr(L10nKey.settingsAppearanceReadingWidthLabel),
            valueText: tr(L10nKey.settingsAppearancePixels, {
              'px': s.readingWidthPx,
            }),
            value: s.readingWidthPx.toDouble().clamp(
              BistreSpacing.readingWidthMin,
              BistreSpacing.readingWidthMax,
            ),
            min: BistreSpacing.readingWidthMin,
            max: BistreSpacing.readingWidthMax,
            step: 20,
            onReset: s.readingWidthPx == BistreSpacing.readingWidthDefault
                ? null
                : () => _patchSettings(
                    s.copyWith(
                      readingWidthPx: BistreSpacing.readingWidthDefault.toInt(),
                    ),
                  ),
            onChanged: (v) =>
                _patchSettings(s.copyWith(readingWidthPx: v.round())),
          ),
        ],
      ),
      BistreSettingsSection(
        title: tr(L10nKey.settingsAppearanceLayoutSection),
        children: [
          settingsDropdownRow<String>(
            anchorKey: 'appearance.layout',
            dropdownKey: const ValueKey('appearance_layout_dropdown'),
            label: tr(L10nKey.settingsAppearanceLayout),
            selected: s.layoutMode,
            onSelected: (v) => _patchSettings(s.copyWith(layoutMode: v)),
            options: _iconOptions(l10n, const [
              ('open_folio', L10nKey.shellLayoutFolio, BistreUiIcon.document),
              ('bubbles', L10nKey.shellLayoutBubbles, BistreUiIcon.bubbles),
            ]),
          ),
          settingsDropdownRow<ChatDensity>(
            anchorKey: 'appearance.chat_density',
            dropdownKey: const ValueKey('appearance_chat_density_dropdown'),
            label: tr(L10nKey.settingsAppearanceChatDensity),
            selected: ctrl.uiPrefs.chatDensity,
            onSelected: (d) => unawaited(
              ctrl.saveUiPrefs(
                ctrl.uiPrefs.copyWith(chatDensity: d),
                quiet: true,
              ),
            ),
            options: settingsDropdownOptions(l10n, const [
              (ChatDensity.compact, L10nKey.settingsAppearanceDensityCompact),
              (ChatDensity.balanced, L10nKey.settingsAppearanceDensityBalanced),
              (ChatDensity.detailed, L10nKey.settingsAppearanceDensityDetailed),
            ]),
          ),
          settingsDropdownRow<String>(
            anchorKey: 'appearance.code_wrap',
            dropdownKey: const ValueKey('appearance_code_wrap_dropdown'),
            label: tr(L10nKey.settingsAppearanceCodeWrap),
            description: tr(L10nKey.settingsAppearanceCodeWrapHint),
            selected: s.codeWrapMode,
            onSelected: (v) => unawaited(ctrl.setCodeWrapMode(v)),
            options: settingsDropdownOptions(l10n, const [
              ('auto', L10nKey.settingsAppearanceCodeWrapAuto),
              ('on', L10nKey.settingsAppearanceCodeWrapOn),
              ('off', L10nKey.settingsAppearanceCodeWrapOff),
            ]),
          ),
          settingsToggleRow(
            anchorKey: 'appearance.show_tokens',
            label: tr(L10nKey.settingsAppearanceShowTokens),
            value: s.showTokenMetrics,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onChanged: (v) => _patchSettings(s.copyWith(showTokenMetrics: v)),
          ),
          settingsDropdownRow<bool>(
            anchorKey: 'appearance.motion',
            dropdownKey: const ValueKey('appearance_motion_dropdown'),
            label: tr(L10nKey.settingsAppearanceMotion),
            selected: s.reduceMotionOverride,
            onSelected: (v) =>
                _patchSettings(s.copyWith(reduceMotionOverride: v)),
            options: settingsDropdownOptions(l10n, const [
              (false, L10nKey.settingsAppearanceMotionSmooth),
              (true, L10nKey.settingsAppearanceMotionReduced),
            ]),
          ),
        ],
      ),
    ];
  }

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
        filterCtrl: _fields.ctrls[isMono ? 3 : 2],
        filterFocus: _fields.focus[isMono ? 3 : 2],
        filter: isMono ? _monoFilter : _proseFilter,
        onToggleOpen: () => setState(
          () => isMono
              ? _monoPickerOpen = !_monoPickerOpen
              : _prosePickerOpen = !_prosePickerOpen,
        ),
        onFilterChanged: (q) => setState(
          () => isMono
              ? _monoFilter = q.trim().toLowerCase()
              : _proseFilter = q.trim().toLowerCase(),
        ),
        onBrowse: () => unawaited(_browseLocalFont(isMono: isMono)),
      );
}
