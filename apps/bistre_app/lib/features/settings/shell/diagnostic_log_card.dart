import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_search_registry.dart';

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
  final String label;
  final String summary;
  final List<SettingsSearchMatch> matches;
  final VoidCallback onTap;
  final ValueChanged<SettingsSearchMatch> onMatchTap;
  final FocusNode? focusNode;
  final bool expanded;
  final VoidCallback? onToggleExpanded;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hasOverflow = matches.length > kSettingsSearchCollapsedLimit;
    final visibleMatches = expanded || !hasOverflow
        ? matches
        : matches.take(kSettingsSearchCollapsedLimit).toList(growable: false);
    final hiddenCount = matches.length - kSettingsSearchCollapsedLimit;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgElevated,
        borderRadius: BistreRadius.surface,
        border: Border.all(color: theme.borderHairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            hint: summary,
            child: PressFeedback(
              pressScale: kRowPressScale,
              hoverScale: 1,
              child: PressableArea(
                label: label,
                focusNode: focusNode,
                borderRadius: BistreRadius.surface,
                onPressed: onTap,
                child: ExcludeSemantics(
                  child: Padding(
                    padding: const EdgeInsetsDirectional.symmetric(
                      horizontal: 14,
                      vertical: 13,
                    ),
                    child: Row(
                      children: [
                        SizedBox.square(
                          dimension: 36,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: theme.accentBrass.withValues(alpha: 0.14),
                              borderRadius: BistreRadius.control,
                              border: Border.all(
                                color: theme.accentBrass.withValues(
                                  alpha: 0.45,
                                ),
                              ),
                            ),
                            child: Center(
                              child: BistreIcon(
                                icon,
                                size: 18,
                                color: theme.accentBrass,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: BistreSpacing.s12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              InkText(label, role: InkTextRole.labelStrong),
                              const SizedBox(height: 2),
                              InkText(
                                summary,
                                role: InkTextRole.captionMeta,
                                color: theme.inkSecondary,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        BistreIcon(
                          BistreUiIcon.chevronEnd,
                          size: 16,
                          color: theme.inkMuted,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (visibleMatches.isNotEmpty)
            BistreLiveStatus(
              announcement: matches.map((m) => m.label).join(', '),
              debounce: BistreLiveStatus.defaultDebounce,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(14, 0, 14, 12),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final match in visibleMatches)
                      _MobileMatchChip(
                        label: match.label,
                        onPressed: () => onMatchTap(match),
                      ),
                    if (hasOverflow && onToggleExpanded != null)
                      _MobileMatchChip(
                        label: expanded
                            ? l10n.t(L10nKey.settingsSearchShowLess)
                            : l10n.t(
                                L10nKey.settingsSearchShowMore,
                                <String, Object?>{'count': hiddenCount},
                              ),
                        muted: true,
                        onPressed: onToggleExpanded!,
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MobileMatchChip extends StatelessWidget {
  const _MobileMatchChip({
    required this.label,
    required this.onPressed,
    this.muted = false,
  });

  final String label;
  final VoidCallback onPressed;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return PressFeedback(
      pressScale: kRowPressScale,
      hoverScale: 1,
      child: PressableArea(
        label: label,
        borderRadius: BistreRadius.chip,
        onPressed: onPressed,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: muted
                ? theme.bgSurface
                : theme.accentBrass.withValues(
                    alpha: theme.isDark ? 0.16 : 0.1,
                  ),
            borderRadius: BistreRadius.chip,
            border: Border.all(
              color: muted
                  ? theme.borderHairline
                  : theme.accentBrass.withValues(alpha: 0.35),
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: 9,
              vertical: 5,
            ),
            child: InkText(
              label,
              role: InkTextRole.captionMeta,
              color: muted ? theme.inkSecondary : theme.accentBrass,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
    );
  }
}

/// Secret-redacted in-memory app log row inside Settings > Updates & Storage:
/// one-tap Copy log for bug reports, plus a collapsible monospace preview and Clear action.
class DiagnosticLogCard extends StatefulWidget {
  const DiagnosticLogCard({super.key, required this.controller});

  final FolioController controller;

  @override
  State<DiagnosticLogCard> createState() => _DiagnosticLogCardState();
}

class _DiagnosticLogCardState extends State<DiagnosticLogCard> {
  final BistreSelectionControls _selection = BistreSelectionControls();
  bool _expanded = false;
  bool _loading = false;
  String _logText = '';

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _maybeExpandForSearch(fromInit: true);
  }

  @override
  void didUpdateWidget(covariant DiagnosticLogCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    _maybeExpandForSearch();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    _maybeExpandForSearch();
  }

  void _maybeExpandForSearch({bool fromInit = false}) {
    if (widget.controller.prefs.pendingSettingsDisclosureId !=
        SettingsDisclosureIds.diagnosticLog) {
      return;
    }
    if (!_expanded) {
      if (fromInit) {
        _expanded = true;
      } else {
        setState(() => _expanded = true);
      }
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final report = await widget.controller.buildDebugLogReport();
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
    await widget.controller.copyDebugLog();
    if (_expanded && mounted) await _refresh();
  }

  Future<void> _clear() async {
    await widget.controller.clearDebugLog();
    if (mounted) await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        BistreSettingRow(
          anchorKey: 'updates.diagnostic_log',
          label: l10n.t(L10nKey.settingsStorageAppLogTitle),
          description: l10n.t(L10nKey.settingsStorageAppLogHint),
          trailing: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              EngravedButton(
                label: l10n.t(L10nKey.settingsStorageAppLogCopy),
                compact: true,
                leading: BistreIcon(
                  BistreUiIcon.copy,
                  size: 13,
                  color: theme.inkSecondary,
                ),
                onPressed: () => unawaited(_copy()),
              ),
              EngravedButton(
                label: l10n.t(
                  _expanded
                      ? L10nKey.settingsStorageAppLogHide
                      : L10nKey.settingsStorageAppLogShow,
                ),
                compact: true,
                expanded: _expanded,
                onPressed: () => unawaited(_toggle()),
              ),
            ],
          ),
        ),
        DisclosureReveal(
          open: _expanded,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              BistreSpacing.s16,
              0,
              BistreSpacing.s16,
              14,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                FolioSurface(
                  borderRadius: 8,
                  padding: const EdgeInsetsDirectional.all(10),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: SingleChildScrollView(
                      child: SelectableRegion(
                        selectionControls: _selection,
                        contextMenuBuilder: buildBistreSelectableContextMenu,
                        child: InkText(
                          _logText,
                          role: InkTextRole.codeBlock,
                          color: theme.inkSecondary,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageRefreshFiles),
                      compact: true,
                      onPressed: _loading ? null : () => unawaited(_refresh()),
                    ),
                    BistreSettingAnchor(
                      anchorKey: 'updates.diagnostic_log_clear',
                      borderRadius: BistreRadius.control,
                      child: EngravedButton(
                        label: l10n.t(L10nKey.settingsStorageAppLogClear),
                        compact: true,
                        onPressed: _loading ? null : () => unawaited(_clear()),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
