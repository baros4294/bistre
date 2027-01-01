import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;

/// Semantic tone for [SettingsStatusIndicator], mapped to WCAG 2.2 AA readable inks.
enum SettingsStatusTone { ok, warn, error, accent, neutral }

/// Compact status indicator pairing a 6 dp status dot with
/// semantic ink typography (never relies on color alone, zero pill chrome).
class SettingsStatusIndicator extends StatelessWidget {
  const SettingsStatusIndicator({
    super.key,
    required this.label,
    this.tone = SettingsStatusTone.ok,
    this.tabularFigures = false,
  });

  final String label;
  final SettingsStatusTone tone;
  final bool tabularFigures;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final color = switch (tone) {
      SettingsStatusTone.ok => theme.statusOk,
      SettingsStatusTone.warn => theme.statusWarn,
      SettingsStatusTone.error => theme.statusErr,
      SettingsStatusTone.accent => theme.accentBrass,
      SettingsStatusTone.neutral => theme.inkSecondary,
    };
    return Semantics(
      label: label,
      child: bistreRow([
        bistreDot(color, 6),
        InkText.caption(
          label,
          color: color,
          fontWeight: FontWeight.w500,
          singleLine: true,
          tabularFigures: tabularFigures,
        ).flexible,
      ], spacing: 6),
    );
  }
}

/// Highlighted warning or error callout box shared by Settings views.
class SettingsNoticeBox extends StatelessWidget {
  const SettingsNoticeBox({
    super.key,
    this.message,
    this.child,
    this.isError = false,
    this.flat = false,
  }) : assert(message != null || child != null);

  final String? message;
  final Widget? child;
  final bool isError, flat;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = isError ? theme.statusErr : theme.statusWarn;
    final body = child ?? InkText.caption(message!, color: accent);
    final flatFill = theme.reducedEffects
        ? theme.bgSurface
        : Color.alphaBlend(
            accent.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgElevated,
          );
    return Semantics(
      liveRegion: true,
      child: flat
          ? ColoredBox(
              color: flatFill,
              child: BistreSpacing.xy(
                BistreSpacing.s16,
                BistreSpacing.s12,
              ).pad(body),
            )
          : bistrePanel(
              theme.bgSurface,
              radius: BistreRadius.card,
              border: accent.withValues(alpha: isError ? 0.45 : 0.55),
              padding: EdgeInsetsDirectional.all(isError ? 12 : 10),
              child: body,
            ),
    );
  }
}

/// Persistent inline error banner scoped to `SettingsWorkspace`.
class SettingsErrorBanner extends StatelessWidget {
  const SettingsErrorBanner({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) =>
      ctrl.session.settingsDiagnostic != null;

  static Widget padded(
    FolioController ctrl, {
    required double horizontal,
    bool safeArea = false,
  }) {
    if (!shows(ctrl)) return const SizedBox.shrink();
    final inner = BistreSpacing.steb(
      horizontal,
      BistreSpacing.s12,
      horizontal,
      0,
    ).pad(SettingsErrorBanner(controller: ctrl));
    return safeArea
        ? BistreSafeArea(top: false, bottom: false, child: inner)
        : inner;
  }

  static Widget wrapPane(FolioController ctrl, {required Widget child}) =>
      bistreColumn([
        if (shows(ctrl)) padded(ctrl, horizontal: BistreSpacing.s16),
        child.exp,
      ], max: true);

  Future<void> _copyDetails(ThreadDiagnosticState diag) =>
      copyRedactedDiagnostic(
        controller,
        diag.key,
        extra: <String>['scope=settings', 'tab=${controller.settingsTab.name}'],
        detail: diag.detail,
        reason: diag.reason,
      );

  @override
  Widget build(BuildContext context) {
    final diag = controller.session.settingsDiagnostic;
    if (diag == null) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final reason = diag.reason?.trim();
    return buildDiagnosticBannerSurface(
      theme,
      l10n,
      dotColor: theme.statusErr,
      message: l10n.resolveDiagnosticText(diag.key),
      diagnosticCode: extractHttpStatusLabel(diag.detail, diag.reason),
      reason: reason != null && reason.isNotEmpty
          ? l10n.formatDiagnosticReason(reason)
          : null,
      occurredAt: diag.occurredAt,
      beginOffset: const Offset(0, -0.08),
      reduceMotionOverride: controller.reduceMotionOverride,
      copyKey: const Key('settings.error_banner.copy'),
      dismissKey: const Key('settings.error_banner.dismiss'),
      useCopyIconButton: true,
      onCopyDetails: () => unawaited(_copyDetails(diag)),
      onDismiss: controller.clearSettingsDiagnostic,
    );
  }
}
