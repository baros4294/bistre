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

part 'shortcuts_ledger_row.dart';

/// Settings > General > Shortcuts: hairline-ruled archival ledger with rebinding.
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
  List<ShortcutLedgerItem> _allItems = const [];
  FuzzySearchIndex<ShortcutLedgerItem>? _searchIndex;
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

  List<ShortcutLedgerItem> _ensureItems(BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    final sig = '${l10n.activeLocale}|${ctrl.settings.customShortcutsJson}';
    if (_searchIndex != null && _indexSignature == sig) return _allItems;
    final ordered = <ShortcutLedgerItem>[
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
    ]..sort((a, b) => a.section.index.compareTo(b.section.index));
    _allItems = ordered;
    _indexSignature = sig;
    _searchIndex = FuzzySearchIndex<ShortcutLedgerItem>(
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
    const arrows = <LogicalKeyboardKey>[
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
    ];
    if (bare &&
        (key == LogicalKeyboardKey.tab ||
            (!hw.isShiftPressed && arrows.contains(key)))) {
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
    List<ShortcutLedgerItem> filtered,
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
      final row = ShortcutLedgerRow(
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
      rows.add(
        item.section == prev
            ? row
            : bistreColumn([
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
          var widest = 0.0;
          for (final i in all) {
            final w = measureShortcutKeycapStripWidth(
              i.combo,
              style,
              dir,
              scaler,
            );
            if (w > widest) widest = w;
          }
          _cachedWidestKeycap = widest;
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
