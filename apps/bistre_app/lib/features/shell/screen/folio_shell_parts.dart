import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/feed/content_direction.dart';
import '../../subagents/chat_inline_helper_strip.dart';
import '../chrome/inline_title_editor.dart';
import '../controller/folio_controller.dart';

export 'boot_failed_page.dart' show BootFailedPage;
export 'folio_shell_banners.dart';

/// Formats toast arguments, converting `durationMs` into a localized duration label.
Map<String, Object?> resolveToastArgs(
  Map<String, Object?>? raw,
  BistreLocalizationController l10n,
) {
  if (raw == null || raw.isEmpty) return const <String, Object?>{};
  final durationMs = raw['durationMs'];
  if (durationMs is! int) return raw;
  return <String, Object?>{
    ...raw,
    'duration': l10n.formatDuration(durationMs, subSecondDecimals: true),
  };
}

/// A focusable, labelled header control (title rename, model picker): keyboard Enter/Space
/// activates it, and a 2 px focus ring appears only for keyboard focus.
class HeaderPressable extends StatelessWidget {
  const HeaderPressable({
    super.key,
    required this.child,
    required this.semanticsLabel,
    required this.onPressed,
    this.expanded,
    this.focusNode,
    this.cursor = SystemMouseCursors.click,
  });

  final Widget child;
  final String semanticsLabel;
  final VoidCallback? onPressed;
  final bool? expanded;
  final FocusNode? focusNode;
  final MouseCursor cursor;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final tightPhone =
        isPhoneWidth(context) &&
        (ViewportLayoutScope.isTightPhoneOf(context) ||
            textScaleOf(context) >= 1.5);
    return AdaptiveTapTarget(
      child: HoverHint(
        message: onPressed != null ? semanticsLabel : '',
        child: BistreInteractive(
          focusNode: focusNode,
          semanticsLabel: semanticsLabel,
          expanded: expanded,
          enabled: onPressed != null,
          cursor: onPressed != null ? cursor : MouseCursor.defer,
          focusBorderRadius: BistreRadius.r6,
          onTap: onPressed,
          builder: (_, hovered, _) => EaseDecoration(
            decoration: bistreBox(
              color: hovered && onPressed != null ? theme.hoverTint : null,
              radius: BistreRadius.chip,
            ),
            child: BistreSpacing.xy(tightPhone ? 4 : 8, tightPhone ? 3 : 4).pad(
              Align(
                alignment: AlignmentDirectional.centerStart,
                widthFactor: 1,
                heightFactor: 1,
                child: child,
              ).constrain(minHeight: tightPhone ? 24 : 26),
            ),
          ),
        ),
      ),
    );
  }
}

/// Editable chat title with inline Regenerate title and Pin controls in the top header.
class HeaderTitleRow extends StatelessWidget {
  const HeaderTitleRow({
    super.key,
    required this.active,
    required this.controller,
  });

  final EngineThread? active;
  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final thread = active;
    final title = thread?.title ?? '';
    final titleDir = contentDirection(title);
    final hasMessages = controller.visibleBranchNodes.isNotEmpty;
    final compact = isCompactViewport(context);
    final assistantName = _resolveAssistantCue(context, compact, thread);
    return bistreRow(
      [
        InlineTitleEditor(
          // One editor per chat (and per Settings visit): switching ends
          // an edit without saving it into the next chat.
          key: ValueKey('${thread?.id}|${controller.settingsOpen}'),
          title: title,
          placeholder: l10n.t(L10nKey.threadRenamePlaceholder),
          onRename: (next) {
            if (thread != null) {
              unawaited(
                controller.threadController.renameThread(thread.id, next),
              );
            }
          },
          displayBuilder: (context, startEditing, focusNode) => HeaderPressable(
            focusNode: focusNode,
            semanticsLabel: l10n.t(L10nKey.threadRenamePlaceholder),
            cursor: SystemMouseCursors.text,
            onPressed: thread != null ? startEditing : null,
            child: FolioSwitchTransition(
              transitionKey: thread?.id ?? '__empty__',
              beginOffset: const Offset(0, 0.08),
              beginOpacity: 0.25,
              duration: BistreMotion.micro,
              reduceMotionOverride: controller.reduceMotionOverride,
              child: OwnDirection(
                text: title,
                child: InkText(
                  thread?.title ?? l10n.t(L10nKey.shellThreadDefaultTitle),
                  role: InkTextRole.titleMedium,
                  singleLine: true,
                  softWrap: false,
                  textAlign:
                      titleDir != null && titleDir != Directionality.of(context)
                      ? TextAlign.end
                      : TextAlign.start,
                ),
              ),
            ),
          ).flexible,
        ),
        if (!compact && thread != null && hasMessages)
          BistreIconButton(
            icon: BistreUiIcon.refresh,
            size: 14,
            dimension: 34,
            color: controller.sessionOpsController.isGeneratingTitle(thread.id)
                ? theme.accentBrass
                : theme.inkSecondary,
            semanticsLabel: l10n.t(L10nKey.threadRegenerateTitle),
            onPressed:
                controller.isStreaming ||
                    controller.sessionOpsController.isGeneratingTitle(thread.id)
                ? null
                : () => unawaited(
                    controller.threadController.regenerateThreadTitle(
                      thread.id,
                    ),
                  ),
          ),
        if (!compact && thread != null && (thread.isPinned || hasMessages))
          BistreIconButton(
            icon: thread.isPinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            morphIcon: true,
            size: 15,
            dimension: 34,
            color: thread.isPinned ? theme.accentBrass : theme.inkSecondary,
            semanticsLabel: thread.isPinned
                ? l10n.t(L10nKey.threadUnpin)
                : l10n.t(L10nKey.threadPin),
            onPressed: () => unawaited(
              controller.threadController.togglePinThread(thread.id),
            ),
          ),
        if (assistantName != null) _buildAssistantCue(theme, assistantName),
      ],
      spacing: 2,
      max: true,
    );
  }

  String? _resolveAssistantCue(
    BuildContext context,
    bool compact,
    EngineThread? thread,
  ) {
    if (compact ||
        thread == null ||
        textScaleOf(context) >= kHeaderStackTextScale ||
        !ViewportLayoutScope.canDockInspectorOf(context)) {
      return null;
    }
    final assistant = controller.activeAssistant;
    if (assistant == null || assistant.id == 'default_assistant') return null;
    final name = assistant.name.trim();
    return name.isEmpty ? null : name;
  }

  Widget _buildAssistantCue(BistreThemeData theme, String name) => Flexible(
    flex: 0,
    child: BistreSpacing.only(s: 6).pad(
      bistreRow([
        ColoredBox(
          color: theme.reducedEffects
              ? theme.borderControl
              : theme.borderHairline,
          child: const SizedBox(width: 1, height: 14),
        ),
        const SizedBox(width: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 168),
          child: OwnDirection(
            text: name,
            child: InkText.caption(
              name,
              key: const ValueKey<String>('shell.header_assistant_cue'),
              color: theme.inkSecondary,
              singleLine: true,
              softWrap: false,
            ),
          ),
        ),
      ]),
    ),
  );
}

/// Interactive header model subtitle with a non-wrapping inline trailing chevron.
class HeaderModelSubtitle extends StatelessWidget {
  const HeaderModelSubtitle({
    super.key,
    required this.label,
    required this.maxLines,
  });

  final String label;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return bistreRow([
      InkText.caption(
        label,
        color: theme.inkSecondary,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      ).flexible,
      BistreUiIcon.chevronDown.glyph(11, theme.inkMuted),
    ], spacing: 4);
  }
}

enum _ChatColumnSlot { feed, helper, composer }

class _ShellChatColumnDelegate extends MultiChildLayoutDelegate {
  _ShellChatColumnDelegate();

  @override
  void performLayout(Size size) {
    var composerHeight = 0.0;
    if (hasChild(_ChatColumnSlot.composer)) {
      composerHeight = layoutChild(
        _ChatColumnSlot.composer,
        BoxConstraints(
          minWidth: size.width,
          maxWidth: size.width,
          maxHeight: size.height,
        ),
      ).height;
    }
    var helperHeight = 0.0;
    if (hasChild(_ChatColumnSlot.helper)) {
      helperHeight = layoutChild(
        _ChatColumnSlot.helper,
        BoxConstraints(minWidth: size.width, maxWidth: size.width),
      ).height;
    }
    final feedHeight = (size.height - composerHeight - helperHeight).clamp(
      0.0,
      size.height,
    );
    if (hasChild(_ChatColumnSlot.feed)) {
      layoutChild(
        _ChatColumnSlot.feed,
        BoxConstraints.tight(Size(size.width, feedHeight)),
      );
      positionChild(_ChatColumnSlot.feed, Offset.zero);
    }
    if (hasChild(_ChatColumnSlot.helper)) {
      positionChild(_ChatColumnSlot.helper, Offset(0.0, feedHeight));
    }
    if (hasChild(_ChatColumnSlot.composer)) {
      positionChild(
        _ChatColumnSlot.composer,
        Offset(0.0, feedHeight + helperHeight),
      );
    }
  }

  @override
  bool shouldRelayout(covariant _ShellChatColumnDelegate oldDelegate) => false;
}

/// Primary feed + bottom-anchored composer column inside the shell workspace.
Widget buildShellChatColumn({
  required bool hideComposer,
  required Widget feed,
  required Widget composer,
  FolioController? controller,
  Widget? helperStrip,
}) => RepaintBoundary(
  child: CustomMultiChildLayout(
    delegate: _ShellChatColumnDelegate(),
    children: [
      LayoutId(id: _ChatColumnSlot.feed, child: feed),
      if (helperStrip != null)
        LayoutId(id: _ChatColumnSlot.helper, child: helperStrip)
      else if (controller case final ctrl?)
        LayoutId(
          id: _ChatColumnSlot.helper,
          child: ListenableBuilder(
            listenable: ctrl.stores.header,
            builder: (_, _) => ChatInlineHelperStrip(controller: ctrl),
          ),
        ),
      if (!hideComposer)
        LayoutId(
          id: _ChatColumnSlot.composer,
          child: SingleChildScrollView(reverse: true, child: composer),
        ),
    ],
  ),
);
