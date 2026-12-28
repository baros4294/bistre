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
import '../../shell/chrome/search_vector_glyphs.dart';
import '../../shell/chrome/shortcut_combo.dart';
import '../../shell/chrome/shortcuts_overlay_parts.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_editorial_surface.dart';
import '../shared/settings_helpers.dart' show settingsScrollPage;

@immutable
class _SettingsShortcutItem {
  const _SettingsShortcutItem({
    required this.id,
    required this.section,
    required this.label,
    required this.combo,
    this.fixed = false,
  });

  final String id;
  final ShortcutSection section;
  final String label;
  final String combo;
  final bool fixed;
}

/// Settings > General > Shortcuts: wide hairline-ruled archival ledger with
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

  String? _recordingActionId;
  String? _refusal;
  bool _captureHadFocus = false;
  final FocusNode _captureFocus = FocusNode();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  ShortcutSection _section = ShortcutSection.all;
  String _query = '';
  String _indexSignature = '';
  List<_SettingsShortcutItem> _allItems = const [];
  FuzzySearchIndex<_SettingsShortcutItem>? _searchIndex;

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

  List<_SettingsShortcutItem> _ensureItems(BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    final sig = '${l10n.activeLocale}|${ctrl.settings.customShortcutsJson}';
    if (_searchIndex != null && _indexSignature == sig) return _allItems;
    final raw = <_SettingsShortcutItem>[
      for (final spec in ShortcutActionSpec.defaults)
        _SettingsShortcutItem(
          id: spec.id,
          section: shortcutSectionForAction(spec.id),
          label: l10n.t(spec.labelKey),
          combo: ctrl.shortcutFor(spec.id),
        ),
      _SettingsShortcutItem(
        id: 'escape',
        section: ShortcutSection.window,
        label: l10n.t(L10nKey.shortcutEscape),
        combo: _kEscCombo,
        fixed: true,
      ),
    ];
    final ordered = <_SettingsShortcutItem>[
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
    _searchIndex = FuzzySearchIndex<_SettingsShortcutItem>(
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

  Widget _buildSearchBar(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required int matchedCount,
    required int totalCount,
  }) {
    final placeholder = l10n.t(L10nKey.shortcutsSearchPlaceholder);
    return ListenableBuilder(
      listenable: _searchFocus,
      builder: (_, child) {
        final focused = _searchFocus.hasFocus;
        final fill = theme.reducedEffects
            ? theme.bgSurface
            : theme.recessedSurfaceOn(
                theme.bgCanvas,
                lightDepth: focused ? 0.025 : 0.04,
                darkDepth: focused ? 0.16 : 0.24,
              );
        final border = focused
            ? (theme.reducedEffects ? theme.borderControl : theme.accentBrass)
            : (theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline);
        return EaseDecoration(
          decoration: bistreBox(
            color: fill,
            radius: BistreRadius.control,
            borderColor: border,
            borderWidth: focused && theme.reducedEffects ? 1.5 : 1.0,
          ),
          child: child!,
        );
      },
      child: BistreSpacing.xy(12, 8).pad(
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 28),
          child: bistreRow([
            ListenableBuilder(
              listenable: Listenable.merge([_searchFocus, _searchController]),
              builder: (_, _) => SearchLensGlyph(
                active:
                    _searchController.text.isNotEmpty || _searchFocus.hasFocus,
                size: 16,
                reduceMotionOverride: widget.controller.reduceMotionOverride,
              ),
            ),
            const SizedBox(width: 10),
            QuillInput(
              key: const ValueKey<String>('shortcuts_settings_search'),
              controller: _searchController,
              focusNode: _searchFocus,
              placeholder: placeholder,
              semanticsLabel: placeholder,
              maxLines: 1,
              submitOnEnter: false,
              frameless: true,
              showFocusBorder: false,
              onChanged: (q) => setState(() => _query = q),
              onSubmitted: () {},
            ).exp,
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _searchController,
              builder: (_, val, _) => val.text.isEmpty
                  ? const SizedBox.shrink()
                  : BistreIconButton(
                      key: const ValueKey<String>('shortcuts_settings_clear'),
                      iconBuilder: (c) => SearchClearGlyph(color: c),
                      dimension: 26,
                      semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                      onPressed: _clearQuery,
                    ),
            ),
            const SizedBox(width: 8),
            InkText.caption(
              '$matchedCount / $totalCount',
              key: const ValueKey<String>('shortcuts_settings_count'),
              color: theme.inkMuted,
              tabularFigures: true,
              textDirection: TextDirection.ltr,
              singleLine: true,
            ),
          ], max: true),
        ),
      ),
    );
  }

  List<Widget> _buildLedgerRows(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<_SettingsShortcutItem> filtered,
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
    final sectionCounts = <ShortcutSection, int>{};
    for (final item in filtered) {
      sectionCounts[item.section] = (sectionCounts[item.section] ?? 0) + 1;
    }
    final rows = <Widget>[];
    ShortcutSection? prevSection;
    for (final item in filtered) {
      final showHeader = item.section != prevSection;
      final sectionRow = item.fixed
          ? _buildFixedEscapeRow(context, theme, l10n, item, stacked: stackAll)
          : _buildEditableRow(
              context,
              theme,
              item,
              recording: _recordingActionId == item.id,
              recordHint: _refusal ?? l10n.t(L10nKey.shortcutsRecordHint),
              stacked: stackAll,
              onTap: () => _startRecording(item.id),
            );
      if (showHeader) {
        rows.add(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              buildEditorialSectionHeader(
                theme: theme,
                label: shortcutSectionLabel(l10n, item.section),
                count: sectionCounts[item.section] ?? 0,
                showTopDivider: false,
              ),
              const FolioDivider(),
              sectionRow,
            ],
          ),
        );
      } else {
        rows.add(sectionRow);
      }
      prevSection = item.section;
    }
    return rows;
  }

  Map<ShortcutSection, int> _sectionCounts(List<_SettingsShortcutItem> items) {
    final counts = <ShortcutSection, int>{
      for (final s in ShortcutSection.values) s: 0,
    };
    counts[ShortcutSection.all] = items.length;
    for (final item in items) {
      counts[item.section] = (counts[item.section] ?? 0) + 1;
    }
    return counts;
  }

  Widget _buildEditableRow(
    BuildContext context,
    BistreThemeData theme,
    _SettingsShortcutItem item, {
    required bool recording,
    required String recordHint,
    required bool stacked,
    required VoidCallback onTap,
  }) {
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final phone = isPhoneWidth(context);
    return BistreInteractive(
      key: ValueKey<String>('shortcut_row_${item.id}'),
      semanticsLabel: item.label,
      semanticsValue: recording ? recordHint : item.combo,
      excludeSemantics: !recording,
      insetFocusRing: true,
      focusBorderRadius: 0,
      onTap: onTap,
      builder: (ctx, hovered, focused) {
        final active = recording || hovered || focused;
        final trailing = recording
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
            : BistreKeycapGroup(
                combo: item.combo,
                highlighted: hovered || focused,
                query: _query,
                compact: phone,
                wrap: stacked,
                reduceMotionOverride: widget.controller.reduceMotionOverride,
              );
        return Stack(
          children: [
            ColoredBox(
              color: active ? theme.hoverTint : theme.bgElevated,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: phone ? 48 : 0),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: BistreSpacing.xy(BistreSpacing.s16, 13).pad(
                    _pairLayout(
                      stacked: stacked,
                      leading: ExcludeSemantics(
                        child: buildFuzzyHighlightedLabel(
                          context: ctx,
                          theme: theme,
                          text: item.label,
                          query: _query,
                          isSelected: active,
                          singleLine: !stacked,
                        ),
                      ),
                      trailing: trailing,
                      flexTrailing: recording,
                    ),
                  ),
                ),
              ),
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

  Widget _buildFixedEscapeRow(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    _SettingsShortcutItem item, {
    required bool stacked,
  }) => ColoredBox(
    key: const ValueKey<String>('shortcut_row_escape'),
    color: theme.bgElevated,
    child: BistreSpacing.xy(BistreSpacing.s16, 13).pad(
      _pairLayout(
        stacked: stacked,
        leading: bistreColumn([
          buildFuzzyHighlightedLabel(
            context: context,
            theme: theme,
            text: item.label,
            query: _query,
            isSelected: false,
            singleLine: !stacked,
          ),
          InkText.caption(
            l10n.t(L10nKey.shortcutsEscapeFixed),
            color: theme.inkMuted,
          ),
        ], start: true),
        trailing: BistreKeycapGroup(
          combo: item.combo,
          query: _query,
          compact: false,
          wrap: stacked,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        ),
      ),
    ),
  );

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
    final all = _ensureItems(l10n);
    final counts = _sectionCounts(all);
    final filtered = _searchIndex!.search(
      _query,
      where: _section == ShortcutSection.all
          ? null
          : (e) => e.section == _section,
    );

    final body = LayoutBuilder(
      builder: (context, constraints) {
        final textDirection = Directionality.of(context);
        final scaler = MediaQuery.textScalerOf(context);
        final textScale = textScaleOf(context);
        final measureKey = Object.hash(
          textDirection,
          textScale,
          theme.typography,
          Object.hashAll(<String>[for (final item in all) item.combo]),
        );
        if (_keycapMeasureKey != measureKey) {
          final keyStyle = BistreTypography.kbdKey(
            theme.inkPrimary,
            config: theme.typography,
          );
          _cachedWidestKeycap = all
              .map(
                (i) => _measureKeycapStripWidth(
                  i.combo,
                  keyStyle,
                  textDirection,
                  scaler,
                ),
              )
              .fold(0.0, (a, b) => a > b ? a : b);
          _keycapMeasureKey = measureKey;
        }
        final rowInnerWidth =
            constraints.maxWidth - (BistreSpacing.s16 * 2) - 2;
        final stackAll =
            rowInnerWidth - _cachedWidestKeycap - 12 < 110.0 * textScale ||
            textScale >= 1.35;
        final stackControls = constraints.maxWidth < 520 || textScale >= 1.3;
        final searchBar = _buildSearchBar(
          theme,
          l10n,
          matchedCount: filtered.length,
          totalCount: all.length,
        );
        final sectionFilter = buildCompactSectionFilter(
          key: const ValueKey<String>('shortcuts_settings_section_filter'),
          l10n: l10n,
          selected: _section,
          counts: counts,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onSelected: (sec) => setState(() => _section = sec),
        );

        return bistreColumn([
          if (stackControls)
            bistreColumn([searchBar, sectionFilter], spacing: BistreSpacing.s8)
          else
            bistreRow(
              [searchBar.exp, SizedBox(width: 210, child: sectionFilter)],
              spacing: BistreSpacing.s12,
              max: true,
            ),
          BistreSettingsSection(
            anchorKey: 'appearance.shortcuts',
            title: l10n.t(L10nKey.settingsTabShortcuts),
            children: _buildLedgerRows(
              context,
              theme,
              l10n,
              filtered,
              stackAll,
            ),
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
