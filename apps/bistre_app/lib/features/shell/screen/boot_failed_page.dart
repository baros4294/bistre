import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/crash_recorder.dart';
import '../../../platform/host_bridge.dart';
import '../../../platform/target_platform.dart'
    show kTargetIsDesktop, kTargetIsMacOS;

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
    this.occurredAt,
    this.reduceMotionOverride = false,
  });

  static const String supportUrl = 'https://github.com/baros4294/bistre/issues';

  final VoidCallback onRetry;
  final String? diagnosticKey, diagnosticDetail, bootDataDir;
  final bool? isDesktopOverride;
  final DateTime? occurredAt;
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
  bool _copied = false, _hovered = false, _focusedWithin = false;
  late final DateTime _openedAt = widget.occurredAt ?? DateTime.now();

  Future<void> _copyDetails() async {
    final text = BootFailedPage.buildDiagnosticReport(
      diagnosticKey: widget.diagnosticKey,
      diagnosticDetail: widget.diagnosticDetail,
      bootDataDir: widget.bootDataDir,
    );
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) setState(() => _copied = true);
  }

  Widget _buildHeaderStrip(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    String diagCode,
    Color readableErr,
    bool reduced,
  ) {
    final alwaysShowCopy = isTouchPlatform || isPhoneWidth(context);
    final copyBtn = BistreCopyIconButton(
      key: const Key('boot_failed_copy_icon'),
      semanticsLabel: l10n.t(L10nKey.bootCopyDetails),
      copiedSemanticsLabel: l10n.t(L10nKey.bootCopied),
      color: theme.inkSecondary,
      onCopy: () => unawaited(_copyDetails()),
    );
    final showCopy = alwaysShowCopy || _hovered || _focusedWithin;
    return BistreSpacing.steb(16, 10, showCopy ? 10 : 16, 10).pad(
      bistreRow([
        BistreUiIcon.shield.glyph(15, readableErr),
        const SizedBox(width: BistreSpacing.s8),
        LabelControlLayout(
          gap: BistreSpacing.s8,
          stackGap: BistreSpacing.s4,
          minLabelWidth: 80,
          scaleMinLabelWidth: false,
          label: Directionality(
            textDirection: TextDirection.ltr,
            child: InkText(
              diagCode,
              key: const Key('boot_failed_diag_code'),
              role: InkTextRole.sectionEyebrow,
              color: readableErr,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
          control: Directionality(
            textDirection: TextDirection.ltr,
            child: InkText.caption(
              formatFolioTimestamp(context, widget.occurredAt ?? _openedAt),
              key: const Key('boot_failed_timestamp'),
              color: theme.inkMuted,
              tabularFigures: true,
              singleLine: true,
            ),
          ),
        ).exp,
        if (alwaysShowCopy)
          BistreSpacing.only(s: BistreSpacing.s8).pad(copyBtn)
        else
          RestAccessibleActions(
            visible: _hovered || _focusedWithin,
            reduceMotionOverride: reduced,
            onFocusWithinChanged: (v) {
              if (_focusedWithin != v) setState(() => _focusedWithin = v);
            },
            child: BistreSpacing.only(s: BistreSpacing.s8).pad(copyBtn),
          ),
      ], max: true),
    );
  }

  Widget _buildActions(BistreLocalizationController l10n, String? dataDir) =>
      bistreWrap(
        [
          EngravedButton(
            label: l10n.t(L10nKey.bootTryAgain),
            primary: true,
            onPressed: widget.onRetry,
          ),
          EngravedButton(
            label: l10n.t(
              _copied ? L10nKey.bootCopied : L10nKey.bootCopyDetails,
            ),
            icon: _copied ? BistreUiIcon.check : BistreUiIcon.copy,
            iconSize: 13,
            quiet: true,
            onPressed: () => unawaited(_copyDetails()),
          ),
          if (dataDir != null)
            EngravedButton(
              label: l10n.t(L10nKey.bootOpenDataFolder),
              icon: BistreUiIcon.folder,
              iconSize: 13,
              quiet: true,
              onPressed: () => unawaited(BistreHostBridge.openFolder(dataDir)),
            ),
        ],
        spacing: BistreSpacing.s8,
        center: true,
      );

  String _buildInlineDiagnosticSummary(String diagCode, String? dataDir) {
    final detail = widget.diagnosticDetail?.trim() ?? '';
    return CrashRecorder.redactSecrets(
      [
        'diagnostic=$diagCode',
        if (detail.isNotEmpty) 'detail=$detail',
        if (dataDir != null) 'data_dir=$dataDir',
      ].join('\n'),
    );
  }

  Widget _buildDiagnosticBlock(BistreThemeData theme, String summary) =>
      DecoratedBox(
        key: const Key('boot_failed_diagnostic_block'),
        decoration: BoxDecoration(
          color: theme.bgSurface,
          borderRadius: BistreRadius.control,
        ),
        child: BistreSpacing.xy(BistreSpacing.s12, 10).pad(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Text(
              summary,
              style: BistreTypography.codeBlock(
                theme.inkSecondary,
                config: theme.typography,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              maxLines: 5,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      );

  Widget _buildSupportLink(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final label = l10n.t(L10nKey.bootSupportLink);
    final linkInk = BistreAccentOption.readableInk(
      theme.accentBrass,
      <Color>[theme.bgSurface, theme.bgElevated],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    return AdaptiveTapTarget(
      compact: true,
      child: BistreInteractive(
        link: true,
        semanticsLabel: label,
        pressScale: 0.98,
        onTap: () =>
            unawaited(BistreHostBridge.openWebLink(BootFailedPage.supportUrl)),
        builder: (_, hovered, focused) {
          final fill = hovered
              ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
              : null;
          final border = focused
              ? linkInk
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
                  color: hovered ? theme.inkPrimary : linkInk,
                  fontWeight: FontWeight.w500,
                ).flexible,
                BistreUiIcon.chevronEnd.glyph(12, linkInk),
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
        diagKey = widget.diagnosticKey?.trim() ?? '',
        dir = widget.bootDataDir?.trim() ?? '';
    final detail =
        diagKey.isNotEmpty && L10nKey.tryFromKey(diagKey) != L10nKey.bootFailed
        ? (l10n.hasKey(diagKey) ? l10n.tRawKey(diagKey) : diagKey)
        : null;
    final diagCode = diagKey.isEmpty ? 'boot.failed' : diagKey;
    final isDesktop =
        widget.isDesktopOverride ?? (kTargetIsDesktop || kTargetIsMacOS);
    final dataDir = isDesktop && dir.isNotEmpty && dir != 'memory' ? dir : null;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final readableErr = BistreAccentOption.readableInk(
      theme.statusErr,
      <Color>[theme.bgSurface, theme.bgElevated],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final diagSummary = _buildInlineDiagnosticSummary(diagCode, dataDir);

    return ColoredBox(
      color: theme.bgCanvas,
      child: BistreSafeArea(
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
                          beginOffset: const Offset(0, 0.025),
                          fade: true,
                          duration: BistreMotion.arriving,
                          reduceMotionOverride: reduced,
                          child: RepaintBoundary(
                            child: MouseRegion(
                              onEnter: (_) => _hovered
                                  ? null
                                  : setState(() => _hovered = true),
                              onExit: (_) => !_hovered
                                  ? null
                                  : setState(() => _hovered = false),
                              child: DecoratedBox(
                                key: const Key('boot_failed_surface'),
                                decoration: BoxDecoration(
                                  color: theme.bgElevated,
                                  borderRadius: BistreRadius.card,
                                  border: Border.all(color: hairline),
                                ),
                                child: ClipRRect(
                                  borderRadius: BistreRadius.card,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      ColoredBox(
                                        color: theme.bgSurface,
                                        child: _buildHeaderStrip(
                                          context,
                                          theme,
                                          l10n,
                                          diagCode,
                                          readableErr,
                                          reduced,
                                        ),
                                      ),
                                      const FolioDivider(),
                                      BistreSpacing.steb(
                                        BistreSpacing.s24,
                                        20,
                                        BistreSpacing.s24,
                                        20,
                                      ).pad(
                                        Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            Semantics(
                                              liveRegion: true,
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                spacing: BistreSpacing.s8,
                                                children: [
                                                  InkText(
                                                    l10n.t(L10nKey.bootFailed),
                                                    role:
                                                        InkTextRole.titleMedium,
                                                    isHeader: true,
                                                  ),
                                                  if (detail != null)
                                                    InkText.compact(
                                                      detail,
                                                      color: theme.inkSecondary,
                                                    ),
                                                ],
                                              ),
                                            ),
                                            const SizedBox(
                                              height: BistreSpacing.s12,
                                            ),
                                            _buildDiagnosticBlock(
                                              theme,
                                              diagSummary,
                                            ),
                                            const SizedBox(
                                              height: BistreSpacing.s16,
                                            ),
                                            _buildActions(l10n, dataDir),
                                          ],
                                        ),
                                      ),
                                      const FolioDivider(),
                                      ColoredBox(
                                        color: theme.bgSurface,
                                        child:
                                            BistreSpacing.steb(
                                              BistreSpacing.s24,
                                              12,
                                              BistreSpacing.s24,
                                              12,
                                            ).pad(
                                              bistreWrap(
                                                [
                                                  InkText.caption(
                                                    l10n.t(
                                                      L10nKey.bootSupportHint,
                                                    ),
                                                    color: theme.inkSecondary,
                                                  ),
                                                  _buildSupportLink(
                                                    theme,
                                                    l10n,
                                                  ),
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
                        ),
                      )
                      .constrain(maxWidth: 520),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
