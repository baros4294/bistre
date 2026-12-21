import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../shell/chrome/shortcut_combo.dart';
import '../../shell/controller/folio_controller.dart';
import '../shell/settings_helpers.dart'
    show SettingsHoverTile, settingsScrollPage;

/// Settings > Shortcuts: click a row and press a new shortcut. A press that would take a key
/// away from typing or editing, or that another action already uses, is refused with the
/// reason, and recording goes on. On Windows a second section holds the quick entry
/// shortcut, which works from any app and can be turned off.
class ShortcutsSettingsView extends StatefulWidget {
  const ShortcutsSettingsView({
    super.key,
    required this.controller,
    this.embedded = false,
    @visibleForTesting this.showQuickEntry,
  });

  final FolioController controller;
  final bool embedded;
  final bool? showQuickEntry;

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
  double _cachedQuickKeycap = 0;

  double _measureKeycapStripWidth(
    String combo,
    TextStyle style,
    TextDirection dir,
    TextScaler scaler,
  ) {
    if (combo.isEmpty) return 0;
    final keys = combo.split('+');
    var total = 0.0;
    for (var i = 0; i < keys.length; i++) {
      if (i > 0) total += 4;
      // 16 px horizontal padding + 2 px border.
      total +=
          measureSingleLineWidth(
            keys[i],
            style,
            textDirection: dir,
            textScaler: scaler,
          ) +
          18;
    }
    return total;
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

  bool get _showQuickEntry =>
      widget.showQuickEntry ?? (Platform.isWindows || Platform.isLinux);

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
    final quickEntry = targetId == _kQuickEntryId;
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
    // A function key alone is fine inside Bistre, but from any app it would take the key
    // from every other program.
    final takenBy = combo == null
        ? null
        : ShortcutActionSpec.defaults
                  .where(
                    (s) =>
                        s.id != targetId &&
                        ShortcutCombo.same(ctrl.shortcutFor(s.id), combo),
                  )
                  .firstOrNull
                  ?.labelKey ??
              (!quickEntry &&
                      _showQuickEntry &&
                      ShortcutCombo.same(ctrl.uiPrefs.quickEntryShortcut, combo)
                  ? L10nKey.shortcutsQuickEntry
                  : null);
    final refusal = switch (pressed.refusal) {
      ShortcutRefusal.needsModifier => l10n.t(L10nKey.shortcutsNeedsModifier),
      null when quickEntry && bareKey => l10n.t(L10nKey.shortcutsNeedsModifier),
      ShortcutRefusal.editing => l10n.t(L10nKey.shortcutsKeptForEditing),
      null when takenBy != null => l10n.t(
        L10nKey.shortcutsTaken,
        <String, Object?>{'action': l10n.t(takenBy)},
      ),
      null => null,
    };
    if (refusal != null || combo == null) {
      setState(() => _refusal = refusal);
      return KeyEventResult.handled;
    }
    _cancelRecording();
    unawaited(
      quickEntry
          ? ctrl.setQuickEntryShortcut(combo)
          : ctrl.setShortcutBinding(targetId, combo),
    );
    return KeyEventResult.handled;
  }

  static Widget _pairLayout({
    required bool stacked,
    required Widget leading,
    required Widget trailing,
    bool flexTrailing = false,
  }) {
    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [leading, const SizedBox(height: 6), trailing],
      );
    }
    return Row(
      children: [
        Expanded(child: leading),
        const SizedBox(width: 12),
        if (flexTrailing) Flexible(child: trailing) else trailing,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    final body = LayoutBuilder(
      builder: (context, constraints) {
        final textDirection = Directionality.of(context);
        final scaler = MediaQuery.textScalerOf(context);
        final textScale = scaler.scale(14) / 14;
        final combos = <String>[
          for (final spec in ShortcutActionSpec.defaults)
            ctrl.shortcutFor(spec.id),
          _kEscCombo,
        ];
        final quickCombo = _showQuickEntry
            ? ctrl.uiPrefs.quickEntryShortcut
            : '';
        final measureKey = Object.hash(
          textDirection,
          textScale,
          theme.typography,
          quickCombo,
          Object.hashAll(combos),
        );
        if (_keycapMeasureKey != measureKey) {
          final keyStyle = BistreTypography.codeBlock(
            theme.inkPrimary,
            config: theme.typography,
          ).copyWith(fontSize: 12);
          double measure(String c) =>
              _measureKeycapStripWidth(c, keyStyle, textDirection, scaler);
          _cachedWidestKeycap = combos
              .map(measure)
              .fold(0.0, (a, b) => a > b ? a : b);
          _cachedQuickKeycap = measure(quickCombo);
          _keycapMeasureKey = measureKey;
        }
        final rowInnerWidth =
            constraints.maxWidth - (BistreSpacing.s16 * 2) - 2;
        final minLabelWidth = 110.0 * textScale;
        final stackAll =
            rowInnerWidth - _cachedWidestKeycap - 12 < minLabelWidth;
        final stackQuickEntry =
            stackAll ||
            (rowInnerWidth - _cachedQuickKeycap - 12 < minLabelWidth);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            BistreSettingsSection(
              anchorKey: 'appearance.shortcuts',
              title: l10n.t(L10nKey.settingsTabShortcuts),
              children: [
                for (final spec in ShortcutActionSpec.defaults)
                  _ShortcutRow(
                    key: ValueKey<String>('shortcut_row_${spec.id}'),
                    label: l10n.t(spec.labelKey),
                    combo: ctrl.shortcutFor(spec.id),
                    recording: _recordingActionId == spec.id,
                    recordHint: _refusal ?? l10n.t(L10nKey.shortcutsRecordHint),
                    stacked: stackAll,
                    onTap: () => _startRecording(spec.id),
                  ),
                Padding(
                  key: const ValueKey<String>('shortcut_row_escape'),
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: BistreSpacing.s16,
                    vertical: 14,
                  ),
                  // The muted row says why it cannot be recorded.
                  child: _pairLayout(
                    stacked: stackAll,
                    leading: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkText(
                          l10n.t(L10nKey.shortcutEscape),
                          role: InkTextRole.bodyCompact,
                          color: theme.inkSecondary,
                        ),
                        InkText(
                          l10n.t(L10nKey.shortcutsEscapeFixed),
                          role: InkTextRole.captionMeta,
                        ),
                      ],
                    ),
                    trailing: const _KeycapStrip(combo: _kEscCombo),
                  ),
                ),
              ],
            ),
            if (_showQuickEntry) ...[
              const SizedBox(height: BistreSpacing.s16),
              _buildQuickEntry(theme, l10n, ctrl, stacked: stackQuickEntry),
            ],
            const SizedBox(height: BistreSpacing.s16),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: EngravedButton(
                label: l10n.t(L10nKey.shortcutsResetDefaults),
                onPressed: () {
                  _cancelRecording();
                  unawaited(ctrl.resetShortcuts());
                },
              ),
            ),
          ],
        );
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

  /// The recording id of the quick entry row; no in-app action uses it.
  static const String _kQuickEntryId = 'quick_entry';

  Widget _buildQuickEntry(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required bool stacked,
  }) {
    final combo = ctrl.uiPrefs.quickEntryShortcut;
    return BistreSettingsSection(
      anchorKey: 'appearance.shortcuts.quick_entry',
      title: l10n.t(L10nKey.shortcutsQuickEntryTitle),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _ShortcutRow(
              label: l10n.t(L10nKey.shortcutsQuickEntry),
              combo: combo,
              emptyLabel: l10n.t(L10nKey.shortcutsOff),
              recording: _recordingActionId == _kQuickEntryId,
              recordHint: _refusal ?? l10n.t(L10nKey.shortcutsRecordHint),
              stacked: stacked,
              onTap: () => _startRecording(_kQuickEntryId),
            ),
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(
                BistreSpacing.s16,
                0,
                BistreSpacing.s16,
                14,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  InkText(
                    l10n.t(L10nKey.shortcutsQuickEntryHint),
                    role: InkTextRole.captionMeta,
                  ),
                  ListenableBuilder(
                    listenable: BistreQuickAskHost.quickEntryNoticeListenable(
                      BistreDesktopHost.quickEntryRefused,
                    ),
                    builder: (_, _) {
                      final key = BistreQuickAskHost.quickEntryNoticeKey(
                        combo,
                        BistreDesktopHost.quickEntryRefused.value,
                      );
                      if (key == null) return const SizedBox.shrink();
                      return Padding(
                        padding: const EdgeInsetsDirectional.only(top: 6),
                        child: Semantics(
                          liveRegion: true,
                          child: InkText(
                            l10n.t(key),
                            role: InkTextRole.captionMeta,
                            color: theme.statusWarn,
                          ),
                        ),
                      );
                    },
                  ),
                  if (combo.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    EngravedButton(
                      label: l10n.t(L10nKey.shortcutsTurnOff),
                      compact: true,
                      onPressed: () {
                        _cancelRecording();
                        unawaited(ctrl.setQuickEntryShortcut(''));
                      },
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _ShortcutRow extends StatelessWidget {
  const _ShortcutRow({
    super.key,
    required this.label,
    required this.combo,
    required this.recording,
    required this.recordHint,
    required this.onTap,
    this.stacked = false,
    this.emptyLabel = '',
  });

  final String label;

  /// The keys in saved form; when empty the row shows [emptyLabel].
  final String combo;
  final String emptyLabel;
  final bool recording;
  final String recordHint;
  final bool stacked;
  final VoidCallback onTap;

  Widget _buildStatus(BistreThemeData theme) {
    if (recording) {
      return Semantics(
        liveRegion: true,
        child: WaxSealBadge(label: recordHint, status: WaxSealStatus.warn),
      );
    }
    return ExcludeSemantics(
      child: combo.isEmpty
          ? InkText(
              emptyLabel,
              role: InkTextRole.captionMeta,
              color: theme.inkMuted,
            )
          : _KeycapStrip(combo: combo),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SettingsHoverTile(
      label: label,
      borderRadius: BorderRadius.zero,
      semanticsValue: recording
          ? recordHint
          : (combo.isEmpty ? emptyLabel : combo),
      onTap: onTap,
      builder: (_, hovered) => ColoredBox(
        color: recording || hovered ? theme.hoverTint : theme.bgElevated,
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: BistreSpacing.s16,
            vertical: 13,
          ),
          child: _ShortcutsSettingsViewState._pairLayout(
            stacked: stacked,
            leading: ExcludeSemantics(
              child: InkText(
                label,
                role: InkTextRole.bodyCompact,
                color: theme.inkPrimary,
              ),
            ),
            trailing: _buildStatus(theme),
            flexTrailing: recording,
          ),
        ),
      ),
    );
  }
}

class _KeycapStrip extends StatelessWidget {
  const _KeycapStrip({required this.combo});

  final String combo;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final style = BistreTypography.codeBlock(
      theme.inkPrimary,
      config: theme.typography,
    ).copyWith(fontSize: 11.5, height: 15 / 11.5);
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          for (final key in combo.split('+'))
            DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgSurface,
                borderRadius: BistreRadius.chip,
                border: Border.all(color: theme.borderHairline),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(8, 3, 8, 3),
                child: Text(key, style: style),
              ),
            ),
        ],
      ),
    );
  }
}
