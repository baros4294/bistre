import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/crash_recorder.dart';
import '../../../platform/desktop_host.dart';

/// Full-page startup recovery surface shown when [FolioController.bootstrap] fails.
/// Operates without an initialized Rust engine, reading [bootDataDir] directly.
class BootFailedPage extends StatefulWidget {
  const BootFailedPage({
    super.key,
    required this.onRetry,
    this.diagnosticKey,
    this.diagnosticDetail,
    this.bootDataDir,
    this.isDesktopOverride,
  });

  static const String supportUrl = 'https://github.com/baros4294/bistre/issues';

  final VoidCallback onRetry;
  final String? diagnosticKey;
  final String? diagnosticDetail;
  final String? bootDataDir;
  final bool? isDesktopOverride;

  /// Builds a secret-redacted startup diagnostic report without touching the Rust engine.
  static String buildDiagnosticReport({
    String? diagnosticKey,
    String? diagnosticDetail,
    String? bootDataDir,
  }) {
    final key = (diagnosticKey ?? '').trim();
    final detail = (diagnosticDetail ?? '').trim();
    final dir = (bootDataDir ?? '').trim();
    final hasDir = dir.isNotEmpty && dir != 'memory';
    final crash = hasDir ? CrashRecorder.peekCrashReport(dir) : null;
    return CrashRecorder.redactSecrets(
      <String>[
        'Bistre boot failure diagnostics',
        'diagnostic=${key.isEmpty ? 'boot.failed' : key}',
        'platform=${Platform.operatingSystem}',
        if (detail.isNotEmpty) 'detail=$detail',
        if (hasDir) 'data_dir=$dir',
        if (crash != null && crash.isNotEmpty) ...<String>['', crash],
      ].join('\n'),
    );
  }

  @override
  State<BootFailedPage> createState() => _BootFailedPageState();
}

class _BootFailedPageState extends State<BootFailedPage> {
  bool _copied = false;

  Future<void> _copyDetails() async {
    await Clipboard.setData(
      ClipboardData(
        text: BootFailedPage.buildDiagnosticReport(
          diagnosticKey: widget.diagnosticKey,
          diagnosticDetail: widget.diagnosticDetail,
          bootDataDir: widget.bootDataDir,
        ),
      ),
    );
    if (mounted) setState(() => _copied = true);
  }

  Widget _buildActions(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String? dataDir,
  ) {
    Widget icon(BistreUiIcon i) =>
        BistreIcon(i, size: 13, color: theme.inkSecondary);
    return Wrap(
      spacing: BistreSpacing.s8,
      runSpacing: BistreSpacing.s8,
      alignment: WrapAlignment.center,
      children: [
        EngravedButton(
          label: l10n.t(L10nKey.bootTryAgain),
          primary: true,
          onPressed: widget.onRetry,
        ),
        EngravedButton(
          label: l10n.t(_copied ? L10nKey.bootCopied : L10nKey.bootCopyDetails),
          leading: icon(_copied ? BistreUiIcon.check : BistreUiIcon.copy),
          onPressed: () => unawaited(_copyDetails()),
        ),
        if (dataDir != null)
          EngravedButton(
            label: l10n.t(L10nKey.bootOpenDataFolder),
            leading: icon(BistreUiIcon.folder),
            onPressed: () => unawaited(BistreDesktopHost.openFolder(dataDir)),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final diagKey = widget.diagnosticKey ?? '';
    final detail = diagKey.isNotEmpty && diagKey != L10nKey.bootFailed.key
        ? (l10n.hasKey(diagKey) ? l10n.tRawKey(diagKey) : diagKey)
        : null;
    final isDesktop =
        widget.isDesktopOverride ??
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    final dir = widget.bootDataDir?.trim() ?? '';
    final dataDir = isDesktop && dir.isNotEmpty && dir != 'memory' ? dir : null;

    return ColoredBox(
      color: theme.bgCanvas,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Padding(
            padding: const EdgeInsetsDirectional.all(BistreSpacing.s24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      InkText(
                        l10n.t(L10nKey.bootFailed),
                        role: InkTextRole.titleMedium,
                        textAlign: TextAlign.center,
                      ),
                      if (detail != null) ...[
                        const SizedBox(height: BistreSpacing.s8),
                        InkText(
                          detail,
                          role: InkTextRole.captionMeta,
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: BistreSpacing.s16),
                _buildActions(theme, l10n, dataDir),
                const SizedBox(height: BistreSpacing.s16),
                InkText(
                  l10n.t(L10nKey.bootSupportHint),
                  role: InkTextRole.captionMeta,
                  color: theme.inkSecondary,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 4),
                BistreInteractive(
                  semanticsLabel: l10n.t(L10nKey.bootSupportLink),
                  onTap: () => unawaited(
                    BistreDesktopHost.openWebLink(BootFailedPage.supportUrl),
                  ),
                  builder: (_, _, _) => Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Text(
                      l10n.t(L10nKey.bootSupportLink),
                      style: BistreTypography.captionMeta(
                        theme.accentBrass,
                        config: theme.typography,
                      ).copyWith(decoration: TextDecoration.underline),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
