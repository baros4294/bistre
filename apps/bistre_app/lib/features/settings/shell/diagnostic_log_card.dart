import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/smooth_scroll.dart';
import '../../../design/overlays/bistre_selection_controls.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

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
                    child: SmoothScrollable(
                      builder: (_, scroll) => SingleChildScrollView(
                        controller: scroll,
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
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsStorageAppLogClear),
                      compact: true,
                      onPressed: _loading ? null : () => unawaited(_clear()),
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
