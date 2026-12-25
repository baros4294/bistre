import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'schema_settings_controls.dart';
import 'settings_rows.dart';

/// Range constants accepted by Rust core for `auto_compact_at_percent`.
const int kAutoCompactMinPercent = 50;
const int kAutoCompactMaxPercent = 95;

/// Generic clickable Settings renderer driven directly by Rust's [EngineSettingsProjection].
class SchemaSettingsSheet extends StatefulWidget {
  const SchemaSettingsSheet({
    super.key,
    required this.controller,
    this.sectionIds,
    this.excludeRowIds = const <String>{},
    this.customRowBuilders = const <String, WidgetBuilder>{},
    this.rowBottomBuilders = const <String, WidgetBuilder>{},
    this.sectionExtraChildren = const <String, List<Widget>>{},
    this.onAction,
    this.wrapInSection = true,
  });

  final FolioController controller;
  final List<String>? sectionIds;
  final Set<String> excludeRowIds;
  final Map<String, WidgetBuilder> customRowBuilders, rowBottomBuilders;
  final Map<String, List<Widget>> sectionExtraChildren;
  final void Function(String actionId)? onAction;
  final bool wrapInSection;

  @override
  State<SchemaSettingsSheet> createState() => _SchemaSettingsSheetState();
}

class _SchemaSettingsSheetState extends State<SchemaSettingsSheet> {
  static const Map<String, String> _kDropdownKeys = {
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
    if (widget.controller.settingsProjection.sections.isEmpty) {
      unawaited(widget.controller.refreshSettingsProjection());
    }
  }

  void _mutate(EngineSettingMutation m, {bool quiet = true}) =>
      unawaited(widget.controller.applySettingMutation(m, quiet: quiet));

  bool _matchesPlatform(String platform) {
    final desktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    return switch (platform) {
      'desktop' => desktop,
      'desktop_or_android' => desktop || Platform.isAndroid,
      'windows' => Platform.isWindows,
      'android' => Platform.isAndroid,
      'desktop_non_wayland' =>
        desktop &&
            !(Platform.isLinux &&
                (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty),
      _ => true,
    };
  }

  Future<void> _triggerAction(
    BuildContext context,
    BistreLocalizationController l10n,
    EngineSettingRowSpec row,
    String label,
    String? desc,
  ) async {
    final c = row.control;
    if (c.destructive) {
      final confirmed = await showBistreConfirmDialog(
        context,
        title: label,
        message: desc ?? label,
        confirmLabel: _tr(l10n, c.labelKey),
        cancelLabel: l10n.t(L10nKey.threadCancel),
        reduceMotionOverride: widget.controller.reduceMotionOverride,
      );
      if (!confirmed || !mounted) return;
    }
    if (widget.onAction != null) {
      widget.onAction!(c.actionId);
    } else {
      _mutate(EngineSettingMutation.action(row.id), quiet: false);
    }
  }

  String _tr(BistreLocalizationController l10n, String key) =>
      L10nKey.byKey[key] == null ? key : l10n.t(L10nKey.byKey[key]!);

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
    final desc = row.descriptionKey == null
        ? null
        : _tr(l10n, row.descriptionKey!);
    final bottom = widget.rowBottomBuilders[row.id]?.call(context);
    final rowKey = ValueKey<String>('setting_row_${row.id}');
    final ctrl = widget.controller, c = row.control;
    return switch (c.kind) {
      'toggle' => settingsToggleRow(
        key: rowKey,
        anchorKey: row.anchorKey,
        label: label,
        description: desc,
        value: c.boolValue,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        bottom: bottom,
        onChanged: (v) => _mutate(EngineSettingMutation.boolValue(row.id, v)),
      ),
      'segmented_choice' => _buildChoiceRow(
        context,
        l10n,
        row,
        label,
        desc,
        bottom: bottom,
      ),
      'slider' || 'text' => SchemaEditableRow(
        key: rowKey,
        controller: ctrl,
        row: row,
        label: label,
        description: desc,
        auxLabel: (c.kind == 'slider' ? c.unitKey : c.placeholderKey) == null
            ? null
            : _tr(l10n, (c.kind == 'slider' ? c.unitKey : c.placeholderKey)!),
      ),
      _ => BistreSettingRow(
        key: rowKey,
        anchorKey: row.anchorKey,
        label: label,
        description: desc,
        bottom: bottom,
        trailing: EngravedButton(
          label: _tr(l10n, c.labelKey),
          destructive: c.destructive,
          compact: true,
          onPressed: () =>
              unawaited(_triggerAction(context, l10n, row, label, desc)),
        ),
      ),
    };
  }

  Widget _buildChoiceRow(
    BuildContext context,
    BistreLocalizationController l10n,
    EngineSettingRowSpec row,
    String label,
    String? desc, {
    Widget? bottom,
  }) {
    final c = row.control, rowKey = ValueKey<String>('setting_row_${row.id}');
    void onSelect(String v) =>
        _mutate(EngineSettingMutation.textValue(row.id, v));
    if (c.presentation == 'option_list' || c.presentation == 'radio_list') {
      return KeyedSubtree(
        key: rowKey,
        child: BistreSettingAnchor(
          anchorKey: row.anchorKey,
          child: bistreColumn([
            for (final opt in c.choices)
              buildSettingsOptionTile(
                context,
                label: _choiceLabel(l10n, opt),
                selected: opt.value == c.textValue,
                onTap: () => onSelect(opt.value),
              ),
          ], spacing: 2),
        ),
      );
    }
    if (c.presentation == 'segmented') {
      return BistreSettingRow(
        key: rowKey,
        anchorKey: row.anchorKey,
        label: label,
        description: desc,
        bottom: bottom,
        trailing: BistreSegmentedControl<String>(
          semanticsLabel: label,
          selected: c.textValue,
          onSelected: onSelect,
          options: [
            for (final opt in c.choices)
              BistreSegmentedOption(
                value: opt.value,
                label: _choiceLabel(l10n, opt),
              ),
          ],
        ),
      );
    }
    final theme = BistreTheme.of(context);
    return settingsDropdownRow<String>(
      key: rowKey,
      anchorKey: row.anchorKey,
      dropdownKey: ValueKey(
        _kDropdownKeys[row.id] ?? 'setting_dropdown_${row.id}',
      ),
      label: label,
      description: desc,
      selected: c.textValue,
      bottom: bottom,
      onSelected: onSelect,
      options: [
        for (final opt in c.choices)
          BistreDropdownOption(
            value: opt.value,
            label: _choiceLabel(l10n, opt),
            leading: _kIcons[opt.icon]?.glyph(14, theme.inkSecondary),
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
        final proj = widget.controller.settingsProjection;
        final sections = widget.sectionIds != null
            ? [
                for (final id in widget.sectionIds!)
                  if (proj.sectionById(id) case final sec?) sec,
              ]
            : proj.sections;
        final widgets = <Widget>[];
        for (final sec in sections) {
          final items = [
            for (final row in sec.rows)
              if (!widget.excludeRowIds.contains(row.id) &&
                  _matchesPlatform(row.platform))
                _buildRow(context, l10n, row),
            ...?widget.sectionExtraChildren[sec.id],
          ];
          if (items.isEmpty) continue;
          if (widget.wrapInSection) {
            widgets.add(
              BistreSettingsSection(
                anchorKey: sec.id == 'trust.prices' ? 'trust.prices' : null,
                title: _tr(l10n, sec.titleKey),
                children: items,
              ),
            );
          } else {
            widgets.addAll(items);
          }
        }
        if (!widget.wrapInSection && widgets.length == 1) return widgets.first;
        return bistreColumn(
          widgets,
          spacing: widget.wrapInSection ? BistreSpacing.s16 : 0,
        );
      },
    );
  }
}
