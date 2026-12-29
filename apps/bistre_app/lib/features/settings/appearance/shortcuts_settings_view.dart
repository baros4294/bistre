import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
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
    } else if (_captureHadFocus && _recordingActionId != null) {
      _cancelRecording();
    }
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
      if (!mounted) return;
      _captureFocus.requestFocus();
      if (_captureFocus.hasFocus) _captureHadFocus = true;
    });
  }

  void _cancelRecording() {
    _captureHadFocus = false;
    setState(() {
      _recordingActionId = null;
      _refusal = null;
    });
  }

  void _resetRow(String id) {
    _cancelRecording();
    final def = ShortcutActionSpec.defaults
        .firstWhere((s) => s.id == id)
        .defaultCombo;
    unawaited(widget.controller.setShortcutBinding(id, def));
  }

  void _clearQuery() {
    _searchController.clear();
    setState(() {
      if (_query.isEmpty) _section = ShortcutSection.all;
      _query = '';
    });
    _searchFocus.requestFocus();
  }

  List<ShortcutLedgerItem> _ensureItems(BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    final sig = '${l10n.activeLocale}|${ctrl.settings.customShortcutsJson}';
    if (_searchIndex != null && _indexSignature == sig) return _allItems;
    final ordered = <ShortcutLedgerItem>[
      for (final s in ShortcutActionSpec.defaults)
        (
          id: s.id,
          section: shortcutSectionForAction(s.id),
          label: l10n.t(s.labelKey),
          combo: ctrl.shortcutFor(s.id),
          isCustom: !ShortcutCombo.same(ctrl.shortcutFor(s.id), s.defaultCombo),
          fixed: false,
        ),
      (
        id: 'escape',
        section: ShortcutSection.window,
        label: l10n.t(L10nKey.shortcutEscape),
        combo: _kEscCombo,
        isCustom: false,
        fixed: true,
      ),
    ]..sort((a, b) => a.section.index.compareTo(b.section.index));
    _allItems = ordered;
    _indexSignature = sig;
    _searchIndex = FuzzySearchIndex<ShortcutLedgerItem>(
      ordered,
      fieldsOf: (e) => [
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
    final isNavArrow =
        !hw.isShiftPressed &&
        (key == LogicalKeyboardKey.arrowUp ||
            key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.arrowRight);
    if (bare && (key == LogicalKeyboardKey.tab || isNavArrow)) {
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
    L10nKey? takenBy;
    if (combo != null) {
      for (final s in ShortcutActionSpec.defaults) {
        if (s.id != targetId &&
            ShortcutCombo.same(ctrl.shortcutFor(s.id), combo)) {
          takenBy = s.labelKey;
          break;
        }
      }
    }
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
      final isRecording = !item.fixed && _recordingActionId == item.id;
      final row = ShortcutLedgerRow(
        key: ValueKey<String>('shortcut_row_${item.id}'),
        item: item,
        l10n: l10n,
        query: _query,
        recording: isRecording,
        refusal: isRecording ? _refusal : null,
        stacked: stackAll,
        reduceMotionOverride: widget.controller.reduceMotionOverride,
        onTap: item.fixed ? null : () => _startRecording(item.id),
        onCancel: isRecording ? _cancelRecording : null,
        onReset: item.isCustom ? () => _resetRow(item.id) : null,
      );
      rows.add(
        item.section == prev
            ? row
            : bistreColumn([
                ColoredBox(
                  color: theme.bgSurface,
                  child: buildEditorialSectionHeader(
                    theme: theme,
                    label: shortcutSectionLabel(l10n, item.section),
                    count: sectionCounts[item.section] ?? 0,
                    showTopDivider: false,
                  ),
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
        final measureKey = Object.hash(dir, textScale, theme.typography, all);
        if (_keycapMeasureKey != measureKey) {
          final style = BistreTypography.kbdKey(
            theme.inkPrimary,
            config: theme.typography,
          );
          _cachedWidestKeycap = all.fold(0.0, (best, i) {
            final w =
                measureShortcutKeycapStripWidth(i.combo, style, dir, scaler) +
                (i.isCustom ? 32.0 : 0.0);
            return w > best ? w : best;
          });
          _keycapMeasureKey = measureKey;
        }
        final stackAll =
            constraints.maxWidth - 46 - _cachedWidestKeycap < 110 * textScale ||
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
        final controls = stackControls
            ? bistreColumn([
                searchBar,
                sectionFilter,
              ], spacing: BistreSpacing.s8)
            : bistreRow(
                [searchBar.exp, sectionFilter],
                spacing: BistreSpacing.s12,
                max: true,
              );
        return bistreColumn([
          controls,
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
