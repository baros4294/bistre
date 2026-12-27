import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/layout/formatters.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/user_avatar_thumb.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_code_card.dart' show CopiedFeedbackMixin;
import '../markdown/markdown_folio_view.dart';
import '../timeline/inline_sources_drawer.dart';
import '../timeline/turn_timeline.dart';
import '../timeline/unified_thinking_tool_drawer.dart';
import 'cost_unavailable_button.dart';
import 'folio_message_cards.dart';
import 'search_highlight_spans.dart';
import 'sent_picture_thumb.dart';
import 'usage_details_pill.dart';

/// Longest message you sent that shows in full at once (characters); a longer one opens
/// with Show more.
const int kLongMessageChars = 3000;

/// Height a collapsed long message shows, in logical pixels at 100% text.
const double kCollapsedMessageHeight = 220;

class PassageItem extends StatefulWidget {
  const PassageItem({
    super.key,
    required this.node,
    this.displayContent,
    this.contextChips = const <EngineContextChip>[],
    required this.onOpenAttachment,
    this.attachmentPath,
    this.userName = '',
    this.userAvatarPath = '',
    required this.assistantName,
    required this.activeProvider,
    required this.showTokenMetrics,
    this.prefs = const UiDisplayPrefs(),
    this.isPinnedContextStart = false,
    required this.branchInfo,
    required this.showBottomDivider,
    required this.reduceMotionOverride,
    this.showActionsAtRest = false,
    required this.onCopy,
    this.onCopyPlain,
    this.onBranchNewChat,
    this.onSaveAsSkill,
    required this.onCopyCode,
    required this.onSaveCode,
    required this.onReply,
    required this.onQuoteThinking,
    required this.onToggleContextPin,
    required this.onEditResend,
    required this.onRegenerate,
    this.controller,
    this.onRegenerateWithModel,
    this.onContinue,
    required this.onDelete,
    required this.onBranchDelta,
    this.isComparingBranch = false,
    this.onToggleBranchCompare,
    this.isPinnedReply = false,
    this.onTogglePinReply,
    this.onInspectTurnDetails,
    this.onTranslate,
    this.sources = const [],
    this.onOpenLink,
    this.renderTurn,
    this.onRewindCheckpoint,
    this.isSpeaking = false,
    this.speakingNodeIdListenable,
    this.onSpeak,
    this.isExcluded = false,
    this.onToggleExcluded,
    this.onEditReply,
  });

  final EngineNode node;
  final String? displayContent;
  final List<EngineContextChip> contextChips;
  final ValueChanged<EngineNodeAttachment> onOpenAttachment;
  final String Function(EngineNodeAttachment)? attachmentPath;
  final String userName, userAvatarPath, assistantName;
  final EngineProvider? activeProvider;
  final FolioController? controller;
  final void Function(String providerId, String modelId)? onRegenerateWithModel;
  final UiDisplayPrefs prefs;
  final BranchSlotInfo? branchInfo;
  final bool showTokenMetrics, isPinnedContextStart, isPinnedReply;
  final bool showBottomDivider, reduceMotionOverride, showActionsAtRest;
  final bool isSpeaking, isExcluded, isComparingBranch;
  final ValueNotifier<String?>? speakingNodeIdListenable;
  final VoidCallback? onCopy, onReply;
  final VoidCallback? onCopyPlain, onBranchNewChat, onSaveAsSkill;
  final VoidCallback? onToggleContextPin,
      onTogglePinReply,
      onInspectTurnDetails;
  final VoidCallback? onTranslate, onSpeak, onToggleExcluded, onRegenerate;
  final VoidCallback? onContinue, onDelete;
  final ValueChanged<String> onCopyCode, onQuoteThinking;
  final ValueChanged<String>? onOpenLink, onRewindCheckpoint;
  final Future<void> Function(String code, String language) onSaveCode;
  final Future<bool> Function(String edited)? onEditResend, onEditReply;
  final List<EngineGroundingSource> sources;
  final EngineRenderTurn? renderTurn;
  final ValueChanged<int>? onBranchDelta;
  final VoidCallback? onToggleBranchCompare;

  @override
  State<PassageItem> createState() => _PassageItemState();
}

class _PassageItemState extends State<PassageItem>
    with
        AutomaticKeepAliveClientMixin<PassageItem>,
        InlineEditCardMixin<PassageItem>,
        CopiedFeedbackMixin {
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);
  bool _focused = false, _actionFocusWithin = false;

  /// Touch screens have no hover: a tap on the message shows or hides its actions.
  bool _revealed = false;
  bool _moreActionsOpen = false;

  /// A long message you sent shows its start until opened (`kLongMessageChars`).
  bool _longOpen = false;

  /// Settings > Confirm before regenerating: the first press arms Regenerate.
  bool _regenerateArmed = false;
  bool _pickerMounted = false;
  PickerAnchorSlot? _headerPicker, _phonePicker;

  bool get _canRegenerateWithModel =>
      widget.controller != null && widget.onRegenerateWithModel != null;

  static PickerAnchorSlot _makeSlot() =>
      (ctrl: FolioOverlayController(), link: LayerLink(), key: GlobalKey());

  PickerAnchorSlot _pickerSlot(bool phone) =>
      phone ? (_phonePicker ??= _makeSlot()) : (_headerPicker ??= _makeSlot());

  void _showModelPicker(bool phone) {
    final slot = _pickerSlot(phone);
    if (_pickerMounted) {
      slot.ctrl.show();
      return;
    }
    setState(() => _pickerMounted = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) slot.ctrl.show();
    });
  }

  VoidCallback? _openModelPicker(bool phone) =>
      _canRegenerateWithModel ? () => _showModelPicker(phone) : null;

  void _handleRegenerateWithModel(String providerId, String modelId) {
    if (_regenerateArmed) setState(() => _regenerateArmed = false);
    widget.onRegenerateWithModel?.call(providerId, modelId);
  }

  void _copyMessage() {
    widget.onCopy?.call();
    flashCopied();
  }

  void _handleSaveCode(String code, String language) =>
      unawaited(widget.onSaveCode(code, language));

  static void _noopLink(String _) {}

  String get _displayContent => widget.displayContent ?? widget.node.content;

  List<EngineContextChip> get _effectiveContextChips {
    if (widget.node.role == 'assistant') return const <EngineContextChip>[];
    if (widget.displayContent != null) return widget.contextChips;
    if (widget.contextChips.isNotEmpty) return widget.contextChips;
    return widget.node.contextChips;
  }

  void _startEdit() => beginEdit(_displayContent);

  Future<void> _submitEdit() async {
    final cb = widget.node.role == 'assistant'
        ? widget.onEditReply
        : widget.onEditResend;
    if (cb != null) await runSaveEdit(cb);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isAssistant = widget.node.role == 'assistant';
    final displayContent = _displayContent;
    final contextChips = _effectiveContextChips;
    // With Show your name off, your messages keep their picture, time, and actions.
    final speaker = isAssistant
        ? widget.assistantName
        : !widget.prefs.showUserName
        ? ''
        : widget.userName.isNotEmpty
        ? widget.userName
        : l10n.t(L10nKey.shellRoleUser);
    final usage = isAssistant ? widget.node.usageMeta : null;
    final phone = isPhoneWidth(context);
    final actionBar = _buildActionBar(theme, l10n, isAssistant, phone);

    final readBody = editing
        ? _buildInlineEditor(theme, l10n, isAssistant)
        : bistreColumn([
            if (widget.renderTurn case final rt?
                when isAssistant && rt.hasSteps)
              UnifiedThinkingToolDrawer(
                steps: renderStepsToTimeline(rt.steps, widget.node.threadId),
                totalDurationMs: rt.totalDurationMs,
                hasSignature: rt.hasSignature,
                autoCollapse: widget.prefs.autoCollapseThinking,
                renderMath: widget.prefs.renderMathFormulas,
                foldCodeBlocks: widget.prefs.autoCollapseCodeBlocks,
                reduceMotionOverride: widget.reduceMotionOverride,
                onCopyCode: widget.onCopyCode,
                onQuoteThinking: widget.onQuoteThinking,
                onRewindCheckpoint: widget.onRewindCheckpoint,
                onOpenLink: widget.onOpenLink,
                onOpenAttachment: widget.onOpenAttachment,
                attachmentPathResolver: widget.attachmentPath,
              ),
            if (!isAssistant && contextChips.isNotEmpty)
              BistreSpacing.only(b: 6).pad(
                bistreWrap(
                  [
                    for (final chip in contextChips)
                      _buildContextChip(theme, chip),
                  ],
                  spacing: BistreSpacing.s8,
                  runSpacing: BistreSpacing.s4,
                ),
              ),
            if (!isAssistant && !widget.prefs.renderUserMarkdown)
              _collapsedIfLong(
                buildHighlightedPlainText(context, displayContent),
                l10n,
                isAssistant,
              )
            else if (!isAssistant || displayContent.trim().isNotEmpty)
              _collapsedIfLong(
                MarkdownFolioView(
                  onSaveCode: _handleSaveCode,
                  onOpenLink: widget.onOpenLink,
                  markdown: displayContent,
                  onCopyCode: widget.onCopyCode,
                  renderMath: widget.prefs.renderMathFormulas,
                  foldCodeBlocks: widget.prefs.autoCollapseCodeBlocks,
                ),
                l10n,
                isAssistant,
              ),
            if (isAssistant && widget.node.isIncomplete)
              BistreSpacing.only(t: 8).pad(
                bistreRow(
                  [
                    BistreUiIcon.info.glyph(13, theme.statusWarn),
                    InkText.caption(
                      l10n.t(
                        widget.node.truncated
                            ? L10nKey.chatTruncatedReply
                            : L10nKey.chatIncompleteReply,
                      ),
                      color: theme.inkSecondary,
                    ).exp,
                    if (widget.onContinue case final onContinue?)
                      EngravedButton(
                        label: l10n.t(L10nKey.chatActionContinue),
                        primary: true,
                        compact: true,
                        onPressed: onContinue,
                      ),
                  ],
                  spacing: 6,
                  max: true,
                ),
              ),
            // The files sent with this message, each opening its preview. A reply's
            // own pictures and media always show: they are the reply.
            if (widget.node.attachments.isNotEmpty &&
                (isAssistant || widget.prefs.showSentFiles))
              BistreSpacing.only(t: 8).pad(
                bistreWrap(
                  [
                    // A picture as a thumbnail; any other file as a type icon,
                    // the name shortened in the middle so its extension stays,
                    // and the size.
                    for (final a in widget.node.attachments)
                      if (widget.attachmentPath case final pathOf?
                          when a.mimeType.startsWith('image/') &&
                              a.mimeType != 'image/svg+xml')
                        SentPictureThumb(
                          path: pathOf(a),
                          name: a.name,
                          onOpen: () => widget.onOpenAttachment(a),
                        )
                      else
                        EngravedButton(
                          label: l10n.joinMeta(<String>[
                            middleEllipsis(a.name),
                            if (a.sizeBytes > 0) l10n.fileSize(a.sizeBytes),
                          ]),
                          semanticsLabel: a.name,
                          compact: true,
                          leading: BistreIcon(
                            attachmentIconFor(a.mimeType, a.name),
                            size: 12,
                            color: theme.inkSecondary,
                          ),
                          onPressed: () => widget.onOpenAttachment(a),
                        ),
                  ],
                  spacing: BistreSpacing.s8,
                  runSpacing: BistreSpacing.s4,
                ),
              ),
            if (isAssistant &&
                widget.showTokenMetrics &&
                usage != null &&
                (usage.hasTokens || usage.modelId.isNotEmpty)) ...[
              const SizedBox(height: 12),
              _buildMetricsFooter(theme, l10n, usage),
            ],
            if (isAssistant && widget.sources.isNotEmpty)
              InlineSourcesDrawer(
                sources: widget.sources,
                reduceMotionOverride: widget.reduceMotionOverride,
                onOpenLink: widget.onOpenLink ?? _noopLink,
                onCopyLink: widget.onCopyCode,
              ),
          ]);
    // A left-out message stays readable, muted via theme tokens (zero `Opacity` saveLayer).
    final contentBody = widget.isExcluded && !editing
        ? bistreColumn([
            InkText.caption(l10n.t(L10nKey.chatExcludedNote)),
            DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  start: BorderSide(color: theme.borderHairline, width: 2),
                ),
              ),
              child: BistreSpacing.only(s: 10).pad(
                BistreTheme(data: excludedMutedTheme(theme), child: readBody),
              ),
            ),
          ], spacing: BistreSpacing.s4)
        : readBody;

    final headerActions = phone ? const SizedBox.shrink() : actionBar;
    final hasCustomUserHeader =
        !isAssistant &&
        ((widget.prefs.showUserName && widget.userName.isNotEmpty) ||
            (widget.prefs.showUserAvatar && widget.userAvatarPath.isNotEmpty) ||
            (widget.prefs.showUserTimestamp && widget.node.createdAtMs > 0));
    final speakerHeader = _buildSpeakerHeader(
      theme,
      isAssistant
          ? speaker
          : (widget.prefs.showUserName ? widget.userName : ''),
      isAssistant,
      usage,
      headerActions,
    );
    final Widget inner;
    if (!isAssistant) {
      final bubbleFill = theme.reducedEffects
          ? theme.bgSurface
          : BistreHsv.blendOver(
              theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.085),
              theme.bgSurface,
            );
      final bubbleRadius = phone
          ? const BorderRadiusDirectional.only(
              topStart: Radius.circular(18),
              topEnd: Radius.circular(18),
              bottomStart: Radius.circular(18),
              bottomEnd: Radius.circular(6),
            )
          : const BorderRadiusDirectional.only(
              topStart: Radius.circular(20),
              topEnd: Radius.circular(20),
              bottomStart: Radius.circular(20),
              bottomEnd: Radius.circular(6),
            );
      final userBubble = bistrePanel(
        bubbleFill,
        radius: bubbleRadius,
        border: theme.reducedEffects
            ? theme.borderControl
            : theme.borderHairline,
        boxShadow: folioCardShadows(theme),
        padding: phone
            ? BistreSpacing.steb(14, 11, 14, 11)
            : BistreSpacing.steb(18, 13, 18, 13),
        child: bistreColumn(
          [
            if (hasCustomUserHeader) speakerHeader,
            contentBody,
            if (phone) _phoneBar(actionBar, pad: EdgeInsetsDirectional.zero),
          ],
          spacing: 6,
          start: true,
        ),
      );
      inner = BistreSpacing.only(t: 14, b: 12).pad(
        bistreColumn([
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: phone ? double.infinity : 560,
              ),
              child: userBubble,
            ),
          ),
          if (!phone && !hasCustomUserHeader)
            BistreSpacing.only(t: 4).pad(
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: actionBar,
              ),
            ),
        ]),
      );
    } else {
      inner = BistreSpacing.only(t: 16, b: 22).pad(
        bistreColumn([
          speakerHeader,
          const SizedBox(height: 12),
          contentBody,
          if (phone) _phoneBar(actionBar),
          if (widget.showBottomDivider) ...[
            const SizedBox(height: BistreSpacing.s24),
            const FolioDivider(),
          ],
        ], start: true),
      );
    }

    return MouseRegion(
      onEnter: (_) => _hovered.value = true,
      onExit: (_) => _hovered.value = false,
      child: FocusableActionDetector(
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        child: ContextMenuRegion(
          entriesBuilder: () => editing
              ? const <ContextMenuEntry>[]
              : buildPassageMenuEntries(
                  w: widget,
                  l10n: l10n,
                  onStartEdit: _startEdit,
                  onRegenerateWithModel: _openModelPicker(phone),
                ),
          child: isTouchPlatform
              ? GestureDetector(
                  onTap: () => setState(() => _revealed = !_revealed),
                  child: inner,
                )
              : inner,
        ),
      ),
    );
  }

  Widget _buildContextChip(BistreThemeData theme, EngineContextChip chip) {
    final icon = switch (chip.kind) {
      'file' => BistreUiIcon.document,
      'diff' => BistreUiIcon.code,
      'memory' => BistreUiIcon.bookOpen,
      'thread' => BistreUiIcon.chat,
      'mcp' => BistreUiIcon.server,
      _ => BistreUiIcon.document,
    };
    return Semantics(
      label: chip.displayLabel,
      child: bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.chip,
        border: theme.borderHairline,
        padding: BistreSpacing.xy(7, 3),
        child: bistreRow([
          icon.glyph(11, theme.accentBrass),
          InkText.caption(
            chip.displayLabel,
            color: theme.inkSecondary,
            singleLine: true,
            textDirection: TextDirection.ltr,
          ),
        ], spacing: 4),
      ),
    );
  }

  Widget _buildInlineEditor(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isAssistant,
  ) => bistreColumn([
    QuillInput(
      controller: editCtrl,
      focusNode: editFocus,
      placeholder: l10n.t(L10nKey.shellComposerPlaceholder),
      semanticsLabel: l10n.t(L10nKey.shellComposerPlaceholder),
      maxLines: 6,
      submitOnEnter: false,
      onSubmitted: () => unawaited(_submitEdit()),
    ),
    // Wraps so a long save label at phone width or 200% text moves to its own line.
    bistreWrap(
      [
        EngravedButton(
          label: l10n.t(L10nKey.threadCancel),
          compact: true,
          onPressed: () => setEditing(false),
        ),
        EngravedButton(
          label: l10n.t(
            isAssistant
                ? L10nKey.chatActionSaveVersion
                : L10nKey.chatActionSaveResend,
          ),
          primary: true,
          compact: true,
          onPressed: saving ? null : () => unawaited(_submitEdit()),
        ),
      ],
      spacing: 8,
      alignment: WrapAlignment.end,
    ),
  ], spacing: 8);

  Widget _buildMetricsFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    NodeUsageMeta usage,
  ) {
    if (!usage.hasTokens && usage.costMicros <= 0) {
      return const SizedBox.shrink();
    }
    // ↑ sent, ↓ received, then the cost: shapes read in every language; the words go to
    // screen readers, and hovering (or tapping) opens the full breakdown.
    final args = <String, Object?>{
      'input': usage.inputTokens,
      'output': usage.outputTokens,
      'cost': usage.costMicros > 0
          ? formatMicrosUsd(usage.costMicros, showSubCent: true)
          : '',
    };
    final hasCost = usage.costMicros > 0;
    final summary = l10n.t(
      hasCost ? L10nKey.chatTokensMetaCost : L10nKey.chatTokensMeta,
      args,
    );
    final spoken = l10n.t(
      hasCost ? L10nKey.chatTokensSpokenCost : L10nKey.chatTokensSpoken,
      args,
    );

    return bistreRow([
      UsageDetailsPill(
        usage: usage,
        turnUsage: widget.renderTurn?.turnUsage,
        summaryText: summary,
        spokenLabel: spoken,
        reduceMotionOverride: widget.reduceMotionOverride,
      ).align(AlignmentDirectional.centerStart).exp,
      if (!usage.costKnown && usage.hasTokens)
        CostUnavailableButton(usage: usage),
    ], max: true);
  }

  /// The reply's model (and provider) under Settings > Appearance, or null when hidden.
  String? _modelLabel(NodeUsageMeta? usage) {
    final prefs = widget.prefs;
    if (usage == null || usage.modelId.isEmpty || !prefs.showModelName) {
      return null;
    }
    final l10n = BistreLocalizations.of(context);
    // Each name is its own direction run; the sentence follows the app's direction.
    if (!prefs.showProviderAfterModel || usage.providerName.isEmpty) {
      return l10n.isolate(usage.modelId);
    }
    return l10n.t(L10nKey.shellModelOnProvider, {
      'model': l10n.isolate(usage.modelId),
      'provider': l10n.isolate(usage.providerName),
    });
  }

  Widget _buildSpeakerHeader(
    BistreThemeData theme,
    String speaker,
    bool isAssistant,
    NodeUsageMeta? usage,
    Widget actionBar,
  ) {
    final l10n = BistreLocalizations.of(context);
    final timeLabel =
        widget.prefs.showUserTimestamp && widget.node.createdAtMs > 0
        ? l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(widget.node.createdAtMs),
            use24Hour:
                MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false,
          )
        : null;
    final metaStyle = BistreTypography.captionMeta(
      theme.inkMuted,
      config: theme.typography,
    );
    const metaGap = WidgetSpan(child: SizedBox(width: BistreSpacing.s8));
    final showLeadingIcon = !isAssistant || widget.prefs.showModelIcon;
    return bistreRow(
      [
        if (showLeadingIcon)
          if (isAssistant)
            bistrePanel(
              theme.bgSurface,
              radius: const BorderRadius.all(Radius.circular(8)),
              border: theme.reducedEffects
                  ? theme.borderControl
                  : theme.borderHairline,
              padding: const EdgeInsetsDirectional.all(5),
              child: LabIcon(
                iconSlug: usage?.iconSlug.isNotEmpty == true
                    ? usage!.iconSlug
                    : widget.activeProvider?.iconSlug,
                customIconPath: widget.activeProvider?.customIconPath,
                dialect: widget.activeProvider?.dialect,
                providerName: usage?.providerName.isNotEmpty == true
                    ? usage!.providerName
                    : widget.activeProvider?.name,
                modelId: usage?.modelId,
                size: 14,
              ),
            )
          else if (widget.prefs.showUserAvatar &&
              widget.userAvatarPath.isNotEmpty)
            UserAvatarThumb(
              path: widget.userAvatarPath,
              size: 18,
              fallbackIcon: BistreUiIcon.user,
              fallbackColor: theme.inkSecondary,
            )
          else
            BistreUiIcon.user.glyph(14, theme.inkSecondary),
        // One line: the name, then the model label, which shortens first. The free room
        // stays before the actions, so they sit at the end of the row; when even a short
        // name cannot sit beside them (a phone at 200% text) they drop below it.
        LabelControlLayout(
          gap: BistreSpacing.s8,
          stackGap: BistreSpacing.s4,
          minLabelWidth: 72,
          control: actionBar,
          label: Text.rich(
            TextSpan(
              children: [
                if (speaker.isNotEmpty)
                  TextSpan(
                    text: l10n.isolate(speaker),
                    style: BistreTypography.labelStrong(
                      isAssistant ? theme.inkPrimary : theme.inkSecondary,
                      config: theme.typography,
                    ),
                  ),
                if (_modelLabel(usage) case final label?) ...[
                  metaGap,
                  TextSpan(text: label, style: metaStyle),
                ],
                if (timeLabel != null) ...[
                  if (speaker.isNotEmpty) metaGap,
                  TextSpan(text: timeLabel, style: metaStyle),
                ],
              ],
            ),
            maxLines: isPhoneWidth(context) || textScaleOf(context) >= 1.3
                ? 2
                : 1,
            overflow: TextOverflow.ellipsis,
          ),
        ).exp,
      ],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  /// A message you sent longer than [kLongMessageChars] shows its first
  /// [kCollapsedMessageHeight] logical pixels (scaled with the text) until Show more; a
  /// reply does too under Settings > Collapse long replies.
  Widget _collapsedIfLong(
    Widget message,
    BistreLocalizationController l10n,
    bool isAssistant,
  ) {
    if ((isAssistant && !widget.prefs.collapseLongMessages) ||
        editing ||
        _displayContent.length <= kLongMessageChars) {
      return message;
    }
    final height = MediaQuery.textScalerOf(context)
        .scale(kCollapsedMessageHeight);
    return bistreColumn(
      [
        if (_longOpen)
          message
        else
          ClipRect(
            child: SingleChildScrollView(
              physics: const NeverScrollableScrollPhysics(),
              child: message,
            ).constrain(maxHeight: height),
          ),
        EngravedButton(
          label: l10n.t(
            _longOpen ? L10nKey.chatActionShowLess : L10nKey.chatActionShowMore,
          ),
          compact: true,
          expanded: _longOpen,
          onPressed: () => setState(() => _longOpen = !_longOpen),
        ),
      ],
      spacing: BistreSpacing.s4,
      start: true,
    );
  }

  Widget _phoneBar(
    Widget bar, {
    EdgeInsetsGeometry pad = const EdgeInsetsDirectional.only(top: 6),
  }) => pad.pad(bar);

  Widget _buildActionBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isAssistant,
    bool phone,
  ) {
    final btn = passageActionBuilder(l10n);
    final branch = widget.branchInfo;
    // Controls appear when needed (DESIGN §1.1): hidden visually at rest on desktop
    // while remaining in the semantics tree, revealed on hover or focus-within.
    // Sibling branch switchers stay subtly legible at rest outside the hidden group.
    final baseShow =
        _focused ||
        _actionFocusWithin ||
        editing ||
        _revealed ||
        _moreActionsOpen ||
        widget.showActionsAtRest;

    final branchPager = branch != null && widget.onBranchDelta != null
        ? buildPassageBranchPager(
            theme,
            l10n,
            index: branch.index,
            total: branch.total,
            onDelta: widget.onBranchDelta!,
            comparing: widget.isComparingBranch,
            onToggleCompare: widget.onToggleBranchCompare,
          )
        : null;

    // A hidden action never takes a pointer tap (Regenerate is a paid call);
    // hover is isolated via ValueListenableBuilder so hovering never rebuilds PassageItem.
    final actionsWrap = bistreWrap(
      [
        if (!isAssistant && widget.onEditResend != null && !editing)
          ?btn(BistreUiIcon.edit, L10nKey.chatActionEdit, _startEdit, size: 14),
        if (widget.onCopy != null)
          ?btn(
            copiedFeedback ? BistreUiIcon.check : BistreUiIcon.copy,
            copiedFeedback ? L10nKey.chatActionCopied : L10nKey.chatActionCopy,
            _copyMessage,
            size: 14,
            color: copiedFeedback ? theme.accentBrass : null,
          ),
        if (widget.onSpeak case final onSpeak?)
          buildPassageSpeakButton(
            widget.node.id,
            widget.isSpeaking,
            widget.speakingNodeIdListenable,
            onSpeak,
          ),
        if (widget.onRegenerate case final regenerate?)
          ?btn(
            _regenerateArmed ? BistreUiIcon.check : BistreUiIcon.refresh,
            _regenerateArmed
                ? L10nKey.chatActionRegenerateConfirm
                : L10nKey.chatActionRegenerate,
            () {
              final arm =
                  widget.prefs.confirmBeforeRegenerating && !_regenerateArmed;
              setState(() => _regenerateArmed = arm);
              if (!arm) regenerate();
            },
            size: 14,
            color: _regenerateArmed ? theme.accentWax : null,
          ),
        if (isAssistant && _canRegenerateWithModel)
          if (_pickerMounted)
            regenerateWithModelTrigger(
              controller: widget.controller!,
              slot: _pickerSlot(phone),
              onModelSelected: _handleRegenerateWithModel,
            )
          else
            ?btn(
              BistreUiIcon.chevronDown,
              L10nKey.chatActionRegenerateWithModel,
              () => _showModelPicker(phone),
              size: 12,
              active: false,
              expanded: false,
            ),
        if (!editing)
          BistreOverflowMenuButton(
            semanticsLabel: l10n.t(L10nKey.chatActionMore),
            dimension: 28,
            reduceMotionOverride: widget.reduceMotionOverride,
            onOpenChanged: (open) {
              if (_moreActionsOpen != open && mounted) {
                setState(() => _moreActionsOpen = open);
              }
            },
            menuBuilder: (_, close) => contextMenuEntryList(
              buildPassageMenuEntries(
                w: widget,
                l10n: l10n,
                onStartEdit: _startEdit,
                onRegenerateWithModel: _openModelPicker(phone),
              ),
              (e) {
                if (e.destructive) BistreHaptics.destructive();
                close(immediate: true);
                e.onSelected!();
              },
              autofocusFirst: true,
            ),
          ),
      ],
      alignment: phone ? WrapAlignment.start : WrapAlignment.end,
      center: true,
    );
    final hiddenActions = ValueListenableBuilder<bool>(
      valueListenable: _hovered,
      child: actionsWrap,
      builder: (_, hovered, child) => RestAccessibleActions(
        visible: baseShow || hovered,
        collapseWhenHidden: false,
        onFocusWithinChanged: (v) {
          if (_actionFocusWithin != v) setState(() => _actionFocusWithin = v);
        },
        child: child!,
      ),
    );
    final Widget bar;
    if (branchPager == null) {
      bar = hiddenActions;
    } else if (phone) {
      bar = LabelControlLayout(
        label: hiddenActions,
        control: branchPager,
        gap: 6,
        stackGap: 4,
        minLabelWidth: double.infinity,
        alignStackedControlEnd: true,
      );
    } else {
      bar = bistreWrap(
        [hiddenActions, branchPager],
        spacing: 6,
        runSpacing: 4,
        alignment: WrapAlignment.end,
        center: true,
      );
    }
    return BistreLiveStatus(
      excludeSemantics: false,
      announcement: copiedFeedback
          ? l10n.t(L10nKey.chatActionCopied)
          : _regenerateArmed
          ? l10n.t(L10nKey.chatActionRegenerateConfirm)
          : '',
      child: bar,
    );
  }

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }
}
