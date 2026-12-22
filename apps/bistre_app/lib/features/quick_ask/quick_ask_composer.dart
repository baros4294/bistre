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
  bool active = false,
  bool selected = false,
  Color? color,
}) => BistreIconButton(
  icon: icon,
  dimension: 30,
  size: 15,
  active: active,
  selected: selected,
  color: color,
  semanticsLabel: label,
  tooltip: label,
  onPressed: onPressed,
);

/// Compact Quick Ask composer with shared attachment chips, prompt input, and
/// direct controls for Attach File, Attach from Clipboard, Take Screenshot, and Send.
Widget buildQuickAskComposer({
  required BistreThemeData theme,
  required BistreLocalizationController l10n,
  required FolioController controller,
  required TextEditingController textController,
  required FocusNode focusNode,
  required VoidCallback? onPickLocalFile,
  required VoidCallback? onAttachClipboard,
  required VoidCallback? onCaptureScreenshot,
  required VoidCallback onSubmit,
}) {
  final attachments = controller.attachments;
  final streaming = controller.isStreaming;
  return Container(
    padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 10, 6),
    decoration: BoxDecoration(
      color: theme.bgSurface,
      border: Border(top: BorderSide(color: theme.borderHairline)),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: <Widget>[
        if (attachments.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: 6,
              children: <Widget>[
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
          children: <Widget>[
            quickAskIconButton(
              BistreUiIcon.paperclip,
              l10n.t(L10nKey.composerAttachFile),
              onPickLocalFile,
            ),
            quickAskIconButton(
              BistreUiIcon.copy,
              l10n.t(L10nKey.quickAskAttachClipboard),
              onAttachClipboard,
            ),
            quickAskIconButton(
              BistreUiIcon.eye,
              l10n.t(L10nKey.quickAskTakeScreenshot),
              onCaptureScreenshot,
            ),
            const Spacer(),
            quickAskIconButton(
              streaming ? BistreUiIcon.stop : BistreUiIcon.send,
              l10n.t(
                streaming ? L10nKey.chatActionStop : L10nKey.shellComposerSend,
              ),
              onSubmit,
              active: streaming,
              color: streaming ? theme.statusErr : theme.accentWax,
            ),
          ],
        ),
      ],
    ),
  );
}
