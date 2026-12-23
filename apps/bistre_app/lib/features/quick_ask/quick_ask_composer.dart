import 'package:flutter/widgets.dart';

import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../chat/composer/composer_asides.dart' show buildComposerAttachmentChip;
import '../shell/controller/folio_controller.dart';

/// Shared compact 30x30 icon button used in the Quick Ask header and composer.
Widget quickAskIconButton(
  BistreUiIcon icon,
  String label,
  VoidCallback? onPressed, {
  bool pinned = false,
  Color? color,
}) => BistreIconButton(
  icon: icon,
  dimension: 30,
  size: 15,
  active: pinned,
  selected: pinned,
  color: color,
  semanticsLabel: label,
  onPressed: onPressed,
);

/// Compact Quick Ask composer with shared attachment chips, prompt input, and
/// direct controls for Attach File, Attach from Clipboard, Take Screenshot, and Send.
Widget buildQuickAskComposer(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller, {
  required TextEditingController textController,
  required FocusNode focusNode,
  required VoidCallback? onPick,
  required VoidCallback? onClip,
  required VoidCallback? onShot,
  required VoidCallback onSubmit,
}) {
  final attachments = controller.attachments;
  final streaming = controller.isStreaming;
  Widget btn(BistreUiIcon i, L10nKey k, VoidCallback? fn, [Color? c]) =>
      quickAskIconButton(i, l10n.t(k), fn, color: c);
  return Container(
    padding: BistreSpacing.xy(10, 6),
    decoration: BoxDecoration(
      color: theme.bgSurface,
      border: Border(top: BorderSide(color: theme.borderHairline)),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        if (attachments.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: 6,
              children: [
                for (final att in attachments)
                  buildComposerAttachmentChip(theme, l10n, controller, att),
              ],
            ),
          ),
        QuillInput(
          controller: textController,
          focusNode: focusNode,
          placeholder: l10n.t(L10nKey.quickAskPlaceholder),
          semanticsLabel: l10n.t(L10nKey.quickAskTitle),
          maxLines: 4,
          compact: true,
          submitOnEnter: controller.sendOnEnter,
          onSubmitted: onSubmit,
        ),
        Row(
          spacing: 6,
          children: [
            btn(BistreUiIcon.paperclip, L10nKey.composerAttachFile, onPick),
            btn(BistreUiIcon.copy, L10nKey.quickAskAttachClipboard, onClip),
            btn(BistreUiIcon.eye, L10nKey.quickAskTakeScreenshot, onShot),
            const Spacer(),
            btn(
              streaming ? BistreUiIcon.stop : BistreUiIcon.send,
              streaming ? L10nKey.chatActionStop : L10nKey.shellComposerSend,
              onSubmit,
              streaming ? theme.statusErr : theme.accentWax,
            ),
          ],
        ),
      ],
    ),
  );
}
