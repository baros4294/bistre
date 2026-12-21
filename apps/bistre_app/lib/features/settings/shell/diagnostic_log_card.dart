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

/// Banner shown at the top of a Settings page when navigated via Settings search.
class HighlightedSettingBanner extends StatelessWidget {
  const HighlightedSettingBanner({
    super.key,
    required this.label,
    required this.onDismiss,
  });

  final String label;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.accentBrass.withValues(alpha: theme.isDark ? 0.18 : 0.12),
        border: Border(bottom: BorderSide(color: theme.borderHairline)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 18,
          vertical: 8,
        ),
        child: Row(
          children: [
            BistreIcon(BistreUiIcon.search, size: 14, color: theme.accentBrass),
            const SizedBox(width: 8),
            Expanded(
              child: InkText(
                label,
                role: InkTextRole.labelStrong,
                color: theme.inkPrimary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            BistreIconButton(
              icon: BistreUiIcon.close,
              size: 13,
              dimension: 28,
              semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

/// One page in the phone settings list: tinted icon box, name, summary, chevron.
class MobileSettingsCard extends StatelessWidget {
  const MobileSettingsCard({
    super.key,
    required this.icon,
    required this.label,
    required this.summary,
    required this.matches,
    required this.onTap,
    this.focusNode,
  });

  final BistreUiIcon icon;
  final String label;
  final String summary;
  final List<String> matches;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Semantics(
      hint: summary,
      child: PressFeedback(
        pressScale: kRowPressScale,
        hoverScale: 1,
        child: PressableArea(
          label: label,
          focusNode: focusNode,
          borderRadius: BistreRadius.surface,
          onPressed: onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: theme.bgElevated,
              borderRadius: BistreRadius.surface,
              border: Border.all(color: theme.borderHairline),
            ),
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
                          color: theme.accentBrass.withValues(alpha: 0.45),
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
                        ExcludeSemantics(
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
                        BistreLiveStatus(
                          announcement: matches.join(', '),
                          debounce: BistreLiveStatus.defaultDebounce,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              for (final m in matches)
                                InkText(
                                  m,
                                  role: InkTextRole.captionMeta,
                                  color: theme.accentBrass,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                            ],
                          ),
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
                    for (final (key, fn)
                        in <(L10nKey, Future<void> Function())>[
                          (L10nKey.settingsStorageRefreshFiles, _refresh),
                          (L10nKey.settingsStorageAppLogClear, _clear),
                        ])
                      EngravedButton(
                        label: l10n.t(key),
                        compact: true,
                        onPressed: _loading ? null : () => unawaited(fn()),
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
