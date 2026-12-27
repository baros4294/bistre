import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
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

/// Shared scheduled-task list with modal creation used by Settings > Agent > Schedules.
class SharedScheduleList extends StatefulWidget {
  const SharedScheduleList({
    super.key,
    required this.controller,
    required this.jobs,
    this.workspaceId = 'default',
    this.rowPadding = const EdgeInsetsDirectional.symmetric(
      horizontal: BistreSpacing.s4,
      vertical: BistreSpacing.s12,
    ),
    this.withDividers = false,
  });

  final FolioController controller;
  final List<EngineCronJob> jobs;
  final String workspaceId;
  final bool withDividers;
  final EdgeInsetsGeometry rowPadding;

  @override
  State<SharedScheduleList> createState() => _SharedScheduleListState();
}

class _SharedScheduleListState extends State<SharedScheduleList> {
  final FocusNode _addBtnFocus = FocusNode();

  @override
  void dispose() {
    _addBtnFocus.dispose();
    super.dispose();
  }

  Future<void> _openCreateModal() async {
    await pushBistreModal(
      context,
      (onClose) => _AddScheduleDialog(
        controller: widget.controller,
        workspaceId: widget.workspaceId,
        onClose: onClose,
      ),
    );
    if (mounted) restoreFocusNextFrame(_addBtnFocus);
  }

  Widget _buildJobRow(BistreLocalizationController l, EngineCronJob job) {
    final t = BistreTheme.of(context), now = DateTime.now();
    final status = scheduleStatusInWords(l, job.lastStatus);
    final subtitle = l.joinMeta(<String>[
      scheduleInWords(
        l,
        job.scheduleExpr,
        timezone: formatLocalTimezoneLabel(now),
        utcOffset: now.timeZoneOffset,
      ),
      if (status != null) status,
    ]);
    return widget.rowPadding.pad(
      bistreRow(
        [
          bistreColumn(
            [
              InkText.compact(job.name, color: t.inkPrimary),
              InkText.caption(subtitle, color: t.inkMuted),
            ],
            spacing: 2,
            start: true,
          ).exp,
          BistreSwitch(
            value: job.enabled,
            semanticsLabel: job.name,
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onChanged: (v) => unawaited(
              widget.controller.memoryCronController.toggleCronJobEnabled(
                job,
                v,
              ),
            ),
          ),
          BistreTwoPressConfirmButton.icon(
            key: ValueKey('cron_delete_${job.id}'),
            semanticsLabel: l.t(L10nKey.automationsDelete, {'name': job.name}),
            confirmLabel: l.t(L10nKey.automationsDeleteConfirm),
            onConfirmed: () => unawaited(
              widget.controller.memoryCronController.deleteCronJob(job.id),
            ),
          ),
        ],
        spacing: BistreSpacing.s8,
        max: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final header = BistreSpacing.xy(BistreSpacing.s4, BistreSpacing.s12).pad(
      EngravedButton(
        key: const Key('schedule_add_open_btn'),
        focusNode: _addBtnFocus,
        label: l.t(L10nKey.projectWorkspaceAddSchedule),
        primary: true,
        compact: true,
        icon: BistreUiIcon.plus,
        iconColor: t.onAccentWax,
        onPressed: () => unawaited(_openCreateModal()),
      ).align(AlignmentDirectional.centerStart),
    );
    return bistreColumn([
      header,
      if (widget.withDividers) const FolioDivider(),
      if (widget.jobs.isEmpty)
        BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24).pad(
          Center(
            heightFactor: 1,
            child: InkText.compact(
              l.t(L10nKey.automationsEmpty),
              key: const Key('schedules_empty_state'),
              color: t.inkMuted,
            ),
          ),
        )
      else
        for (var i = 0; i < widget.jobs.length; i++) ...[
          if (widget.withDividers && i > 0) const FolioDivider(),
          _buildJobRow(l, widget.jobs[i]),
        ],
    ]);
  }
}

class _AddScheduleDialog extends StatefulWidget {
  const _AddScheduleDialog({
    required this.controller,
    required this.workspaceId,
    required this.onClose,
  });

  final FolioController controller;
  final String workspaceId;
  final VoidCallback onClose;

  @override
  State<_AddScheduleDialog> createState() => _AddScheduleDialogState();
}

class _AddScheduleDialogState extends State<_AddScheduleDialog> {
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
          InkText.caption(
            l.t(L10nKey.automationsScheduleHint),
            color: t.inkMuted,
          ),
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
