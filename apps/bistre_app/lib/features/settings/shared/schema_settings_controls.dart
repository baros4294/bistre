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
import 'settings_rows.dart';

/// Slider input row projected from Rust's [EngineSliderControlSpec].
class SchemaSliderRow extends StatefulWidget {
  const SchemaSliderRow({
    super.key,
    required this.controller,
    required this.row,
    required this.control,
    required this.label,
    this.description,
    this.unitLabel,
  });

  final FolioController controller;
  final EngineSettingRowSpec row;
  final EngineSliderControlSpec control;
  final String label;
  final String? description, unitLabel;

  @override
  State<SchemaSliderRow> createState() => _SchemaSliderRowState();
}

class _SchemaSliderRowState extends State<SchemaSliderRow> {
  EngineSliderControlSpec get _c => widget.control;

  late final TextEditingController _edit = TextEditingController(
    text: '${_c.value}',
  );
  final FocusNode _focus = FocusNode();
  late String _synced = '${_c.value}';
  int? _dragging;
  bool _deactivating = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted && !_deactivating && !_focus.hasFocus) _commitEdit();
    });
  }

  @override
  void didUpdateWidget(covariant SchemaSliderRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = '${_c.value}';
    if (_dragging == null &&
        next != _synced &&
        !_focus.hasFocus &&
        !isImeComposing(_edit.value)) {
      _edit.text = _synced = next;
    }
  }

  @override
  void activate() {
    super.activate();
    _deactivating = false;
  }

  @override
  void deactivate() {
    _deactivating = true;
    _commitEdit(fromDeactivate: true);
    super.deactivate();
  }

  @override
  void dispose() {
    _edit.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _commitInt(int raw, {bool allowSetState = true}) {
    final v = raw.clamp(_c.min, _c.max);
    if (allowSetState && mounted) {
      setState(() => _dragging = null);
    } else {
      _dragging = null;
    }
    if (allowSetState && !_focus.hasFocus) _edit.text = _synced = '$v';
    if (v != _c.value) {
      unawaited(
        widget.controller.applySettingMutation(
          EngineSettingMutation.intValue(widget.row.id, v),
          quiet: true,
        ),
      );
    }
  }

  void _commitEdit({bool fromDeactivate = false}) {
    if (fromDeactivate && _c.scaleDivisor != null) return;
    final rawText = _edit.text.trim();
    if (fromDeactivate && rawText == _synced) return;
    final v = (int.tryParse(rawText.replaceAll('%', '')) ?? _c.value).clamp(
      _c.min,
      _c.max,
    );
    _synced = '$v';
    if (!fromDeactivate) _edit.text = _synced;
    _commitInt(v, allowSetState: !fromDeactivate);
  }

  String _formatSlider(BistreLocalizationController l10n, int shown) {
    final rtl = l10n.textDirection == TextDirection.rtl;
    String iso(String value) => rtl ? l10n.isolateLtr(value) : value;
    if (_c.scaleDivisor != null && _c.scaleDivisor! > 0) {
      return iso((shown / _c.scaleDivisor!).toStringAsFixed(2));
    }
    if (_c.unitKey == 'settings.appearance.px_unit') {
      final raw = l10n.t(L10nKey.settingsAppearancePixels, {'px': shown});
      return rtl ? raw.replaceFirst('$shown', l10n.isolateLtr('$shown')) : raw;
    }
    if (widget.unitLabel?.isNotEmpty ?? false) {
      return '${iso('$shown')} ${widget.unitLabel}';
    }
    return iso('$shown');
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final shown = _dragging ?? _c.value, hasBox = _c.scaleDivisor == null;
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
                textDirection: TextDirection.ltr,
                technical: true,
                semanticsLabel: widget.label,
                onSubmitted: _commitEdit,
              ),
            ),
            if (widget.unitLabel case final unit?)
              InkText.caption(unit, color: theme.inkSecondary),
          ] else
            InkText.caption(
              _formatSlider(l10n, shown),
              color: theme.inkSecondary,
              singleLine: true,
              tabularFigures: true,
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

/// Text or secret input row projected from Rust's [EngineTextControlSpec].
class SchemaTextRow extends StatefulWidget {
  const SchemaTextRow({
    super.key,
    required this.controller,
    required this.row,
    required this.control,
    required this.label,
    this.description,
    this.placeholder,
  });

  final FolioController controller;
  final EngineSettingRowSpec row;
  final EngineTextControlSpec control;
  final String label;
  final String? description, placeholder;

  @override
  State<SchemaTextRow> createState() => _SchemaTextRowState();
}

class _SchemaTextRowState extends State<SchemaTextRow> {
  EngineTextControlSpec get _c => widget.control;

  late final TextEditingController _edit = TextEditingController(
    text: _c.value,
  );
  final FocusNode _focus = FocusNode();
  late String _synced = _c.value;
  String? _pendingText;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted && !_focus.hasFocus) unawaited(_commitEdit());
    });
  }

  @override
  void didUpdateWidget(covariant SchemaTextRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _c.value;
    if (next != _synced && !_focus.hasFocus && !isImeComposing(_edit.value)) {
      _edit.text = _synced = next;
    }
  }

  @override
  void deactivate() {
    unawaited(_commitEdit());
    super.deactivate();
  }

  @override
  void dispose() {
    _edit.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _commitEdit() async {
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

  @override
  Widget build(BuildContext context) => SettingsInputRow(
    anchorKey: widget.row.anchorKey,
    label: widget.label,
    description: widget.description,
    controller: _edit,
    focusNode: _focus,
    placeholder: widget.placeholder ?? widget.label,
    obscureText: _c.secret,
    textDirection: _c.technicalLtr ? TextDirection.ltr : null,
    technical: _c.technicalLtr,
    onSubmitted: () => unawaited(_commitEdit()),
  );
}
