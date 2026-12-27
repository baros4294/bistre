import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/folio_loading_shimmer.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart' show SettingsControllerListenerMixin;
import '../shared/settings_ledger_widgets.dart';
import '../shared/settings_search.dart';

/// One page in the phone settings list: tinted icon box, name, summary, chevron,
/// plus individually tappable matched setting chips when searching.
class MobileSettingsCard extends StatelessWidget {
  const MobileSettingsCard({
    super.key,
    required this.icon,
    required this.label,
    required this.summary,
    required this.matches,
    required this.onTap,
    required this.onMatchTap,
    this.focusNode,
    this.expanded = false,
    this.onToggleExpanded,
  });

  final BistreUiIcon icon;
  final String label, summary;
  final List<SettingsSearchMatch> matches;
  final VoidCallback onTap;
  final ValueChanged<SettingsSearchMatch> onMatchTap;
  final FocusNode? focusNode;
  final bool expanded;
  final VoidCallback? onToggleExpanded;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final hasOverflow = matches.length > kSettingsSearchCollapsedLimit;
    final visibleMatches = expanded || !hasOverflow
        ? matches
        : matches.take(kSettingsSearchCollapsedLimit).toList(growable: false);

    return bistreColumn([
      Semantics(
        hint: summary,
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: PressableArea(
            label: label,
            focusNode: focusNode,
            borderRadius: BistreRadius.card,
            onPressed: onTap,
            child: BistreSpacing.xy(6, 13).pad(
              bistreRow([
                SizedBox.square(
                  dimension: 34,
                  child: bistrePanel(
                    theme.reducedEffects
                        ? theme.bgSurface
                        : Color.alphaBlend(
                            theme.accentBrass.withValues(
                              alpha: theme.isDark ? 0.14 : 0.08,
                            ),
                            theme.bgSurface,
                          ),
                    radius: BistreRadius.control,
                    border: theme.reducedEffects ? theme.borderControl : null,
                    child: icon.glyph(17, theme.accentBrass).centered,
                  ),
                ),
                const SizedBox(width: BistreSpacing.s12),
                bistreColumn(
                  [
                    InkText.label(label),
                    InkText.caption(
                      summary,
                      color: theme.inkSecondary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                  spacing: 2,
                  start: true,
                ).exp,
                const SizedBox(width: 10),
                BistreUiIcon.chevronEnd.glyph(16, theme.inkMuted),
              ], max: true),
            ),
          ),
        ),
      ),
      if (visibleMatches.isNotEmpty)
        BistreLiveStatus(
          excludeSemantics: false,
          announcement: matches.map((m) => m.label).join(', '),
          debounce: BistreLiveStatus.defaultDebounce,
          child: BistreSpacing.steb(52, 0, 6, 10).pad(
            bistreColumn([
              for (var i = 0; i < visibleMatches.length; i++) ...[
                const FolioDivider(),
                _mobileMatchRow(
                  theme,
                  visibleMatches[i].label,
                  () => onMatchTap(visibleMatches[i]),
                ),
              ],
              if (hasOverflow && onToggleExpanded != null) ...[
                const FolioDivider(),
                _mobileMatchRow(
                  theme,
                  settingsSearchOverflowLabel(
                    l10n,
                    matches.length,
                    expanded: expanded,
                  ),
                  onToggleExpanded!,
                  muted: true,
                  expanded: expanded,
                ),
              ],
            ]),
          ),
        ),
    ]);
  }
}

Widget _mobileMatchRow(
  BistreThemeData theme,
  String label,
  VoidCallback onPressed, {
  bool muted = false,
  bool? expanded,
}) => PressFeedback(
  pressScale: kRowPressScale,
  hoverScale: 1,
  child: PressableArea(
    label: label,
    expanded: expanded,
    onPressed: onPressed,
    child: BistreSpacing.xy(4, 7).pad(
      bistreRow(
        [
          InkText.caption(
            label,
            color: muted ? theme.inkSecondary : theme.accentBrass,
            singleLine: true,
          ).exp,
          if (!muted) BistreUiIcon.chevronEnd.glyph(13, theme.inkMuted),
        ],
        spacing: 6,
        max: true,
      ),
    ),
  ),
);

/// Secret-redacted in-memory app log row inside Settings > Updates:
/// one-tap Copy log for bug reports, plus a collapsible monospace preview and Clear action.
class DiagnosticLogCard extends StatefulWidget {
  const DiagnosticLogCard({super.key, required this.controller});

  final FolioController controller;

  @override
  State<DiagnosticLogCard> createState() => _DiagnosticLogCardState();
}

class _DiagnosticLogCardState extends State<DiagnosticLogCard>
    with SettingsControllerListenerMixin<DiagnosticLogCard> {
  bool _expanded = false, _loading = false;
  String _logText = '';

  @override
  Listenable get listenedController => widget.controller;
  @override
  void onListenedControllerChanged() {
    if (mounted) _maybeExpandForSearch();
  }

  @override
  void initState() {
    super.initState();
    _maybeExpandForSearch(fromInit: true);
  }

  @override
  void didUpdateWidget(covariant DiagnosticLogCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _maybeExpandForSearch();
  }

  void _maybeExpandForSearch({bool fromInit = false}) {
    if (widget.controller.prefs.pendingSettingsDisclosureId !=
            SettingsDisclosureIds.diagnosticLog ||
        _expanded)
      return;
    fromInit ? _expanded = true : setState(() => _expanded = true);
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final report = await widget.controller.sessionOpsController
          .buildDebugLogReport();
      if (!mounted) return;
      setState(() => _logText = report);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggle() async {
    final next = !_expanded;
    setState(() => _expanded = next);
    if (next) await _refresh();
  }

  Future<void> _copy() async {
    await widget.controller.sessionOpsController.copyDebugLog();
    if (_expanded && mounted) await _refresh();
  }

  Future<void> _clear() async {
    await widget.controller.sessionOpsController.clearDebugLog();
    if (mounted) await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    return bistreColumn([
      BistreSettingRow(
        anchorKey: 'updates.diagnostic_log',
        label: l10n.t(L10nKey.settingsStorageAppLogTitle),
        description: l10n.t(L10nKey.settingsStorageAppLogHint),
        trailing: bistreWrap([
          SettingsQuietActionButton(
            key: const Key('diagnostic_log_copy_btn'),
            label: l10n.t(L10nKey.settingsStorageAppLogCopy),
            confirmedLabel: l10n.t(L10nKey.chatActionCopied),
            icon: BistreUiIcon.copy,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            onPressed: _copy,
          ),
          EngravedButton(
            label: l10n.t(
              _expanded
                  ? L10nKey.settingsStorageAppLogHide
                  : L10nKey.settingsStorageAppLogShow,
            ),
            compact: true,
            borderless: true,
            quiet: true,
            expanded: _expanded,
            trailing: VSyncDisclosureChevron(
              open: _expanded,
              vertical: true,
              color: theme.inkMuted,
              reduceMotionOverride: ctrl.reduceMotionOverride,
            ),
            onPressed: () => unawaited(_toggle()),
          ),
        ], spacing: 4),
      ),
      DisclosureReveal(
        open: _expanded,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: BistreSpacing.steb(BistreSpacing.s16, 0, BistreSpacing.s16, 14)
            .pad(
              bistreColumn([
                const FolioDivider(),
                if (_loading)
                  LiveHairlineActivityRule(
                    color: theme.accentBrass,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                  ),
                SettingsRubricRow(
                  rubricKey: const Key('diagnostic_log_rubric'),
                  rubricColor: theme.accentBrass,
                  child: _loading && _logText.isEmpty
                      ? FolioLoadingShimmer(
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                        )
                      : SingleChildScrollView(
                          child: Directionality(
                            textDirection: TextDirection.ltr,
                            child: BistreSelectableRegion(
                              child: InkText(
                                _logText,
                                role: InkTextRole.codeBlock,
                                color: theme.inkSecondary,
                              ),
                            ),
                          ),
                        ).constrain(maxHeight: 240),
                ),
                const FolioDivider(),
                bistreWrap([
                  SettingsQuietActionButton(
                    label: l10n.t(L10nKey.settingsStorageRefreshFiles),
                    icon: BistreUiIcon.refresh,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    onPressed: _loading ? null : _refresh,
                  ),
                  BistreSettingAnchor(
                    anchorKey: 'updates.diagnostic_log_clear',
                    borderRadius: BistreRadius.control,
                    child: BistreTwoPressConfirmButton.labeled(
                      key: const Key('diagnostic_log_clear_btn'),
                      label: l10n.t(L10nKey.settingsStorageAppLogClear),
                      confirmLabel: l10n.t(
                        L10nKey.settingsAgentShellAllowlistClearConfirm,
                      ),
                      confirmSemanticsLabel: l10n.t(
                        L10nKey.settingsStorageAppLogClearConfirm,
                      ),
                      enabled: !_loading,
                      onConfirmed: () => unawaited(_clear()),
                    ),
                  ),
                ], spacing: 6),
              ], spacing: 6),
            ),
      ),
    ]);
  }
}
