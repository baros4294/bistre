import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/shortcut_combo.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_helpers.dart'
    show buildSettingsHoverTile, settingsScrollPage;

/// Settings > Shortcuts: click a row and press a new shortcut. A press that would take a key
/// away from typing or editing, or that another action already uses, is refused with the
/// reason, and recording goes on.
class ShortcutsSettingsView extends StatefulWidget {
  const ShortcutsSettingsView({
    super.key,
    required this.controller,
    this.embedded = false,
  });

  final FolioController controller;
  final bool embedded;

  @override
  State<ShortcutsSettingsView> createState() => _ShortcutsSettingsViewState();
}

class _ShortcutsSettingsViewState extends State<ShortcutsSettingsView> {
  String? _recordingActionId;

  /// Why the last press while recording was refused.
  String? _refusal;
  bool _captureHadFocus = false;
  final FocusNode _captureFocus = FocusNode();

  /// Cached widest keycap strip width so the shortcuts section decides inline vs stacked once.
  Object? _keycapMeasureKey;
  double _cachedWidestKeycap = 0;

  double _measureKeycapStripWidth(
    String combo,
    TextStyle style,
    TextDirection dir,
    TextScaler scaler,
  ) {
    if (combo.isEmpty) return 0;
    final keys = combo.split('+');
    // 16 px horizontal padding + 2 px border per keycap, 4 px gap between keycaps.
    return (keys.length - 1) * 4.0 +
        keys.fold(
          0.0,
          (sum, k) =>
              sum +
              18 +
              measureSingleLineWidth(
                k,
                style,
                textDirection: dir,
                textScaler: scaler,
              ),
        );
  }

  @override
  void initState() {
    super.initState();
    _captureFocus.addListener(_onCaptureFocusChanged);
  }

  void _onCaptureFocusChanged() {
    if (_captureFocus.hasFocus) {
      _captureHadFocus = true;
      return;
    }
    if (_captureHadFocus && _recordingActionId != null) _cancelRecording();
  }

  @override
  void dispose() {
    _captureFocus.removeListener(_onCaptureFocusChanged);
    _captureFocus.dispose();
    super.dispose();
  }

  void _startRecording(String actionId) {
    setState(() {
      _recordingActionId = actionId;
      _refusal = null;
      _captureHadFocus = _captureFocus.hasFocus;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _captureFocus.requestFocus();
        if (_captureFocus.hasFocus) _captureHadFocus = true;
      }
    });
  }

  void _cancelRecording() {
    _captureHadFocus = false;
    setState(() {
      _recordingActionId = null;
      _refusal = null;
    });
  }

  static bool _isArrowKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight;

  KeyEventResult _handleKeyCapture(FocusNode node, KeyEvent event) {
    if (_recordingActionId == null || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _cancelRecording();
      return KeyEventResult.handled;
    }
    final hw = HardwareKeyboard.instance;
    final bareKey =
        !hw.isControlPressed && !hw.isAltPressed && !hw.isMetaPressed;
    if (bareKey &&
        (key == LogicalKeyboardKey.tab ||
            (!hw.isShiftPressed && _isArrowKey(key)))) {
      _cancelRecording();
      return KeyEventResult.ignored;
    }
    final ctrl = widget.controller;
    final targetId = _recordingActionId!;
    final pressed = ShortcutCombo.record(
      key,
      control: hw.isControlPressed,
      meta: hw.isMetaPressed,
      alt: hw.isAltPressed,
      shift: hw.isShiftPressed,
    );
    if (pressed == null) return KeyEventResult.handled;
    final l10n = BistreLocalizations.of(context);
    final combo = pressed.combo;
    final takenBy = combo == null
        ? null
        : ShortcutActionSpec.defaults
              .where(
                (s) =>
                    s.id != targetId &&
                    ShortcutCombo.same(ctrl.shortcutFor(s.id), combo),
              )
              .firstOrNull
              ?.labelKey;
    final refusal = switch (pressed.refusal) {
      ShortcutRefusal.needsModifier => l10n.t(L10nKey.shortcutsNeedsModifier),
      ShortcutRefusal.editing => l10n.t(L10nKey.shortcutsKeptForEditing),
      null when takenBy != null => l10n.t(L10nKey.shortcutsTaken, {
        'action': l10n.t(takenBy),
      }),
      null => null,
    };
    if (refusal != null || combo == null) {
      setState(() => _refusal = refusal);
      return KeyEventResult.handled;
    }
    _cancelRecording();
    unawaited(ctrl.setShortcutBinding(targetId, combo));
    return KeyEventResult.handled;
  }

  static Widget _pairLayout({
    required bool stacked,
    required Widget leading,
    required Widget trailing,
    bool flexTrailing = false,
  }) => stacked
      ? bistreColumn([leading, trailing], spacing: 6, start: true)
      : bistreRow(
          [leading.exp, if (flexTrailing) trailing.flexible else trailing],
          spacing: 12,
          max: true,
        );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    final body = LayoutBuilder(
      builder: (context, constraints) {
        final textDirection = Directionality.of(context);
        final scaler = MediaQuery.textScalerOf(context);
        final textScale = textScaleOf(context);
        final combos = <String>[
          for (final spec in ShortcutActionSpec.defaults)
            ctrl.shortcutFor(spec.id),
          _kEscCombo,
        ];
        final measureKey = Object.hash(
          textDirection,
          textScale,
          theme.typography,
          Object.hashAll(combos),
        );
        if (_keycapMeasureKey != measureKey) {
          final keyStyle = BistreTypography.kbdKey(
            theme.inkPrimary,
            config: theme.typography,
          );
          double measure(String c) =>
              _measureKeycapStripWidth(c, keyStyle, textDirection, scaler);
          _cachedWidestKeycap = combos
              .map(measure)
              .fold(0.0, (a, b) => a > b ? a : b);
          _keycapMeasureKey = measureKey;
        }
        final effectiveWidth = constraints.maxWidth / textScale;
        final twoCol = effectiveWidth >= 820.0;
        final colWidth = twoCol
            ? (constraints.maxWidth - 24.0) / 2.0
            : constraints.maxWidth;
        final rowInnerWidth = colWidth - (BistreSpacing.s16 * 2) - 2;
        final minLabelWidth = 110.0 * textScale;
        final stackAll =
            rowInnerWidth - _cachedWidestKeycap - 12 < minLabelWidth;

        return bistreColumn([
          SettingsEditorialGrid(
            anchorKey: 'appearance.shortcuts',
            title: l10n.t(L10nKey.settingsTabShortcuts),
            children: [
              for (final spec in ShortcutActionSpec.defaults)
                _shortcutRow(
                  theme,
                  key: ValueKey('shortcut_row_${spec.id}'),
                  label: l10n.t(spec.labelKey),
                  combo: ctrl.shortcutFor(spec.id),
                  recording: _recordingActionId == spec.id,
                  recordHint: _refusal ?? l10n.t(L10nKey.shortcutsRecordHint),
                  stacked: stackAll,
                  onTap: () => _startRecording(spec.id),
                ),
              Padding(
                key: const ValueKey('shortcut_row_escape'),
                padding: BistreSpacing.xy(BistreSpacing.s16, 14),
                // The muted row says why it cannot be recorded.
                child: _pairLayout(
                  stacked: stackAll,
                  leading: bistreColumn([
                    InkText.compact(
                      l10n.t(L10nKey.shortcutEscape),
                      color: theme.inkSecondary,
                    ),
                    InkText.caption(l10n.t(L10nKey.shortcutsEscapeFixed)),
                  ], start: true),
                  trailing: _keycapStrip(theme, _kEscCombo),
                ),
              ),
            ],
          ),
          BistreTwoPressConfirmButton.labeled(
            key: const Key('shortcuts_reset_defaults'),
            label: l10n.t(L10nKey.shortcutsResetDefaults),
            confirmLabel: l10n.t(L10nKey.settingsStorageResetSettingsConfirm),
            confirmSemanticsLabel: l10n.t(
              L10nKey.shortcutsResetDefaultsConfirm,
            ),
            compact: false,
            onArmed: _cancelRecording,
            onConfirmed: () {
              _cancelRecording();
              unawaited(ctrl.resetShortcuts());
            },
          ).align(AlignmentDirectional.centerStart),
        ], spacing: BistreSpacing.s16);
      },
    );
    return Focus(
      focusNode: _captureFocus,
      onKeyEvent: _handleKeyCapture,
      child: settingsScrollPage(
        context,
        embedded: widget.embedded,
        child: body,
      ),
    );
  }

  static const String _kEscCombo = 'Esc';
}

Widget _shortcutRow(
  BistreThemeData theme, {
  Key? key,
  required String label,
  required String combo,
  required bool recording,
  required String recordHint,
  required VoidCallback onTap,
  bool stacked = false,
  String emptyLabel = '',
}) => buildSettingsHoverTile(
  key: key,
  label: label,
  borderRadius: BorderRadius.zero,
  excludeSemantics: !recording,
  semanticsValue: recording ? recordHint : (combo.isEmpty ? emptyLabel : combo),
  onTap: onTap,
  builder: (_, hovered) => ColoredBox(
    color: recording || hovered ? theme.hoverTint : theme.bgElevated,
    child: BistreSpacing.xy(BistreSpacing.s16, 13).pad(
      _ShortcutsSettingsViewState._pairLayout(
        stacked: stacked,
        leading: ExcludeSemantics(
          child: InkText.compact(label, color: theme.inkPrimary),
        ),
        trailing: recording
            ? Semantics(
                liveRegion: true,
                child: SettingsKeycapTag(
                  borderColor: theme.reducedEffects
                      ? theme.statusWarn
                      : theme.statusWarn.withValues(
                          alpha: theme.isDark ? 0.45 : 0.35,
                        ),
                  child: SettingsStatusIndicator(
                    label: recordHint,
                    tone: SettingsStatusTone.warn,
                  ),
                ),
              )
            : (combo.isEmpty
                  ? InkText.caption(emptyLabel, color: theme.inkMuted)
                  : _keycapStrip(theme, combo)),
        flexTrailing: recording,
      ),
    ),
  ),
);

Widget _keycapStrip(BistreThemeData theme, String combo) => Directionality(
  textDirection: TextDirection.ltr,
  child: bistreWrap(
    [
      for (final key in combo.split('+'))
        SettingsKeycapTag(
          child: InkText(
            key,
            role: InkTextRole.kbdKey,
            color: theme.inkPrimary,
            tabularFigures: true,
          ),
        ),
    ],
    spacing: 4,
    center: true,
  ),
);
