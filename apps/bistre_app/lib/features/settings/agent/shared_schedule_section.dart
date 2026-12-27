import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/disclosure_reveal.dart';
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

/// Shared scheduled-task list and creation form used by Settings > Automations.
class SharedScheduleList extends StatefulWidget {
  const SharedScheduleList({
    super.key,
    required this.controller,
    required this.jobs,
    this.workspaceId = 'default',
    this.collapsibleForm = false,
    this.formPadding = const EdgeInsetsDirectional.all(BistreSpacing.s16),
    this.rowPadding = const EdgeInsetsDirectional.symmetric(
      horizontal: BistreSpacing.s16,
      vertical: BistreSpacing.s12,
    ),
    this.withDividers = false,
  });

  final FolioController controller;
  final List<EngineCronJob> jobs;
  final String workspaceId;
  final bool collapsibleForm, withDividers;
  final EdgeInsetsGeometry formPadding, rowPadding;

  @override
  State<SharedScheduleList> createState() => _SharedScheduleListState();
}

class _SharedScheduleListState extends State<SharedScheduleList> {
  final SettingsTextFields _fields = SettingsTextFields(3);
  final List<L10nKey?> _errors = List<L10nKey?>.filled(2, null);
  bool _formExpanded = false;

  @override
  void dispose() {
    _fields.dispose();
    super.dispose();
  }

  void _setErrors([L10nKey? schedule, L10nKey? prompt]) => setState(() {
    _errors[0] = schedule;
    _errors[1] = prompt;
  });

  Future<void> _addSchedule() async {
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
      _setErrors();
      _fields.clear();
      if (widget.collapsibleForm) setState(() => _formExpanded = false);
    } else {
      _setErrors(L10nKey.automationsInvalidSchedule);
      _fields.focus[1].requestFocus();
    }
  }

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

  Widget _buildForm(BistreLocalizationController l) {
    final t = BistreTheme.of(context);
    void submit() => unawaited(_addSchedule());
    SettingsLabeledInput field(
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
      onSubmitted: submit,
    );
    final nameField = field(
      0,
      L10nKey.automationsNameLabel,
      L10nKey.automationsNamePlaceholder,
    );
    final schedField = field(
      1,
      L10nKey.automationsScheduleLabel,
      L10nKey.automationsSchedulePlaceholder,
      errIdx: 0,
      technical: true,
      refreshOnEdit: true,
    );
    final presetPicker = _buildPresetPicker(t, l);
    return widget.formPadding.pad(
      LayoutBuilder(
        builder: (_, box) {
          final scale = MediaQuery.textScalerOf(context)
              .scale(1.0)
              .clamp(1.0, 2.0);
          final narrow = box.maxWidth / scale < BistreBreakpoints.compactPane;
          return bistreColumn([
            if (narrow) ...[
              nameField,
              schedField,
              presetPicker,
            ] else
              bistreRow(
                [
                  Expanded(flex: 4, child: nameField),
                  Expanded(flex: 4, child: schedField),
                  Expanded(flex: 3, child: presetPicker),
                ],
                spacing: BistreSpacing.s12,
                max: true,
                crossAxisAlignment: CrossAxisAlignment.start,
              ),
            InkText.caption(
              l.t(L10nKey.automationsScheduleHint),
              color: t.inkMuted,
            ),
            field(
              2,
              L10nKey.automationsPromptLabel,
              L10nKey.automationsPromptPlaceholder,
              errIdx: 1,
              maxLines: 3,
            ),
            EngravedButton(
              key: const Key('schedule_add_btn'),
              label: l.t(L10nKey.automationsAddAction),
              primary: true,
              compact: true,
              onPressed: submit,
            ).align(AlignmentDirectional.centerEnd),
          ], spacing: BistreSpacing.s12);
        },
      ),
    );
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
    final empty =
        (widget.collapsibleForm
                ? BistreSpacing.xy(BistreSpacing.s8, BistreSpacing.s12)
                : widget.formPadding)
            .pad(
              InkText.compact(l.t(L10nKey.automationsEmpty), color: t.inkMuted),
            );
    final list = <Widget>[
      if (widget.jobs.isEmpty)
        empty
      else
        for (var i = 0; i < widget.jobs.length; i++) ...[
          if (widget.withDividers && i > 0) const FolioDivider(),
          _buildJobRow(l, widget.jobs[i]),
        ],
    ];
    if (!widget.collapsibleForm) {
      return bistreColumn([
        _buildForm(l),
        if (widget.withDividers) const FolioDivider(),
        ...list,
      ]);
    }
    final addLabel = l.t(L10nKey.projectWorkspaceAddSchedule);
    return bistreColumn([
      ...list,
      if (widget.withDividers && widget.jobs.isNotEmpty) const FolioDivider(),
      BistreInteractive(
        semanticsLabel: addLabel,
        expanded: _formExpanded,
        onTap: () {
          setState(() => _formExpanded = !_formExpanded);
          if (_formExpanded) restoreFocusNextFrame(_fields.focus[0]);
        },
        builder: (_, hovered, _) => bistrePanel(
          hovered ? t.hoverTint : null,
          radius: BistreRadius.control,
          padding: BistreSpacing.xy(BistreSpacing.s8, 10),
          child: bistreRow(
            [
              BistreUiIcon.plus.glyph(15, t.inkSecondary),
              InkText.compact(addLabel, color: t.inkSecondary).exp,
            ],
            spacing: BistreSpacing.s8,
            max: true,
          ),
        ).constrain(minHeight: minTapTarget),
      ),
      DisclosureReveal(
        open: _formExpanded,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        child: _buildForm(l),
      ),
    ]);
  }
}
