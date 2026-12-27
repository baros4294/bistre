import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_controls.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_ledger_widgets.dart';
import 'settings_rows.dart';

/// Slider or text/secret input row projected from Rust's [EngineSettingControlSpec].
class SchemaEditableRow extends StatefulWidget {
  const SchemaEditableRow({
    super.key,
    required this.controller,
    required this.row,
    required this.label,
    this.description,
    this.auxLabel,
  });

  final FolioController controller;
  final EngineSettingRowSpec row;
  final String label;
  final String? description, auxLabel;

  @override
  State<SchemaEditableRow> createState() => _SchemaEditableRowState();
}

class _SchemaEditableRowState extends State<SchemaEditableRow> {
  EngineSettingControlSpec get _c => widget.row.control;
  bool get _isSlider => _c.kind == 'slider';
  String get _initial => _isSlider ? '${_c.intValue}' : _c.textValue;

  late final TextEditingController _edit = TextEditingController(
    text: _initial,
  );
  final FocusNode _focus = FocusNode();
  late String _synced = _initial;
  String? _pendingText;
  int? _dragging;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted && !_focus.hasFocus) unawaited(_commitEdit());
    });
  }

  @override
  void didUpdateWidget(covariant SchemaEditableRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _initial;
    if (_dragging == null &&
        next != _synced &&
        !_focus.hasFocus &&
        !isImeComposing(_edit.value)) {
      _edit.text = _synced = next;
    }
  }

  @override
  void deactivate() {
    if (!_isSlider) unawaited(_commitEdit());
    super.deactivate();
  }

  @override
  void dispose() {
    _edit.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _commitInt(int raw) {
    final v = raw.clamp(_c.min, _c.max);
    if (mounted) setState(() => _dragging = null);
    if (!_focus.hasFocus) _edit.text = _synced = '$v';
    if (v != _c.intValue) {
      unawaited(
        widget.controller.applySettingMutation(
          EngineSettingMutation.intValue(widget.row.id, v),
          quiet: true,
        ),
      );
    }
  }

  Future<void> _commitEdit() async {
    if (_isSlider) {
      final v =
          (int.tryParse(_edit.text.trim().replaceAll('%', '')) ?? _c.intValue)
              .clamp(_c.min, _c.max);
      _edit.text = _synced = '$v';
      _commitInt(v);
      return;
    }
    final next = _edit.text.trim();
    if (next == _synced || next == _pendingText) return;
    _pendingText = next;
    final ok = await widget.controller.applySettingMutation(
      EngineSettingMutation.textValue(widget.row.id, next),
    );
    if (_pendingText == next) _pendingText = null;
    if (!mounted) return;
    if (ok) {
      _synced = next;
    } else if (_edit.text.trim() == next) {
      _edit.text = _synced;
    }
  }

  String _formatSlider(BistreLocalizationController l10n, int shown) =>
      _c.scaleDivisor != null && _c.scaleDivisor! > 0
      ? (shown / _c.scaleDivisor!).toStringAsFixed(2)
      : _c.unitKey == 'settings.default_models.auto_compact_unit'
      ? l10n.t(L10nKey.settingsDefaultModelsAutoCompactValue, {
          'percent': shown,
        })
      : _c.unitKey == 'settings.appearance.px_unit'
      ? l10n.t(L10nKey.settingsAppearancePixels, {'px': shown})
      : (widget.auxLabel?.isNotEmpty ?? false)
      ? '$shown ${widget.auxLabel}'
      : '$shown';

  @override
  Widget build(BuildContext context) {
    if (!_isSlider) {
      return SettingsInputRow(
        anchorKey: widget.row.anchorKey,
        label: widget.label,
        description: widget.description,
        controller: _edit,
        focusNode: _focus,
        placeholder: widget.auxLabel ?? widget.label,
        obscureText: _c.secret,
        textDirection: _c.technicalLtr ? TextDirection.ltr : null,
        onSubmitted: () => unawaited(_commitEdit()),
      );
    }
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final shown = _dragging ?? _c.intValue, hasBox = _c.scaleDivisor == null;
    return BistreSettingRow(
      anchorKey: widget.row.anchorKey,
      label: widget.label,
      description: widget.description,
      trailing: Wrap(
        spacing: BistreSpacing.s4,
        runSpacing: BistreSpacing.s4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (hasBox) ...[
            SizedBox(
              width: textScaledWidth(context, 68),
              child: QuillInput(
                controller: _edit,
                focusNode: _focus,
                placeholder: '',
                maxLines: 1,
                compact: true,
                inset: true,
                submitOnEnter: false,
                semanticsLabel: widget.label,
                onSubmitted: () => unawaited(_commitEdit()),
              ),
            ),
            if (widget.auxLabel case final unit?)
              InkText.caption(unit, color: theme.inkSecondary),
          ] else
            SettingsLtrMetricText(
              _formatSlider(l10n, shown),
              color: theme.inkSecondary,
            ),
          if (shown != _c.defaultValue)
            EngravedButton(
              label: l10n.t(L10nKey.settingsAppearanceFontReset),
              compact: true,
              borderless: true,
              quiet: true,
              onPressed: () => _commitInt(_c.defaultValue),
            ),
        ],
      ),
      bottom: BistreSlider(
        value: shown.toDouble(),
        min: _c.min.toDouble(),
        max: _c.max.toDouble(),
        step: _c.step.toDouble(),
        semanticsLabel: widget.label,
        valueLabel: _formatSlider(l10n, shown),
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onChanged: (v) {
          final rounded = v.round();
          setState(() => _dragging = rounded);
          if (hasBox && !_focus.hasFocus) _edit.text = '$rounded';
        },
        onChangeEnd: (v) => _commitInt(v.round()),
      ),
    );
  }
}
