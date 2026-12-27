import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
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
    this.reduceMotionOverride = false,
  });

  static const String supportUrl = 'https://github.com/baros4294/bistre/issues';

  final VoidCallback onRetry;
  final String? diagnosticKey, diagnosticDetail, bootDataDir;
  final bool? isDesktopOverride;
  final bool reduceMotionOverride;

  /// Builds a secret-redacted startup diagnostic report without touching the Rust engine.
  static String buildDiagnosticReport({
    String? diagnosticKey,
    String? diagnosticDetail,
    String? bootDataDir,
  }) {
    final key = diagnosticKey?.trim() ?? '',
        detail = diagnosticDetail?.trim() ?? '',
        dir = bootDataDir?.trim() ?? '';
    final hasDir = dir.isNotEmpty && dir != 'memory';
    final crash = hasDir ? CrashRecorder.peekCrashReport(dir) : null;
    return CrashRecorder.redactSecrets(
      [
        'Bistre boot failure diagnostics',
        'diagnostic=${key.isEmpty ? 'boot.failed' : key}',
        'platform=${Platform.operatingSystem}',
        if (detail.isNotEmpty) 'detail=$detail',
        if (hasDir) 'data_dir=$dir',
        if (crash != null && crash.isNotEmpty) '\n$crash',
      ].join('\n'),
    );
  }

  @override
  State<BootFailedPage> createState() => _BootFailedPageState();
}

class _BootFailedPageState extends State<BootFailedPage> {
  bool _copied = false;

  Future<void> _copyDetails() async {
    final text = BootFailedPage.buildDiagnosticReport(
      diagnosticKey: widget.diagnosticKey,
      diagnosticDetail: widget.diagnosticDetail,
      bootDataDir: widget.bootDataDir,
    );
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => _copied = true);
  }

  Widget _buildActions(BistreLocalizationController l10n, String? dataDir) =>
      bistreWrap([
        EngravedButton(
          label: l10n.t(L10nKey.bootTryAgain),
          primary: true,
          onPressed: widget.onRetry,
        ),
        EngravedButton(
          label: l10n.t(_copied ? L10nKey.bootCopied : L10nKey.bootCopyDetails),
          icon: _copied ? BistreUiIcon.check : BistreUiIcon.copy,
          iconSize: 13,
          onPressed: () => unawaited(_copyDetails()),
        ),
        if (dataDir != null)
          EngravedButton(
            label: l10n.t(L10nKey.bootOpenDataFolder),
            icon: BistreUiIcon.folder,
            iconSize: 13,
            onPressed: () => unawaited(BistreDesktopHost.openFolder(dataDir)),
          ),
      ], spacing: BistreSpacing.s8);

  Widget _buildSupportLink(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final label = l10n.t(L10nKey.bootSupportLink);
    return TapTargetExpander(
      minSize: math.max(minTapTarget, 44.0),
      child: BistreInteractive(
        link: true,
        semanticsLabel: label,
        pressScale: 0.98,
        onTap: () =>
            unawaited(BistreDesktopHost.openWebLink(BootFailedPage.supportUrl)),
        builder: (_, hovered, focused) {
          final fill = hovered
              ? BistreHsv.blendOver(theme.hoverTint, theme.bgElevated)
              : null;
          final border = focused
              ? theme.accentBrass
              : theme.reducedEffects
              ? theme.borderControl
              : null;
          final pad = !hovered && !focused && !theme.reducedEffects
              ? BistreSpacing.steb(0, 6, BistreSpacing.s8, 6)
              : BistreSpacing.xy(BistreSpacing.s8, 6);
          return EaseDecoration(
            decoration: bistreBox(
              color: fill,
              radius: BistreRadius.control,
              borderColor: border,
              borderWidth: focused ? 2 : 1,
            ),
            child: pad.pad(
              bistreRow([
                InkText.caption(
                  label,
                  color: hovered ? theme.inkPrimary : theme.accentBrass,
                  fontWeight: FontWeight.w500,
                ).flexible,
                BistreUiIcon.chevronEnd.glyph(12, theme.accentBrass),
              ], spacing: 4),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context),
        diagKey = widget.diagnosticKey ?? '',
        dir = widget.bootDataDir?.trim() ?? '';
    final detail =
        diagKey.isNotEmpty && L10nKey.tryFromKey(diagKey) != L10nKey.bootFailed
        ? (l10n.hasKey(diagKey) ? l10n.tRawKey(diagKey) : diagKey)
        : null;
    final isDesktop =
        widget.isDesktopOverride ??
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    final dataDir = isDesktop && dir.isNotEmpty && dir != 'memory' ? dir : null;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return ColoredBox(
      color: theme.bgCanvas,
      child: SafeArea(
        child: FocusTraversalGroup(
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: constraints.hasBoundedHeight
                      ? constraints.maxHeight
                      : 0,
                ),
                child: Center(
                  child: const EdgeInsetsDirectional.all(BistreSpacing.s16)
                      .pad(
                        FolioFadeSlide(
                          beginOffset: const Offset(0, 0.03),
                          fade: true,
                          duration: BistreMotion.arriving,
                          reduceMotionOverride: widget.reduceMotionOverride,
                          child: bistrePanel(
                            theme.bgElevated,
                            key: const Key('boot_failed_surface'),
                            radius: BistreRadius.sheet,
                            border: hairline,
                            child: ClipRRect(
                              borderRadius: BistreRadius.sheet,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  border: BorderDirectional(
                                    start: BorderSide(
                                      color: theme.statusErr,
                                      width: kRubricMarkWidth,
                                    ),
                                  ),
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    BistreSpacing.steb(24, 22, 24, 18).pad(
                                      Semantics(
                                        liveRegion: true,
                                        child: bistreColumn([
                                          bistreRow([
                                            BistreUiIcon.shield.glyph(
                                              18,
                                              theme.statusErr,
                                            ),
                                            InkText.label(
                                              l10n.t(L10nKey.appTitle),
                                              color: theme.inkSecondary,
                                            ),
                                          ]),
                                          const SizedBox(height: 12),
                                          InkText.title(
                                            l10n.t(L10nKey.bootFailed),
                                          ),
                                          if (detail != null) ...[
                                            const SizedBox(height: 6),
                                            InkText.caption(
                                              detail,
                                              color: theme.inkSecondary,
                                            ),
                                          ],
                                        ], start: true),
                                      ),
                                    ),
                                    DecoratedBox(
                                      decoration: BoxDecoration(
                                        border: Border(
                                          top: BorderSide(color: hairline),
                                        ),
                                      ),
                                      child: BistreSpacing.steb(
                                        24,
                                        16,
                                        24,
                                        16,
                                      ).pad(_buildActions(l10n, dataDir)),
                                    ),
                                    DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: theme.bgSurface,
                                        border: Border(
                                          top: BorderSide(color: hairline),
                                        ),
                                      ),
                                      child: BistreSpacing.steb(24, 12, 20, 12)
                                          .pad(
                                            bistreWrap(
                                              [
                                                InkText.caption(
                                                  l10n.t(
                                                    L10nKey.bootSupportHint,
                                                  ),
                                                  color: theme.inkSecondary,
                                                ),
                                                _buildSupportLink(theme, l10n),
                                              ],
                                              spacing: BistreSpacing.s8,
                                              runSpacing: BistreSpacing.s4,
                                              alignment:
                                                  WrapAlignment.spaceBetween,
                                              center: true,
                                            ),
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      )
                      .constrain(maxWidth: 500),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
