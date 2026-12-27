import 'package:flutter/widgets.dart';

import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Pushes an opaque-free modal route backed by [BistreModalDialog].
Future<void> pushSettingsModal(
  BuildContext context,
  Widget Function(VoidCallback onClose) buildModal,
) => pushBistreModal(context, buildModal);

/// Shared scrollable [BistreModalDialog] layout for settings modals.
Widget buildSettingsModalDialog(
  BuildContext context, {
  required FolioController controller,
  required String title,
  required VoidCallback onClose,
  required double maxWidthCap,
  required double maxHeightFactor,
  required List<Widget> body,
  List<Widget> actions = const <Widget>[],
  Widget? headerTrailing,
  Widget? footer,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final media = MediaQuery.sizeOf(context);
  final scroll = ScrollEdgeFade.singleChild(
    fadeColor: theme.bgElevated,
    child: bistreColumn([
      ...body,
      if (actions.isNotEmpty) ...[
        const SizedBox(height: BistreSpacing.s16),
        bistreWrap(
          actions,
          spacing: BistreSpacing.s8,
          alignment: WrapAlignment.end,
        ),
      ],
    ]),
  );
  return BistreModalDialog(
    title: title,
    closeLabel: l10n.t(L10nKey.shellClose),
    onClose: onClose,
    maxWidth: (media.width - 32).clamp(280.0, maxWidthCap),
    maxHeight: media.height * maxHeightFactor,
    reduceMotionOverride: controller.reduceMotionOverride,
    headerTrailing: headerTrailing,
    child: footer == null
        ? scroll
        : bistreColumn([
            const FolioDivider(),
            BistreSpacing.symV(BistreSpacing.s12).pad(scroll).flexible,
            const FolioDivider(),
            const SizedBox(height: BistreSpacing.s12),
            footer,
          ]),
  );
}
