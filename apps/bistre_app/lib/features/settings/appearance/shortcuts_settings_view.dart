import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/chrome/palette_modal_frame.dart' show PaletteSearchInput;
import '../../shell/chrome/shortcut_combo.dart';
import '../../shell/chrome/shortcuts_overlay_parts.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart' show settingsScrollPage;
import '../shared/settings_layout_surface.dart';

typedef _ShortcutItem = ({
  String id,
  ShortcutSection section,
  String label,
  String combo,
  bool fixed,
});

/// Settings > General > Shortcuts: hairline-ruled archival ledger with
/// recessed 1 px fuzzy search, functional groups, LTR-isolated keycap chords,
/// 2 px directional start-edge hover/focus rail, and inline key rebinding.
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
  static const String _kEscCombo = 'Esc';

  String? _recordingActionId, _refusal;
  bool _captureHadFocus = false;
  final FocusNode _captureFocus = FocusNode();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  ShortcutSection _section = ShortcutSection.all;
  String _query = '', _indexSignature = '';
  List<_ShortcutItem> _allItems = const [];
  FuzzySearchIndex<_ShortcutItem>? _searchIndex;
  Object? _keycapMeasureKey;
  double _cachedWidestKeycap = 0;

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
    _searchController.dispose();
    _searchFocus.dispose();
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

  void _clearQuery() {
    _searchController.clear();
    setState(() => _query = '');
    _searchFocus.requestFocus();
  }

  List<_ShortcutItem> _ensureItems(BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    final sig = '${l10n.activeLocale}|${ctrl.settings.customShortcutsJson}';
    if (_searchIndex != null && _indexSignature == sig) return _allItems;
    final raw = <_ShortcutItem>[
      for (final spec in ShortcutActionSpec.defaults)
        (
          id: spec.id,
          section: shortcutSectionForAction(spec.id),
          label: l10n.t(spec.labelKey),
          combo: ctrl.shortcutFor(spec.id),
          fixed: false,
        ),
      (
        id: 'escape',
        section: ShortcutSection.window,
        label: l10n.t(L10nKey.shortcutEscape),
        combo: _kEscCombo,
        fixed: true,
      ),
    ];
    final ordered = <_ShortcutItem>[
      for (final sec in const [
        ShortcutSection.navigation,
        ShortcutSection.composer,
        ShortcutSection.conversation,
        ShortcutSection.window,
      ])
        ...raw.where((e) => e.section == sec),
    ];
    _allItems = ordered;
    _indexSignature = sig;
    _searchIndex = FuzzySearchIndex<_ShortcutItem>(
      ordered,
      fieldsOf: (e) => <String>[
        e.label,
        shortcutSectionLabel(l10n, e.section),
        e.combo,
        shortcutChordSearchAliases(e.combo),
      ],
    );
    return ordered;
  }

  double _measureKeycapStripWidth(
    String combo,
    TextStyle style,
    TextDirection dir,
    TextScaler scaler,
  ) {
    if (combo.isEmpty) return 0;
    final keys = formatShortcutCombo(combo).split('+');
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

  static bool _isArrowKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight;

  KeyEventResult _handleKeyCapture(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (_recordingActionId == null) {
      if (key == LogicalKeyboardKey.escape && _query.isNotEmpty) {
        _clearQuery();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.escape) {
      _cancelRecording();
      return KeyEventResult.handled;
    }
    final hw = HardwareKeyboard.instance;
    final bare = !hw.isControlPressed && !hw.isAltPressed && !hw.isMetaPressed;
    if (bare &&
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

  List<Widget> _buildLedgerRows(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<_ShortcutItem> filtered,
    bool stackAll,
  ) {
    if (filtered.isEmpty) {
      return <Widget>[
        FolioEmptyState(
          icon: BistreUiIcon.search,
          title: l10n.t(L10nKey.commonNoMatches),
          actionLabel: l10n.t(L10nKey.settingsClearSearch),
          actionKey: const ValueKey<String>('shortcuts_settings_empty_clear'),
          onAction: _clearQuery,
          announce: true,
          padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
        ),
      ];
    }
    final sectionCounts = shortcutSectionCounts(filtered, (e) => e.section);
    final rows = <Widget>[];
    ShortcutSection? prev;
    for (final item in filtered) {
      final row = _ShortcutLedgerRow(
        key: ValueKey<String>('shortcut_row_${item.id}'),
        item: item,
        query: _query,
        recording: !item.fixed && _recordingActionId == item.id,
        recordHint: _refusal ?? l10n.t(L10nKey.shortcutsRecordHint),
        fixedSubtitle: item.fixed ? l10n.t(L10nKey.shortcutsEscapeFixed) : null,
        stacked: stackAll,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onTap: item.fixed ? null : () => _startRecording(item.id),
      );
      if (item.section != prev) {
        rows.add(
          bistreColumn([
            buildEditorialSectionHeader(
              theme: theme,
              label: shortcutSectionLabel(l10n, item.section),
              count: sectionCounts[item.section] ?? 0,
              showTopDivider: false,
            ),
            const FolioDivider(),
            row,
          ]),
        );
      } else {
        rows.add(row);
      }
      prev = item.section;
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final all = _ensureItems(l10n);
    final counts = shortcutSectionCounts(all, (e) => e.section);
    final filtered = _searchIndex!.search(
      _query,
      where: _section == ShortcutSection.all
          ? null
          : (e) => e.section == _section,
    );
    final placeholder = l10n.t(L10nKey.shortcutsSearchPlaceholder);

    final body = LayoutBuilder(
      builder: (context, constraints) {
        final dir = Directionality.of(context);
        final scaler = MediaQuery.textScalerOf(context);
        final textScale = textScaleOf(context);
        final measureKey = Object.hash(
          dir,
          textScale,
          theme.typography,
          Object.hashAll(<String>[for (final item in all) item.combo]),
        );
        if (_keycapMeasureKey != measureKey) {
          final style = BistreTypography.kbdKey(
            theme.inkPrimary,
            config: theme.typography,
          );
          _cachedWidestKeycap = all
              .map((i) => _measureKeycapStripWidth(i.combo, style, dir, scaler))
              .fold(0.0, (a, b) => a > b ? a : b);
          _keycapMeasureKey = measureKey;
        }
        final rowInnerW = constraints.maxWidth - (BistreSpacing.s16 * 2) - 2;
        final stackAll =
            rowInnerW - _cachedWidestKeycap - 12 < 110.0 * textScale ||
            textScale >= 1.35;
        final stackControls = constraints.maxWidth < 520 || textScale >= 1.3;
        final searchBar = PaletteSearchInput(
          controller: _searchController,
          focusNode: _searchFocus,
          placeholder: placeholder,
          semanticsLabel: placeholder,
          matchCounter: '${filtered.length} / ${all.length}',
          canvasBase: true,
          inputKey: const ValueKey<String>('shortcuts_settings_search'),
          clearKey: const ValueKey<String>('shortcuts_settings_clear'),
          counterKey: const ValueKey<String>('shortcuts_settings_count'),
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onClear: _clearQuery,
          onChanged: (q) => setState(() => _query = q),
          onSubmitted: () {},
        );
        final sectionFilter = buildCompactSectionFilter(
          key: const ValueKey<String>('shortcuts_settings_section_filter'),
          l10n: l10n,
          selected: _section,
          counts: counts,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          fullWidth: stackControls,
          onSelected: (sec) => setState(() => _section = sec),
        );

        return bistreColumn([
          if (stackControls)
            bistreColumn([searchBar, sectionFilter], spacing: BistreSpacing.s8)
          else
            bistreRow(
              [searchBar.exp, sectionFilter],
              spacing: BistreSpacing.s12,
              max: true,
            ),
          BistreSettingsSection(
            anchorKey: 'appearance.shortcuts',
            title: l10n.t(L10nKey.settingsTabShortcuts),
            children: _buildLedgerRows(theme, l10n, filtered, stackAll),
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
}

class _ShortcutLedgerRow extends StatelessWidget {
  const _ShortcutLedgerRow({
    super.key,
    required this.item,
    required this.query,
    required this.recording,
    required this.recordHint,
    required this.stacked,
    required this.reduceMotionOverride,
    this.fixedSubtitle,
    this.onTap,
  });

  final _ShortcutItem item;
  final String query, recordHint;
  final String? fixedSubtitle;
  final bool recording, stacked, reduceMotionOverride;
  final VoidCallback? onTap;

  Widget _rowBody(
    BuildContext context,
    BistreThemeData theme, {
    required bool active,
    required bool highlighted,
    required bool phone,
  }) {
    final label = buildFuzzyHighlightedLabel(
      context: context,
      theme: theme,
      text: item.label,
      query: query,
      isSelected: active,
      singleLine: !stacked,
    );
    final leading = fixedSubtitle != null
        ? bistreColumn([
            label,
            InkText.caption(fixedSubtitle!, color: theme.inkMuted),
          ], start: true)
        : ExcludeSemantics(child: label);
    final trailing = recording
        ? Semantics(
            liveRegion: true,
            child: bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.chip,
              border: theme.reducedEffects
                  ? theme.statusWarn
                  : theme.statusWarn.withValues(
                      alpha: theme.isDark ? 0.45 : 0.35,
                    ),
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: 8,
                vertical: 3,
              ),
              child: SettingsStatusIndicator(
                label: recordHint,
                tone: SettingsStatusTone.warn,
              ),
            ),
          )
        : BistreKeycapGroup(
            combo: item.combo,
            highlighted: highlighted,
            query: query,
            compact: !item.fixed && phone,
            wrap: stacked,
            reduceMotionOverride: reduceMotionOverride,
          );
    final pair = stacked
        ? bistreColumn([leading, trailing], spacing: 6, start: true)
        : bistreRow(
            [leading.exp, if (recording) trailing.flexible else trailing],
            spacing: 12,
            max: true,
          );
    return ColoredBox(
      color: active ? theme.hoverTint : theme.bgElevated,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: !item.fixed && phone ? 48 : 0),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: BistreSpacing.xy(BistreSpacing.s16, 13).pad(pair),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final phone = isPhoneWidth(context);
    if (item.fixed || onTap == null) {
      return _rowBody(
        context,
        theme,
        active: false,
        highlighted: false,
        phone: phone,
      );
    }
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return BistreInteractive(
      semanticsLabel: item.label,
      semanticsValue: recording ? recordHint : item.combo,
      excludeSemantics: !recording,
      insetFocusRing: true,
      focusBorderRadius: 0,
      onTap: onTap,
      builder: (ctx, hovered, focused) {
        final active = recording || hovered || focused;
        return Stack(
          children: [
            _rowBody(
              ctx,
              theme,
              active: active,
              highlighted: hovered || focused,
              phone: phone,
            ),
            if (active)
              PositionedDirectional(
                start: 0,
                top: 0,
                bottom: 0,
                width: 2,
                child: ColoredBox(
                  color: recording || focused
                      ? railColor
                      : railColor.withValues(alpha: 0.72),
                ),
              ),
          ],
        );
      },
    );
  }
}
