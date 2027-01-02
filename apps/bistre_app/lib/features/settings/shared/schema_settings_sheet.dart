import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../appearance/appearance_settings_rows.dart'
    show appearanceThemeSwatchForId;
import 'schema_settings_controls.dart';
import 'settings_rows.dart';
import 'settings_search.dart' show SettingsPlatformEnv, settingsPlatformMatches;

/// Generic clickable Settings renderer driven directly by Rust's [EngineSettingsProjection].
class SchemaSettingsSheet extends StatefulWidget {
  const SchemaSettingsSheet({
    super.key,
    required this.controller,
    this.sectionIds,
    this.excludeRowIds = const <String>{},
    this.suppressDescriptionRowIds = const <String>{},
    this.customRowBuilders = const <String, WidgetBuilder>{},
    this.rowBottomBuilders = const <String, WidgetBuilder>{},
    this.sectionExtraChildren = const <String, List<Widget>>{},
    this.onAction,
    this.wrapInSection = true,
    this.platformEnv,
    this.dropdownWidth,
    this.formFieldDropdowns = false,
  });

  final FolioController controller;
  final List<String>? sectionIds;
  final Set<String> excludeRowIds, suppressDescriptionRowIds;
  final Map<String, WidgetBuilder> customRowBuilders, rowBottomBuilders;
  final Map<String, List<Widget>> sectionExtraChildren;
  final void Function(String actionId)? onAction;
  final bool wrapInSection, formFieldDropdowns;
  final SettingsPlatformEnv? platformEnv;
  final double? dropdownWidth;

  @override
  State<SchemaSettingsSheet> createState() => _SchemaSettingsSheetState();
}

class _SchemaSettingsSheetState extends State<SchemaSettingsSheet> {
  static const Map<String, String> _kDropdownKeys = {
    'locale': 'general_language_dropdown',
    'theme': 'appearance_theme_dropdown',
    'message_nav_visibility': 'prefs_message_nav_dropdown',
    'chat_density': 'appearance_chat_density_dropdown',
    'code_wrap_mode': 'appearance_code_wrap_dropdown',
    'reduce_motion_override': 'appearance_motion_dropdown',
    'trust_preset': 'safety_tool_access_dropdown',
    'unattended_policy': 'agent_unattended_policy_dropdown',
    'ota_channel': 'updates_ota_channel_dropdown',
  };
  static const Map<String, BistreUiIcon> _kIcons = {
    'system_theme': BistreUiIcon.systemTheme,
    'sun': BistreUiIcon.sun,
    'moon': BistreUiIcon.moon,
    'document': BistreUiIcon.document,
  };

  @override
  void initState() {
    super.initState();
    _ensureProjection();
  }

  @override
  void didUpdateWidget(covariant SchemaSettingsSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _ensureProjection();
    }
  }

  void _ensureProjection() {
    if (widget
        .controller
        .settingsController
        .settingsProjection
        .sections
        .isEmpty) {
      unawaited(
        widget.controller.settingsController.refreshSettingsProjection(),
      );
    }
  }

  void _mutate(EngineSettingMutation m, {bool quiet = true}) =>
      unawaited(widget.controller.applySettingMutation(m, quiet: quiet));

  String _tr(BistreLocalizationController l10n, String key) =>
      switch (L10nKey.tryFromKey(key)) {
        final k? => l10n.t(k),
        null => key,
      };

  String _choiceLabel(
    BistreLocalizationController l10n,
    EngineSettingChoice c,
  ) => c.literalLabel ?? _tr(l10n, c.labelKey);

  Widget _buildRow(
    BuildContext context,
    BistreLocalizationController l10n,
    EngineSettingRowSpec row,
  ) {
    if (widget.customRowBuilders[row.id] case final custom?) {
      return custom(context);
    }
    final label = _tr(l10n, row.labelKey);
    final desc =
        row.descriptionKey == null ||
            widget.suppressDescriptionRowIds.contains(row.id)
        ? null
        : _tr(l10n, row.descriptionKey!);
    final bottom = widget.rowBottomBuilders[row.id]?.call(context);
    final rowKey = ValueKey<String>('setting_row_${row.id}');
    final ctrl = widget.controller;
    return switch (row.control) {
      final EngineToggleControlSpec c => settingsToggleRow(
        key: rowKey,
        anchorKey: row.anchorKey,
        label: label,
        description: desc,
        value: c.value,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        bottom: bottom,
        onChanged: (v) => _mutate(EngineSettingMutation.boolValue(row.id, v)),
      ),
      final EngineChoiceControlSpec c => _buildChoiceRow(
        context,
        l10n,
        row,
        c,
        label,
        desc,
        bottom: bottom,
      ),
      final EngineSliderControlSpec c => SchemaSliderRow(
        key: rowKey,
        controller: ctrl,
        row: row,
        control: c,
        label: label,
        description: desc,
        unitLabel: c.unitKey == null ? null : _tr(l10n, c.unitKey!),
      ),
      final EngineTextControlSpec c => SchemaTextRow(
        key: rowKey,
        controller: ctrl,
        row: row,
        control: c,
        label: label,
        description: desc,
        placeholder: c.placeholderKey == null
            ? null
            : _tr(l10n, c.placeholderKey!),
      ),
      final EngineActionControlSpec c => _buildActionRow(
        l10n,
        row,
        c,
        rowKey,
        label,
        desc,
        bottom: bottom,
      ),
    };
  }

  Widget _buildActionRow(
    BistreLocalizationController l10n,
    EngineSettingRowSpec row,
    EngineActionControlSpec c,
    ValueKey<String> rowKey,
    String label,
    String? desc, {
    Widget? bottom,
  }) {
    void runAction() => widget.onAction != null
        ? widget.onAction!(c.actionId)
        : _mutate(EngineSettingMutation.action(row.id), quiet: false);
    final confirmKey = row.id == 'reset_user_settings'
        ? L10nKey.settingsStorageResetSettingsConfirm
        : L10nKey.threadConfirmDelete;
    return BistreSettingRow(
      key: rowKey,
      anchorKey: row.anchorKey,
      label: label,
      description: desc,
      bottom: bottom,
      trailing: c.destructive
          ? BistreTwoPressConfirmButton.labeled(
              label: _tr(l10n, c.labelKey),
              confirmLabel: l10n.t(confirmKey),
              onConfirmed: runAction,
            )
          : EngravedButton(
              label: _tr(l10n, c.labelKey),
              compact: true,
              onPressed: runAction,
            ),
    );
  }

  Widget _buildChoiceRow(
    BuildContext context,
    BistreLocalizationController l10n,
    EngineSettingRowSpec row,
    EngineChoiceControlSpec c,
    String label,
    String? desc, {
    Widget? bottom,
  }) {
    final rowKey = ValueKey<String>('setting_row_${row.id}');
    void onSelect(String v) =>
        _mutate(EngineSettingMutation.textValue(row.id, v));
    return switch (c.presentation) {
      EngineChoicePresentation.optionList => KeyedSubtree(
        key: rowKey,
        child: BistreSettingAnchor(
          anchorKey: row.anchorKey,
          child: bistreColumn([
            for (var i = 0; i < c.choices.length; i++) ...[
              if (i > 0) const FolioDivider(),
              buildSettingsOptionTile(
                context,
                label: _choiceLabel(l10n, c.choices[i]),
                selected: c.choices[i].value == c.value,
                cardRow: true,
                onTap: () => onSelect(c.choices[i].value),
              ),
            ],
          ]),
        ),
      ),
      EngineChoicePresentation.segmented => BistreSettingRow(
        key: rowKey,
        anchorKey: row.anchorKey,
        label: label,
        description: desc,
        bottom: bottom,
        trailing: BistreSegmentedControl<String>(
          semanticsLabel: label,
          selected: c.value,
          onSelected: onSelect,
          options: [
            for (final opt in c.choices)
              BistreSegmentedOption(
                value: opt.value,
                label: _choiceLabel(l10n, opt),
              ),
          ],
        ),
      ),
      EngineChoicePresentation.dropdown => _buildDropdownChoiceRow(
        context,
        l10n,
        row,
        c,
        rowKey,
        label,
        desc,
        searchable: false,
        onSelect: onSelect,
        bottom: bottom,
      ),
      EngineChoicePresentation.searchableDropdown => _buildDropdownChoiceRow(
        context,
        l10n,
        row,
        c,
        rowKey,
        label,
        desc,
        searchable: true,
        onSelect: onSelect,
        bottom: bottom,
      ),
    };
  }

  Widget _buildDropdownChoiceRow(
    BuildContext context,
    BistreLocalizationController l10n,
    EngineSettingRowSpec row,
    EngineChoiceControlSpec c,
    ValueKey<String> rowKey,
    String label,
    String? desc, {
    required bool searchable,
    required void Function(String) onSelect,
    Widget? bottom,
  }) {
    final theme = BistreTheme.of(context);
    final searchPlaceholder = row.id == 'locale'
        ? l10n.t(L10nKey.settingsLanguageSearch)
        : l10n.t(L10nKey.settingsSearchPlaceholder);
    return settingsDropdownRow<String>(
      key: rowKey,
      anchorKey: row.anchorKey,
      dropdownKey: ValueKey(
        _kDropdownKeys[row.id] ?? 'setting_dropdown_${row.id}',
      ),
      label: label,
      description: desc,
      selected: c.value,
      bottom: bottom,
      onSelected: onSelect,
      searchable: searchable,
      formField: widget.formFieldDropdowns,
      searchPlaceholder: searchable ? searchPlaceholder : null,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      controlWidth:
          widget.dropdownWidth ??
          (row.id == 'locale'
              ? (164.0 * textScaleOf(context)).clamp(164.0, 260.0)
              : null),
      minMenuWidth: widget.dropdownWidth,
      options: [
        for (final opt in c.choices)
          BistreDropdownOption(
            value: opt.value,
            label: _choiceLabel(l10n, opt),
            leading: row.id == 'theme'
                ? appearanceThemeSwatchForId(opt.value)
                : _kIcons[opt.icon]?.glyph(14, theme.inkSecondary),
            badge: searchable && row.id == 'locale'
                ? opt.value.toUpperCase()
                : null,
            searchTerms: opt.searchTerms,
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return ListenableBuilder(
      listenable: widget.controller.prefs,
      builder: (context, _) {
        final proj = widget.controller.settingsController.settingsProjection;
        final sections = widget.sectionIds != null
            ? [for (final id in widget.sectionIds!) ?proj.sectionById(id)]
            : proj.sections;
        final widgets = <Widget>[];
        for (final sec in sections) {
          final items = [
            for (final row in sec.rows)
              if (!widget.excludeRowIds.contains(row.id) &&
                  settingsPlatformMatches(
                    row.platform,
                    env: widget.platformEnv,
                  ))
                _buildRow(context, l10n, row),
            ...?widget.sectionExtraChildren[sec.id],
          ];
          if (items.isEmpty) continue;
          if (widget.wrapInSection) {
            final omitHeading = switch (sec.rows.firstOrNull) {
              EngineSettingRowSpec(
                labelKey: final lk,
                control: EngineChoiceControlSpec(
                  presentation: EngineChoicePresentation.segmented ||
                      EngineChoicePresentation.searchableDropdown,
                ),
              ) =>
                lk == sec.titleKey,
              _ => false,
            };
            widgets.add(
              BistreSettingsSection(
                anchorKey: sec.id == 'trust.prices' ? 'trust.prices' : null,
                title: omitHeading ? '' : _tr(l10n, sec.titleKey),
                children: items,
              ),
            );
          } else {
            widgets.addAll(items);
          }
        }
        if (!widget.wrapInSection && widgets.length == 1) return widgets.first;
        final sectionGap = isPhoneWidth(context) || textScaleOf(context) >= 1.5
            ? 14.0
            : 20.0;
        return bistreColumn(
          widgets,
          spacing: widget.wrapInSection ? sectionGap : 0,
        );
      },
    );
  }
}
