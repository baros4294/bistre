import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_status_mark.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart'
    show copyRedactedDiagnostic;

/// Persistent inline error banner scoped to `SettingsWorkspace`.
class SettingsErrorBanner extends StatelessWidget {
  const SettingsErrorBanner({super.key, required this.controller});

  final FolioController controller;

  static bool shows(FolioController ctrl) => ctrl.settingsDiagnostic != null;

  static Widget padded(
    FolioController ctrl, {
    required double horizontal,
    bool safeArea = false,
  }) {
    if (!shows(ctrl)) return const SizedBox.shrink();
    final inner = Padding(
      padding: EdgeInsetsDirectional.fromSTEB(
        horizontal,
        BistreSpacing.s12,
        horizontal,
        0,
      ),
      child: SettingsErrorBanner(controller: ctrl),
    );
    return safeArea
        ? BistreSafeArea(top: false, bottom: false, child: inner)
        : inner;
  }

  static Widget wrapPane(FolioController ctrl, {required Widget child}) =>
      shows(ctrl)
      ? Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            padded(ctrl, horizontal: BistreSpacing.s16),
            Expanded(child: child),
          ],
        )
      : child;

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
    final diag = controller.settingsDiagnostic;
    if (diag == null) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final reason = diag.reason?.trim();
    return DiagnosticBannerSurface(
      dotColor: theme.statusErr,
      message: l10n.resolveDiagnosticText(diag.key),
      reason: reason != null && reason.isNotEmpty
          ? l10n.formatDiagnosticReason(reason)
          : null,
      beginOffset: const Offset(0, -0.08),
      reduceMotionOverride: controller.reduceMotionOverride,
      copyKey: const Key('settings.error_banner.copy'),
      dismissKey: const Key('settings.error_banner.dismiss'),
      onCopyDetails: () => unawaited(_copyDetails(diag)),
      onDismiss: controller.clearSettingsDiagnostic,
    );
  }
}
