import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart';
import '../shared/settings_rows.dart';
import 'schedule_words.dart';

/// Modal dialog for creating or editing a scheduled task with searchable
/// cadence presets and a live 24-hour/locale-aware cadence preview.
class AddScheduleDialog extends StatefulWidget {
  const AddScheduleDialog({
    super.key,
    required this.controller,
    required this.workspaceId,
    required this.onClose,
    this.initial,
  });

  final FolioController controller;
  final String workspaceId;
  final VoidCallback onClose;
  final EngineCronJob? initial;

  @override
  State<AddScheduleDialog> createState() => _AddScheduleDialogState();
}

class _AddScheduleDialogState extends State<AddScheduleDialog> {
  final SettingsTextFields _fields = SettingsTextFields(3);
  final List<L10nKey?> _errors = List<L10nKey?>.filled(2, null);
  bool _saving = false;
  L10nKey? _submitError;

  bool get _isEdit => widget.initial != null;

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
    final existing = widget.initial;
    if (existing != null) {
      _fields.ctrls[0].text = existing.name;
      _fields.ctrls[1].text = existing.scheduleExpr;
      _fields.ctrls[2].text = existing.prompt;
    }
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
    if (_saving) return;
    final expr = _fields.ctrls[1].text.trim();
    final prompt = _fields.ctrls[2].text.trim();
    final sErr = expr.isEmpty ? L10nKey.automationsScheduleRequired : null;
    final pErr = prompt.isEmpty ? L10nKey.automationsPromptRequired : null;
    if (sErr != null || pErr != null) {
      _setErrors(sErr, pErr);
      _fields.focus[sErr != null ? 1 : 2].requestFocus();
      return;
    }
    setState(() {
      _saving = true;
      _submitError = null;
      _errors[0] = _errors[1] = null;
    });
    final ctrl = widget.controller;
    final rawName = _fields.ctrls[0].text.trim();
    final resolvedName = rawName.isEmpty ? prompt.split('\n').first : rawName;
    final existing = widget.initial;
    ctrl.clearDiagnostic();
    ctrl.clearSettingsDiagnostic();
    var ok = false;
    try {
      if (existing != null) {
        ok = await ctrl.memoryCronController.updateCronJob(
          existing,
          name: resolvedName,
          scheduleExpr: expr,
          prompt: prompt,
        );
      } else {
        ok = await ctrl.memoryCronController.createCronJob(
          name: resolvedName,
          scheduleExpr: expr,
          prompt: prompt,
          workspaceId: widget.workspaceId,
        );
      }
    } finally {
      if (mounted) {
        if (ok) {
          widget.onClose();
        } else {
          final diagKey =
              ctrl.settingsDiagnostic?.key ?? ctrl.lastDiagnosticKey;
          if (diagKey == 'diag.validation.invalid_input') {
            setState(() {
              _saving = false;
              _errors[0] = L10nKey.automationsInvalidSchedule;
              _submitError = null;
            });
            _fields.focus[1].requestFocus();
          } else {
            setState(() {
              _saving = false;
              _submitError =
                  L10nKey.tryFromKey(diagKey) ?? L10nKey.diagInternalError;
            });
          }
        }
      }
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
    _submitError = null;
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
    final readable = scheduleInWords(
      l,
      expr,
      timezone: formatLocalTimezoneLabel(now),
      utcOffset: now.timeZoneOffset,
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
    onChanged: errIdx != null || refreshOnEdit || _submitError != null
        ? (_) {
            if (errIdx != null) _errors[errIdx] = null;
            _submitError = null;
            setState(() {});
          }
        : null,
    onSubmitted: () => unawaited(_submit()),
  );

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final titleKey = _isEdit
        ? L10nKey.automationsEditTitle
        : L10nKey.automationsAddAction;
    final submitKey = _isEdit
        ? L10nKey.settingsAssistantsSaveAction
        : L10nKey.automationsAddAction;
    return BistreModalDialog(
      key: const Key('schedule_editor_dialog'),
      title: l.t(titleKey),
      icon: BistreUiIcon.refresh,
      closeLabel: l.t(L10nKey.threadCancel),
      onClose: _saving ? null : widget.onClose,
      showDivider: true,
      recessedHeader: true,
      maxWidth: 520,
      maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      reduceMotionOverride: widget.controller.reduceMotionOverride,
      debugLabel: 'add_schedule',
      footer: bistreWrap(
        [
          AdaptiveTapTarget(
            child: EngravedButton(
              key: const Key('schedule_cancel_btn'),
              label: l.t(L10nKey.threadCancel),
              compact: true,
              onPressed: _saving ? null : widget.onClose,
            ),
          ),
          AdaptiveTapTarget(
            child: EngravedButton(
              key: const Key('schedule_add_btn'),
              label: l.t(submitKey),
              primary: true,
              compact: true,
              onPressed: _saving ? null : () => unawaited(_submit()),
            ),
          ),
        ],
        spacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        center: true,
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
          if (_submitError != null)
            KeyedSubtree(
              key: const Key('schedule_error_banner'),
              child: buildDiagnosticBannerSurface(
                t,
                l,
                dotColor: t.statusErr,
                message: l.t(_submitError!),
                reduceMotionOverride: widget.controller.reduceMotionOverride,
                onDismiss: () => setState(() => _submitError = null),
              ),
            ),
        ], spacing: BistreSpacing.s12),
      ),
    );
  }
}
