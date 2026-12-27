import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart';
import '../shell/settings_rows.dart';
import 'schedule_words.dart';

/// Modal dialog for creating a scheduled task with searchable cadence presets
/// and a live 24-hour/locale-aware cadence preview.
class AddScheduleDialog extends StatefulWidget {
  const AddScheduleDialog({
    super.key,
    required this.controller,
    required this.workspaceId,
    required this.onClose,
  });

  final FolioController controller;
  final String workspaceId;
  final VoidCallback onClose;

  @override
  State<AddScheduleDialog> createState() => _AddScheduleDialogState();
}

class _AddScheduleDialogState extends State<AddScheduleDialog> {
  final SettingsTextFields _fields = SettingsTextFields(3);
  final List<L10nKey?> _errors = List<L10nKey?>.filled(2, null);

  static const _kPresets = <(L10nKey, String, List<String>)>[
    (L10nKey.automationsPresetHourly, 'every 1h', <String>['hour', 'interval']),
    (L10nKey.automationsPresetDaily, '0 9 * * *', <String>['day', 'morning']),
    (
      L10nKey.automationsPresetWeekdays,
      '0 9 * * 1-5',
      <String>['workdays', 'mon-fri'],
    ),
    (L10nKey.automationsPresetWeekly, '0 9 * * 1', <String>['week', 'monday']),
  ];

  @override
  void initState() {
    super.initState();
    restoreFocusNextFrame(_fields.focus[0]);
  }

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  void _setErrors([L10nKey? schedule, L10nKey? prompt]) => setState(() {
    _errors[0] = schedule;
    _errors[1] = prompt;
  });

  Future<void> _submit() async {
    final expr = _fields.ctrls[1].text.trim();
    final prompt = _fields.ctrls[2].text.trim();
    final sErr = expr.isEmpty ? L10nKey.automationsScheduleRequired : null;
    final pErr = prompt.isEmpty ? L10nKey.automationsPromptRequired : null;
    if (sErr != null || pErr != null) {
      _setErrors(sErr, pErr);
      _fields.focus[sErr != null ? 1 : 2].requestFocus();
      return;
    }
    final ctrl = widget.controller;
    final rawName = _fields.ctrls[0].text.trim();
    final beforeIds = ctrl.memoryCronController.cronJobs
        .map((j) => j.id)
        .toSet();
    final beforeCount = ctrl.memoryCronController.cronJobs.length;
    ctrl.clearDiagnostic();
    await ctrl.memoryCronController.createCronJob(
      name: rawName.isEmpty ? prompt.split('\n').first : rawName,
      scheduleExpr: expr,
      prompt: prompt,
      workspaceId: widget.workspaceId,
    );
    if (!mounted) return;
    if (ctrl.lastDiagnosticKey == null &&
        (ctrl.memoryCronController.cronJobs.length > beforeCount ||
            ctrl.memoryCronController.cronJobs.any(
              (j) => !beforeIds.contains(j.id),
            ))) {
      widget.onClose();
    } else {
      _setErrors(L10nKey.automationsInvalidSchedule);
      _fields.focus[1].requestFocus();
    }
  }

  void _applyPreset(String expr) {
    if (expr.isEmpty) {
      _fields.focus[1].requestFocus();
      return;
    }
    _fields.ctrls[1].text = expr;
    _fields.ctrls[1].selection = TextSelection.collapsed(offset: expr.length);
    _errors[0] = null;
    setState(() {});
  }

  Widget _buildPresetPicker(BistreThemeData t, BistreLocalizationController l) {
    final current = _fields.ctrls[1].text.trim();
    final selected = _kPresets.any((p) => p.$2 == current) ? current : '';
    final options = <BistreDropdownOption<String>>[
      BistreDropdownOption<String>(
        value: '',
        label: l.t(L10nKey.automationsPresetCustom),
      ),
      for (final (labelKey, expr, terms) in _kPresets)
        BistreDropdownOption<String>(
          value: expr,
          label: l.t(labelKey),
          searchTerms: <String>[expr, ...terms],
        ),
    ];
    return bistreColumn([
      InkText.caption(l.t(L10nKey.automationsPresetLabel), color: t.inkMuted),
      BistreDropdown<String>(
        key: const Key('schedule_preset_dropdown'),
        options: options,
        selected: selected,
        onSelected: _applyPreset,
        semanticsLabel: l.t(L10nKey.automationsPresetLabel),
        formField: true,
        expand: true,
        alignStart: true,
        searchable: true,
        searchPlaceholder: l.t(L10nKey.automationsPresetSearchPlaceholder),
        searchFieldKey: const Key('schedule_preset_search_input'),
        minMenuWidth: 224,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
      ),
    ], spacing: 4);
  }

  Widget _buildCadencePreview(
    BuildContext context,
    BistreThemeData t,
    BistreLocalizationController l,
  ) {
    final expr = _fields.ctrls[1].text.trim();
    if (expr.isEmpty) {
      return InkText.caption(
        l.t(L10nKey.automationsScheduleHint),
        color: t.inkMuted,
      );
    }
    final now = DateTime.now();
    final use24Hour = MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? true;
    final readable = scheduleInWords(
      l,
      expr,
      timezone: formatLocalTimezoneLabel(now),
      utcOffset: now.timeZoneOffset,
      use24Hour: use24Hour,
    );
    if (readable == expr) {
      return InkText.caption(
        l.t(L10nKey.automationsScheduleHint),
        color: t.inkMuted,
      );
    }
    return InkText.caption(
      readable,
      key: const ValueKey<String>('schedule_cadence_preview'),
      color: t.accentBrass,
      tabularFigures: true,
    );
  }

  SettingsLabeledInput _field(
    BistreLocalizationController l,
    int i,
    L10nKey label,
    L10nKey hint, {
    int? errIdx,
    int maxLines = 1,
    bool technical = false,
    bool refreshOnEdit = false,
  }) => SettingsLabeledInput(
    label: l.t(label),
    controller: _fields.ctrls[i],
    focusNode: _fields.focus[i],
    placeholder: l.t(hint),
    maxLines: maxLines,
    technical: technical,
    errorText: errIdx != null && _errors[errIdx] != null
        ? l.t(_errors[errIdx]!)
        : null,
    onChanged: errIdx != null || refreshOnEdit
        ? (_) {
            if (errIdx != null) _errors[errIdx] = null;
            if (refreshOnEdit || errIdx != null) setState(() {});
          }
        : null,
    onSubmitted: () => unawaited(_submit()),
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    return BistreModalDialog(
      title: l.t(L10nKey.automationsAddAction),
      icon: BistreUiIcon.refresh,
      closeLabel: l.t(L10nKey.threadCancel),
      onClose: widget.onClose,
      showDivider: true,
      maxWidth: 520,
      maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'add_schedule',
      footer: bistreWrap(
        [
          EngravedButton(
            label: l.t(L10nKey.threadCancel),
            compact: true,
            onPressed: widget.onClose,
          ),
          EngravedButton(
            key: const Key('schedule_add_btn'),
            label: l.t(L10nKey.automationsAddAction),
            primary: true,
            compact: true,
            onPressed: () => unawaited(_submit()),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
      ),
      child: SingleChildScrollView(
        child: bistreColumn([
          _field(
            l,
            0,
            L10nKey.automationsNameLabel,
            L10nKey.automationsNamePlaceholder,
          ),
          _buildPresetPicker(t, l),
          _field(
            l,
            1,
            L10nKey.automationsScheduleLabel,
            L10nKey.automationsSchedulePlaceholder,
            errIdx: 0,
            technical: true,
            refreshOnEdit: true,
          ),
          _buildCadencePreview(context, t, l),
          _field(
            l,
            2,
            L10nKey.automationsPromptLabel,
            L10nKey.automationsPromptPlaceholder,
            errIdx: 1,
            maxLines: 3,
          ),
        ], spacing: BistreSpacing.s12),
      ),
    );
  }
}
