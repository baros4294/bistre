import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/folio_surfaces.dart' show BistreScaffoldBody;
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/composer_model_pill.dart';
import '../chrome/header_branch_switcher.dart';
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

/// Localizes empty or default `'New chat'` thread titles via [L10nKey.shellThreadDefaultTitle].
String resolveThreadDisplayTitle(
  EngineThread? thread,
  BistreLocalizationController l10n,
) {
  final raw = thread?.title.trim() ?? '';
  if (raw.isEmpty || raw == 'New chat') {
    return l10n.t(L10nKey.shellThreadDefaultTitle);
  }
  return raw;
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
    final displayTitle = resolveThreadDisplayTitle(thread, l10n);
    final titleDir = contentDirection(displayTitle);
    final compact = isCompactViewport(context);
    final assistantName = _resolveAssistantCue(context, compact, thread);
    if (compact) {
      final hasModel =
          controller.hasConfiguredProvider && controller.activeProvider != null;
      final shortHeight = isCompactHeight(context);
      return bistreColumn(
        [
          OwnDirection(
            text: displayTitle,
            child: Text(
              displayTitle,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              textAlign:
                  titleDir != null && titleDir != Directionality.of(context)
                  ? TextAlign.end
                  : TextAlign.start,
              style:
                  BistreTypography.titleMedium(
                    theme.inkPrimary,
                    config: theme.typography,
                    isRtl: Directionality.of(context) == TextDirection.rtl,
                  ).copyWith(
                    fontSize: (theme.typography.baseFontSizePx + 2.5).clamp(
                      15.5,
                      24.0,
                    ),
                    height: 1.22,
                    letterSpacing:
                        Directionality.of(context) == TextDirection.rtl
                        ? 0.0
                        : -0.25,
                  ),
            ),
          ),
          if (hasModel && !shortHeight)
            ComposerModelPill(
              controller: controller,
              compact: true,
              headerEmbedded: true,
            ),
        ],
        spacing: 2,
        start: true,
      );
    }
    final hasBranches =
        thread != null &&
        controller.threadStore.dagProjection.hasMultipleBranches;
    final showSubtitleRow =
        textScaleOf(context) < kHeaderStackTextScale &&
        (hasBranches || assistantName != null);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final titleRow = bistreRow(
      [
        InlineTitleEditor(
          // One editor per chat: switching threads ends an edit without
          // saving it into the next chat, while visiting Settings preserves it.
          key: ValueKey<String?>(thread?.id),
          title: displayTitle,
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
            child: OwnDirection(
              text: displayTitle,
              child: InkText(
                displayTitle,
                role: InkTextRole.titleMedium,
                singleLine: true,
                softWrap: false,
                textAlign:
                    titleDir != null && titleDir != Directionality.of(context)
                    ? TextAlign.end
                    : TextAlign.start,
              ),
            ),
          ).flexible,
        ),
        if (thread != null && thread.isPinned)
          BistreIconButton(
            icon: BistreUiIcon.pinFilled,
            morphIcon: true,
            size: 13,
            dimension: 24,
            color: theme.accentBrass,
            semanticsLabel: l10n.t(L10nKey.threadUnpin),
            onPressed: () => unawaited(
              controller.threadController.togglePinThread(thread.id),
            ),
          ),
        if (!showSubtitleRow && hasBranches)
          HeaderBranchSwitcher(controller: controller),
      ],
      spacing: 4,
      max: true,
    );
    if (!showSubtitleRow) return titleRow;
    return bistreColumn(
      [
        titleRow,
        BistreSpacing.only(s: 8).pad(
          bistreRow([
            if (assistantName != null)
              bistreRow([
                BistreUiIcon.assistant.glyph(11, theme.accentBrass),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 164),
                  child: OwnDirection(
                    text: assistantName,
                    child: InkText.caption(
                      assistantName,
                      key: const ValueKey<String>('shell.header_assistant_cue'),
                      color: theme.inkSecondary,
                      fontWeight: FontWeight.w500,
                      singleLine: true,
                      softWrap: false,
                    ),
                  ),
                ),
              ], spacing: 5),
            if (assistantName != null && hasBranches)
              ColoredBox(
                color: hairline,
                child: const SizedBox(width: 1, height: 11),
              ),
            if (hasBranches)
              HeaderBranchSwitcher(controller: controller, embedded: true),
          ], spacing: 7),
        ),
      ],
      spacing: 1,
      start: true,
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
  Widget? helperStrip,
}) => RepaintBoundary(
  child: CustomMultiChildLayout(
    delegate: _ShellChatColumnDelegate(),
    children: [
      LayoutId(
        id: _ChatColumnSlot.feed,
        child: BistreScaffoldBody(child: feed),
      ),
      if (helperStrip != null)
        LayoutId(id: _ChatColumnSlot.helper, child: helperStrip),
      if (!hideComposer)
        LayoutId(
          id: _ChatColumnSlot.composer,
          child: SingleChildScrollView(reverse: true, child: composer),
        ),
    ],
  ),
);
