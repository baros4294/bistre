import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_color_picker.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/schema_settings_sheet.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_helpers.dart'
    show SettingsControllerListenerMixin, SettingsHubMixin, SettingsTextFields;
import '../shared/settings_rows.dart';
import 'appearance_font_picker_row.dart';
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
  // Indices: 0=hex, 1=proseFilter, 2=monoFilter.
  final SettingsTextFields _fields = SettingsTextFields(3);

  bool _prosePickerOpen = false, _monoPickerOpen = false, _hexInvalid = false;
  String _proseFilter = '', _monoFilter = '', _syncedHex = '';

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
    _fields.focus[0].addListener(() {
      if (!_fields.focus[0].hasFocus) _applyCustomHex();
    });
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
    final s = widget.controller.settings, hexCtrl = _fields.ctrls[0];
    final hex = s.customAccentHex.isNotEmpty ? s.customAccentHex : '#57351C';
    if (!force &&
        (hex == _syncedHex ||
            _fields.focus[0].hasFocus ||
            isImeComposing(hexCtrl.value))) {
      return;
    }
    hexCtrl.text = _syncedHex = hex;
  }

  Future<void> _browseLocalFont({required bool isMono}) async {
    final l10n = BistreLocalizations.of(context);
    final chosen = await BistreHostBridge.pickLocalFile(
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
    final hexCtrl = _fields.ctrls[0];
    if (BistreAccentOption.tryParseHex(hexCtrl.text) == null) {
      if (reportError && mounted && !_hexInvalid) {
        setState(() => _hexInvalid = true);
      }
      return;
    }
    if (_hexInvalid && mounted) setState(() => _hexInvalid = false);
    final normalized =
        '#${hexCtrl.text.trim().replaceFirst('#', '').toUpperCase()}';
    hexCtrl.text = _syncedHex = normalized;
    _mutateSetting(
      EngineSettingMutation.textValue('custom_accent_hex', normalized),
    );
  }

  void _mutateSetting(EngineSettingMutation mutation) =>
      unawaited(widget.controller.applySettingMutation(mutation, quiet: true));

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final subpage = activeSubpage == true;
    final pageChildren = subpage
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
        : _buildAppearanceRoot(context, theme, l10n, ctrl);
    return buildHubScrollView(
      context,
      top: textScaleOf(context) >= 1.5 ? 10 : 18,
      bottom: (36.0 * textScaleOf(context)).clamp(48.0, 64.0),
      children: [
        RepaintBoundary(
          child: FolioFadeSlide(
            key: ValueKey<bool>(subpage),
            beginOffset: hubTransitionOffset,
            fade: true,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            child: bistreColumn(
              pageChildren,
              spacing: isPhoneWidth(context) || textScaleOf(context) >= 1.5
                  ? 14.0
                  : 20.0,
              max: true,
            ),
          ),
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
    final compact = textScaleOf(context) >= 1.5;
    final dropdownWidth = (176.0 * textScaleOf(context)).clamp(176.0, 260.0);
    final themeSection = BistreSettingsSection(
      title: tr(L10nKey.settingsAppearanceThemeSection),
      children: [
        SchemaSettingsSheet(
          controller: ctrl,
          sectionIds: const ['appearance.theme'],
          excludeRowIds: const {'accent_preset', 'custom_accent_hex'},
          wrapInSection: false,
          dropdownWidth: dropdownWidth,
        ),
        BistreSettingAnchor(
          anchorKey: 'appearance.custom_accent_hex',
          borderRadius: BistreRadius.control,
          child: BistreSettingRow(
            anchorKey: 'appearance.accent',
            label: tr(L10nKey.settingsAppearanceAccent),
            trailing: SizedBox(
              width: dropdownWidth,
              child: BistreDropdown<String>(
                key: const ValueKey('appearance_accent_dropdown'),
                semanticsLabel: tr(L10nKey.settingsAppearanceAccent),
                expand: true,
                searchable: true,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                selected: s.accentPreset == 'custom'
                    ? 'custom'
                    : BistreAccentOption.presets.any(
                        (o) => o.id == s.accentPreset,
                      )
                    ? s.accentPreset
                    : BistreAccentOption.presets.first.id,
                onSelected: (id) {
                  _mutateSetting(
                    EngineSettingMutation.textValue('accent_preset', id),
                  );
                  if (id == 'custom') restoreFocusNextFrame(_fields.focus[0]);
                },
                options: [
                  for (final opt in BistreAccentOption.presets)
                    BistreDropdownOption<String>(
                      value: opt.id,
                      label: appearanceAccentLabel(l10n, opt.id),
                      leading: bistreDot(
                        theme.isDark ? opt.nightPrimary : opt.dayPrimary,
                        12,
                      ),
                      searchTerms: <String>[opt.id],
                    ),
                  BistreDropdownOption<String>(
                    value: 'custom',
                    label: tr(L10nKey.settingsAppearanceCustomAccentHex),
                    leading: bistreDot(
                      BistreAccentOption.tryParseHex(_fields.ctrls[0].text) ??
                          theme.accentWax,
                      12,
                    ),
                    searchTerms: const <String>['custom'],
                  ),
                ],
              ),
            ),
            bottomSpacing: s.accentPreset == 'custom'
                ? (compact ? BistreSpacing.s8 : BistreSpacing.s12)
                : 0,
            bottom: DisclosureReveal(
              open: s.accentPreset == 'custom',
              reduceMotionOverride: ctrl.reduceMotionOverride,
              child: bistreColumn([
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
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
                        ctrl.previewCustomAccentHex(hex);
                      },
                      onChangeEnd: (hex) {
                        _clearHexInvalid();
                        _syncedHex = hex;
                        if (!_fields.focus[0].hasFocus &&
                            !isImeComposing(_fields.ctrls[0].value)) {
                          _fields.ctrls[0].text = hex;
                        }
                        _mutateSetting(
                          EngineSettingMutation.textValue(
                            'custom_accent_hex',
                            hex,
                          ),
                        );
                      },
                    ),
                    QuillInput(
                      key: const ValueKey('appearance_custom_accent_input'),
                      controller: _fields.ctrls[0],
                      focusNode: _fields.focus[0],
                      placeholder: tr(L10nKey.placeholderHexColor),
                      semanticsLabel: tr(
                        L10nKey.settingsAppearanceCustomAccentHex,
                      ),
                      errorText: _hexInvalid
                          ? tr(L10nKey.settingsAppearanceInvalidHexColor)
                          : null,
                      showInlineError: false,
                      maxLines: 1,
                      inset: true,
                      submitOnEnter: false,
                      textDirection: TextDirection.ltr,
                      onChanged: (_) => _clearHexInvalid(),
                      onSubmitted: _applyCustomHex,
                    ).constrain(maxWidth: textScaledWidth(context, 148)),
                    EngravedButton(
                      key: const ValueKey('appearance_custom_accent_apply'),
                      label: tr(L10nKey.settingsBudgetApplyAmount),
                      compact: true,
                      onPressed: _applyCustomHex,
                    ),
                    Builder(
                      builder: (_) {
                        final activeAccent =
                            BistreAccentOption.tryParseHex(
                              _fields.ctrls[0].text,
                            ) ??
                            theme.accentWax;
                        return BistreColorContrastLedger(
                          key: const ValueKey(
                            'appearance_custom_accent_contrast',
                          ),
                          ratio: BistreAccentOption.contrastRatio(
                            activeAccent,
                            theme.bgCanvas,
                          ),
                          apcaLc: BistreAccentOption.apcaAbsLc(
                            activeAccent,
                            theme.bgCanvas,
                          ),
                          compact: true,
                        );
                      },
                    ),
                  ],
                ),
                if (_hexInvalid)
                  QuillInlineError(
                    message: tr(L10nKey.settingsAppearanceInvalidHexColor),
                  ),
              ], spacing: 4),
            ),
          ),
        ),
        SettingsDrilldownRow(
          key: const ValueKey<String>('appearance_customize_surfaces_toggle'),
          anchorKey: 'appearance.custom_surfaces',
          label: tr(L10nKey.settingsAppearanceCustomizeSurfaces),
          onTap: () => openSubpage(true),
        ),
      ],
    );
    final typographySection = BistreSettingsSection(
      title: tr(L10nKey.settingsAppearanceTypographySection),
      children: [
        _buildFontRow(ctrl, isMono: false),
        _buildFontRow(ctrl, isMono: true),
        SchemaSettingsSheet(
          controller: ctrl,
          sectionIds: const ['appearance.typography'],
          wrapInSection: false,
        ),
      ],
    );
    final layoutSection = SchemaSettingsSheet(
      controller: ctrl,
      sectionIds: const ['appearance.layout'],
      suppressDescriptionRowIds: const {'code_wrap_mode'},
      dropdownWidth: dropdownWidth,
    );
    final colGap = isPhoneWidth(context) || compact ? 14.0 : 20.0;
    return [
      AppearancePreviewCard(
        themeId: s.theme,
        reduceMotionOverride: ctrl.reduceMotionOverride,
      ),
      SettingsTwoColumnBand(
        start: bistreColumn([themeSection, layoutSection], spacing: colGap),
        end: typographySection,
      ),
    ];
  }

  Widget _buildFontRow(FolioController ctrl, {required bool isMono}) =>
      AppearanceFontPickerRow(
        controller: ctrl,
        isMono: isMono,
        open: isMono ? _monoPickerOpen : _prosePickerOpen,
        filterCtrl: _fields.ctrls[isMono ? 2 : 1],
        filterFocus: _fields.focus[isMono ? 2 : 1],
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
