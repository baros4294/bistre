part of 'folio_message_feed.dart';

/// Longest message you sent that shows in full at once (characters); a longer one opens
/// with Show more.
const int kLongMessageChars = 3000;

/// Height a collapsed long message shows, in logical pixels at 100% text.
const double kCollapsedMessageHeight = 220;

class _PassageItem extends StatefulWidget {
  const _PassageItem({
    required this.node,
    required this.onOpenAttachment,
    this.attachmentPath,
    this.userName = '',
    this.userAvatarPath = '',
    required this.assistantName,
    required this.activeProvider,
    required this.layoutMode,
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
    this.onContinue,
    required this.onDelete,
    required this.onBranchDelta,
    this.isPinnedReply = false,
    this.onTogglePinReply,
    this.onInspectTurnDetails,
    this.onTranslate,
    this.sources = const <EngineGroundingSource>[],
    this.onOpenLink,
    this.turnGroup,
    this.onRewindCheckpoint,
    this.isSpeaking = false,
    this.onSpeak,
    this.isExcluded = false,
    this.onToggleExcluded,
    this.onEditReply,
  });

  final EngineNode node;

  /// Opens a file sent with this message.
  final ValueChanged<EngineNodeAttachment> onOpenAttachment;

  /// Where a sent file is on disk; with it, a sent picture shows as a thumbnail.
  final String Function(EngineNodeAttachment)? attachmentPath;

  /// Settings > Your name; empty shows the plain `You` label.
  final String userName;
  final String userAvatarPath;
  final String assistantName;
  final EngineProvider? activeProvider;
  final FolioLayoutMode layoutMode;
  final bool showTokenMetrics;

  /// Settings > Appearance display choices (each one is read here).
  final UiDisplayPrefs prefs;
  final bool isPinnedContextStart;
  final bool isPinnedReply;
  final BranchSlotInfo? branchInfo;
  final bool showBottomDivider;
  final bool reduceMotionOverride;

  /// Touch screens have no hover: the newest turns keep their actions visible.
  final bool showActionsAtRest;
  final VoidCallback onCopy;
  final VoidCallback? onCopyPlain;
  final VoidCallback? onBranchNewChat;

  /// Saves this reply as one of Bistre's skills.
  final VoidCallback? onSaveAsSkill;
  final ValueChanged<String> onCopyCode;
  final Future<void> Function(String code, String language) onSaveCode;
  final VoidCallback onReply;
  final ValueChanged<String> onQuoteThinking;
  final VoidCallback? onToggleContextPin;
  final VoidCallback? onTogglePinReply;
  final VoidCallback? onInspectTurnDetails;
  final VoidCallback? onTranslate;

  /// Web pages this reply used; rendered in an inline expandable `N Sources` drawer.
  final List<EngineGroundingSource> sources;
  final ValueChanged<String>? onOpenLink;
  final TurnGroup? turnGroup;
  final ValueChanged<String>? onRewindCheckpoint;
  final bool isSpeaking;
  final VoidCallback? onSpeak;
  final Future<bool> Function(String edited)? onEditResend;

  /// Left out of the chat's context: shown dimmed, never sent.
  final bool isExcluded;
  final VoidCallback? onToggleExcluded;

  /// Saves the edited text as a new version of this reply.
  final Future<bool> Function(String edited)? onEditReply;
  final VoidCallback? onRegenerate;
  final VoidCallback? onContinue;
  final VoidCallback? onDelete;
  final ValueChanged<int>? onBranchDelta;

  @override
  State<_PassageItem> createState() => _PassageItemState();
}

class _PassageItemState extends State<_PassageItem>
    with AutomaticKeepAliveClientMixin<_PassageItem> {
  bool _hovered = false;
  bool _focused = false;

  /// Touch screens have no hover: a tap on the message shows or hides its actions.
  bool _revealed = false;
  bool _editing = false;
  bool _saving = false;
  bool _moreActionsOpen = false;

  /// A long message you sent shows its start until opened (`kLongMessageChars`).
  bool _longOpen = false;

  /// Settings > Confirm before regenerating: the first press arms Regenerate.
  bool _regenerateArmed = false;
  bool _copiedMessage = false;
  Timer? _copiedReset;
  final TextEditingController _editCtrl = TextEditingController();
  final FocusNode _editFocus = FocusNode();

  @override
  void dispose() {
    _copiedReset?.cancel();
    _editCtrl.dispose();
    _editFocus.dispose();
    super.dispose();
  }

  void _copyMessage() {
    widget.onCopy();
    _copiedReset?.cancel();
    setState(() => _copiedMessage = true);
    _copiedReset = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copiedMessage = false);
    });
  }

  /// An open inline edit keeps its card alive, so scrolling it out of view (with the
  /// focus elsewhere) never throws the half-written text away.
  @override
  bool get wantKeepAlive => _editing;

  void _setEditing(bool editing) {
    setState(() => _editing = editing);
    updateKeepAlive();
  }

  void _startEdit() {
    _editCtrl.text = widget.node.content;
    _setEditing(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _editFocus.requestFocus();
    });
  }

  Future<void> _submitEdit() async {
    if (_saving) return;
    final cb = widget.node.role == 'assistant'
        ? widget.onEditReply
        : widget.onEditResend;
    if (cb == null) return;
    setState(() => _saving = true);
    try {
      final ok = await cb(_editCtrl.text);
      if (ok && mounted) {
        _setEditing(false);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final isAssistant = widget.node.role == 'assistant';
    // With Show your name off, your messages keep their picture, time, and actions.
    final speaker = isAssistant
        ? widget.assistantName
        : !widget.prefs.showUserName
        ? ''
        : widget.userName.isNotEmpty
        ? widget.userName
        : l10n.t(L10nKey.shellRoleUser);
    final usage = isAssistant ? widget.node.usageMeta : null;
    final actionBar = _buildActionBar(theme, l10n, isAssistant);

    final readBody = _editing
        ? _buildInlineEditor(theme, l10n, isAssistant)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (isAssistant &&
                  widget.turnGroup != null &&
                  widget.turnGroup!.hasSteps)
                UnifiedThinkingToolDrawer(
                  steps: widget.turnGroup!.steps,
                  totalDurationMs: widget.turnGroup!.totalDurationMs,
                  hasSignature: widget.turnGroup!.hasSignature,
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
              if (!isAssistant && !widget.prefs.renderUserMarkdown)
                _collapsedIfLong(
                  InkText(widget.node.content, color: theme.inkPrimary),
                  l10n,
                  isAssistant,
                )
              else if (!isAssistant || widget.node.content.trim().isNotEmpty)
                _collapsedIfLong(
                  MarkdownFolioView(
                    onSaveCode: (code, language) =>
                        unawaited(widget.onSaveCode(code, language)),
                    markdown: widget.node.content,
                    onCopyCode: widget.onCopyCode,
                    renderMath: widget.prefs.renderMathFormulas,
                    foldCodeBlocks: widget.prefs.autoCollapseCodeBlocks,
                  ),
                  l10n,
                  isAssistant,
                ),
              if (isAssistant && widget.node.isIncomplete)
                Padding(
                  padding: const EdgeInsetsDirectional.only(top: 8),
                  child: Row(
                    children: [
                      BistreIcon(
                        BistreUiIcon.info,
                        size: 13,
                        color: theme.statusWarn,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: InkText(
                          l10n.t(
                            widget.node.truncated
                                ? L10nKey.chatTruncatedReply
                                : L10nKey.chatIncompleteReply,
                          ),
                          role: InkTextRole.captionMeta,
                          color: theme.inkSecondary,
                        ),
                      ),
                      if (widget.onContinue != null) ...[
                        const SizedBox(width: 8),
                        EngravedButton(
                          label: l10n.t(L10nKey.chatActionContinue),
                          primary: true,
                          compact: true,
                          onPressed: widget.onContinue,
                        ),
                      ],
                    ],
                  ),
                ),
              // The files sent with this message, each opening its preview. A reply's
              // own pictures and media always show: they are the reply.
              if (widget.node.attachments.isNotEmpty &&
                  (isAssistant || widget.prefs.showSentFiles))
                Padding(
                  padding: const EdgeInsetsDirectional.only(top: 8),
                  child: Wrap(
                    spacing: BistreSpacing.s8,
                    runSpacing: BistreSpacing.s4,
                    children: [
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
                  ),
                ),
              if (isAssistant &&
                  widget.showTokenMetrics &&
                  usage != null &&
                  (usage.hasTokens || usage.modelId.isNotEmpty)) ...[
                const SizedBox(height: 10),
                _buildMetricsFooter(theme, l10n, usage),
              ],
              if (isAssistant && widget.sources.isNotEmpty)
                InlineSourcesDrawer(
                  sources: widget.sources,
                  reduceMotionOverride: widget.reduceMotionOverride,
                  onOpenLink: (url) => widget.onOpenLink?.call(url),
                  onCopyLink: widget.onCopyCode,
                ),
            ],
          );
    // A left-out message stays readable, muted via theme tokens (zero `Opacity` saveLayer).
    final contentBody = widget.isExcluded && !_editing
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkText(
                l10n.t(L10nKey.chatExcludedNote),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
              const SizedBox(height: BistreSpacing.s4),
              DecoratedBox(
                decoration: BoxDecoration(
                  border: BorderDirectional(
                    start: BorderSide(color: theme.borderHairline, width: 2),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 10),
                  child: BistreTheme(
                    data: _excludedMutedTheme(theme),
                    child: readBody,
                  ),
                ),
              ),
            ],
          )
        : readBody;

    final phone = isPhoneWidth(context);
    final headerActions = phone ? const SizedBox.shrink() : actionBar;
    final Widget inner;
    if (widget.layoutMode == FolioLayoutMode.bubbles) {
      if (isAssistant) {
        // DESIGN §1.1: the bubble holds only the message; who spoke sits above it,
        // and on phone action controls move below so long model names never clip.
        inner = Padding(
          padding: const EdgeInsetsDirectional.symmetric(vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
                child: _buildSpeakerHeader(
                  theme,
                  speaker,
                  true,
                  usage,
                  headerActions,
                ),
              ),
              const SizedBox(height: 6),
              FolioSurface(
                tone: FolioTone.elevated,
                padding: phone
                    ? const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 12)
                    : const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 14),
                borderRadius: 14,
                boxShadow: theme.cardShadow,
                child: contentBody,
              ),
              if (phone)
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    top: 4,
                    start: 4,
                    end: 4,
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: actionBar,
                  ),
                ),
            ],
          ),
        );
      } else {
        inner = Align(
          alignment: AlignmentDirectional.centerEnd,
          child: Padding(
            padding: EdgeInsetsDirectional.only(
              top: 6,
              bottom: 6,
              start: phone ? 28 : 48,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  IntrinsicWidth(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsetsDirectional.symmetric(
                            horizontal: 4,
                          ),
                          child: _buildSpeakerHeader(
                            theme,
                            speaker,
                            false,
                            null,
                            headerActions,
                          ),
                        ),
                        const SizedBox(height: 4),
                        FolioSurface(
                          padding: phone
                              ? const EdgeInsetsDirectional.fromSTEB(
                                  12,
                                  9,
                                  12,
                                  9,
                                )
                              : const EdgeInsetsDirectional.fromSTEB(
                                  15,
                                  10,
                                  15,
                                  10,
                                ),
                          customBorderRadius:
                              const BorderRadiusDirectional.only(
                                topStart: Radius.circular(16),
                                topEnd: Radius.circular(4),
                                bottomStart: Radius.circular(16),
                                bottomEnd: Radius.circular(16),
                              ),
                          child: contentBody,
                        ),
                      ],
                    ),
                  ),
                  if (phone)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(top: 4, end: 2),
                      child: actionBar,
                    ),
                ],
              ),
            ),
          ),
        );
      }
    } else if (!isAssistant) {
      inner = Padding(
        padding: const EdgeInsetsDirectional.only(
          top: BistreSpacing.s8,
          bottom: BistreSpacing.s12,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.bgSurface.withValues(
              alpha: theme.isDark ? 0.58 : 0.65,
            ),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: phone
                ? const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 12)
                : const EdgeInsetsDirectional.fromSTEB(16, 12, 14, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildSpeakerHeader(theme, speaker, false, null, headerActions),
                const SizedBox(height: 6),
                contentBody,
                if (phone)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(top: 6),
                    child: actionBar,
                  ),
              ],
            ),
          ),
        ),
      );
    } else {
      inner = Padding(
        padding: const EdgeInsetsDirectional.only(
          top: BistreSpacing.s8,
          bottom: BistreSpacing.s16,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildSpeakerHeader(theme, speaker, true, usage, headerActions),
            const SizedBox(height: 10),
            contentBody,
            if (phone)
              Padding(
                padding: const EdgeInsetsDirectional.only(top: 6),
                child: actionBar,
              ),
            if (widget.showBottomDivider) ...[
              const SizedBox(height: BistreSpacing.s24),
              const FolioDivider(),
            ],
          ],
        ),
      );
    }

    return FocusableActionDetector(
      onShowHoverHighlight: (v) => setState(() => _hovered = v),
      onShowFocusHighlight: (v) => setState(() => _focused = v),
      child: ContextMenuRegion(
        entries: _editing
            ? const <ContextMenuEntry>[]
            : _buildPassageMenuEntries(l10n, isAssistant),
        child: isTouchPlatform
            ? GestureDetector(
                onTap: () => setState(() => _revealed = !_revealed),
                child: inner,
              )
            : inner,
      ),
    );
  }

  Widget _buildInlineEditor(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isAssistant,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        QuillInput(
          controller: _editCtrl,
          focusNode: _editFocus,
          placeholder: l10n.t(L10nKey.shellComposerPlaceholder),
          maxLines: 6,
          submitOnEnter: false,
          onSubmitted: () => unawaited(_submitEdit()),
        ),
        const SizedBox(height: 8),
        // Wraps so a long save label at phone width or 200% text moves to its own line.
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            EngravedButton(
              label: l10n.t(L10nKey.threadCancel),
              compact: true,
              onPressed: () => _setEditing(false),
            ),
            EngravedButton(
              label: l10n.t(
                isAssistant
                    ? L10nKey.chatActionSaveVersion
                    : L10nKey.chatActionSaveResend,
              ),
              primary: true,
              compact: true,
              onPressed: _saving ? null : () => unawaited(_submitEdit()),
            ),
          ],
        ),
      ],
    );
  }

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
          ? FolioController.formatMicrosUsd(usage.costMicros, showSubCent: true)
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

    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: UsageDetailsPill(
              usage: usage,
              turnUsage: widget.turnGroup?.turnUsage,
              summaryText: summary,
              spokenLabel: spoken,
              reduceMotionOverride: widget.reduceMotionOverride,
            ),
          ),
        ),
        if (!usage.costKnown && usage.hasTokens)
          CostUnavailableButton(usage: usage),
      ],
    );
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
    return l10n.t(L10nKey.shellModelOnProvider, <String, Object?>{
      'model': l10n.isolate(usage.modelId),
      'provider': l10n.isolate(usage.providerName),
    });
  }

  static String _formatClockTime(int epochMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs);
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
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
        ? _formatClockTime(widget.node.createdAtMs)
        : null;
    final showLeadingIcon = !isAssistant || widget.prefs.showModelIcon;
    return Row(
      children: [
        if (showLeadingIcon) ...[
          if (isAssistant)
            LabIcon(
              iconSlug: (usage != null && usage.iconSlug.isNotEmpty)
                  ? usage.iconSlug
                  : widget.activeProvider?.iconSlug,
              customIconPath: widget.activeProvider?.customIconPath,
              dialect: widget.activeProvider?.dialect,
              providerName: (usage != null && usage.providerName.isNotEmpty)
                  ? usage.providerName
                  : widget.activeProvider?.name,
              modelId: usage?.modelId,
              size: 15,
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
            BistreIcon(BistreUiIcon.user, size: 14, color: theme.inkSecondary),
          const SizedBox(width: BistreSpacing.s8),
        ],
        // One line: the name, then the model label, which shortens first. The free room
        // stays before the actions, so they sit at the end of the row; when even a short
        // name cannot sit beside them (a phone at 200% text) they drop below it.
        Expanded(
          child: LabelControlLayout(
            gap: BistreSpacing.s8,
            stackGap: BistreSpacing.s4,
            minLabelWidth: 72,
            control: actionBar,
            label: Text.rich(
              TextSpan(
                children: <InlineSpan>[
                  if (speaker.isNotEmpty)
                    TextSpan(
                      text: l10n.isolate(speaker),
                      style: BistreTypography.labelStrong(
                        isAssistant ? theme.inkPrimary : theme.inkSecondary,
                        config: theme.typography,
                      ),
                    ),
                  if (_modelLabel(usage) case final label?) ...[
                    const WidgetSpan(child: SizedBox(width: BistreSpacing.s8)),
                    TextSpan(
                      text: label,
                      style: BistreTypography.captionMeta(
                        theme.inkMuted,
                        config: theme.typography,
                      ),
                    ),
                  ],
                  if (timeLabel != null) ...[
                    if (speaker.isNotEmpty)
                      const WidgetSpan(
                        child: SizedBox(width: BistreSpacing.s8),
                      ),
                    TextSpan(
                      text: timeLabel,
                      style: BistreTypography.captionMeta(
                        theme.inkMuted,
                        config: theme.typography,
                      ),
                    ),
                  ],
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ],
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
        _editing ||
        widget.node.content.length <= kLongMessageChars) {
      return message;
    }
    final height = MediaQuery.textScalerOf(context)
        .scale(kCollapsedMessageHeight);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_longOpen)
          message
        else
          ClipRect(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: height),
              child: SingleChildScrollView(
                physics: const NeverScrollableScrollPhysics(),
                child: message,
              ),
            ),
          ),
        const SizedBox(height: BistreSpacing.s4),
        EngravedButton(
          label: l10n.t(
            _longOpen ? L10nKey.chatActionShowLess : L10nKey.chatActionShowMore,
          ),
          compact: true,
          onPressed: () => setState(() => _longOpen = !_longOpen),
        ),
      ],
    );
  }

  Widget _actionBtn(
    BistreUiIcon icon,
    String label,
    VoidCallback? onPressed, {
    double size = 13,
    bool active = false,
    Color? color,
  }) => BistreIconButton(
    icon: icon,
    size: size,
    dimension: 28,
    active: active,
    color: color,
    semanticsLabel: label,
    onPressed: onPressed,
  );

  Widget _buildActionBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isAssistant,
  ) {
    final branch = widget.branchInfo;
    // Controls appear when needed (DESIGN §1.1): hidden at rest on pointer
    // devices, revealed on hover or keyboard focus (focusing a hidden button reveals the bar).
    final alwaysShow =
        branch != null ||
        _hovered ||
        _focused ||
        _editing ||
        _revealed ||
        widget.showActionsAtRest;

    // A hidden action never takes a tap (Regenerate is a paid call); Visibility keeps stable
    // layout height with zero `AnimatedOpacity` saveLayer per message row.
    return IgnorePointer(
      ignoring: !alwaysShow,
      child: Visibility(
        visible: alwaysShow,
        maintainSize: true,
        maintainAnimation: true,
        maintainState: true,
        // The actions wrap onto a second line when they are wider than the row (a phone at
        // 200% text with every action open).
        child: Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (branch != null && widget.onBranchDelta != null) ...[
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.bgSurface,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: theme.borderHairline),
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 3,
                    vertical: 1,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      BistreIconButton(
                        icon: BistreUiIcon.chevronStart,
                        size: 12,
                        dimension: 22,
                        semanticsLabel: l10n.t(L10nKey.chatBranchPrev),
                        onPressed: branch.index > 0
                            ? () => widget.onBranchDelta!(-1)
                            : null,
                      ),
                      Padding(
                        padding: const EdgeInsetsDirectional.symmetric(
                          horizontal: 3,
                        ),
                        child: InkText(
                          l10n.t(L10nKey.chatBranchIndicator, <String, Object?>{
                            'current': branch.index + 1,
                            'total': branch.total,
                          }),
                          role: InkTextRole.captionMeta,
                          color: theme.accentBrass,
                        ),
                      ),
                      BistreIconButton(
                        icon: BistreUiIcon.chevronEnd,
                        size: 12,
                        dimension: 22,
                        semanticsLabel: l10n.t(L10nKey.chatBranchNext),
                        onPressed: branch.index + 1 < branch.total
                            ? () => widget.onBranchDelta!(1)
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
            ],
            if (!isAssistant && widget.onEditResend != null && !_editing)
              _actionBtn(
                BistreUiIcon.edit,
                l10n.t(L10nKey.chatActionEdit),
                _startEdit,
                size: 14,
              ),
            _actionBtn(
              _copiedMessage ? BistreUiIcon.check : BistreUiIcon.copy,
              l10n.t(
                _copiedMessage
                    ? L10nKey.chatActionCopied
                    : L10nKey.chatActionCopy,
              ),
              _copyMessage,
              size: 14,
              active: _copiedMessage,
              color: _copiedMessage ? theme.accentBrass : null,
            ),
            if (widget.onSpeak != null)
              _actionBtn(
                widget.isSpeaking ? BistreUiIcon.stop : BistreUiIcon.volume,
                l10n.t(
                  widget.isSpeaking
                      ? L10nKey.chatActionStop
                      : L10nKey.chatActionListen,
                ),
                widget.onSpeak,
                size: 14,
                active: widget.isSpeaking,
                color: widget.isSpeaking ? theme.accentWax : null,
              ),
            if (widget.onRegenerate case final regenerate?)
              _actionBtn(
                _regenerateArmed ? BistreUiIcon.check : BistreUiIcon.refresh,
                l10n.t(
                  _regenerateArmed
                      ? L10nKey.chatActionRegenerateConfirm
                      : L10nKey.chatActionRegenerate,
                ),
                () {
                  if (widget.prefs.confirmBeforeRegenerating &&
                      !_regenerateArmed) {
                    setState(() => _regenerateArmed = true);
                    return;
                  }
                  setState(() => _regenerateArmed = false);
                  regenerate();
                },
                size: 14,
                active: _regenerateArmed,
                color: _regenerateArmed ? theme.accentWax : null,
              ),
            if (_moreActionsOpen) ...[
              if (isAssistant)
                _actionBtn(
                  BistreUiIcon.reply,
                  l10n.t(L10nKey.chatActionReply),
                  widget.onReply,
                  size: 14,
                ),
              if (widget.onTogglePinReply != null && !_editing)
                _actionBtn(
                  widget.isPinnedReply
                      ? BistreUiIcon.pinFilled
                      : BistreUiIcon.pin,
                  l10n.t(
                    widget.isPinnedReply
                        ? L10nKey.chatUnpinReply
                        : L10nKey.chatPinReply,
                  ),
                  widget.onTogglePinReply,
                  color: widget.isPinnedReply
                      ? theme.accentBrass
                      : theme.inkMuted,
                ),
              if (widget.onToggleContextPin != null && !_editing)
                _actionBtn(
                  BistreUiIcon.branchTree,
                  l10n.t(L10nKey.chatPinContextStart),
                  widget.onToggleContextPin,
                  color: widget.isPinnedContextStart
                      ? theme.accentBrass
                      : theme.inkMuted,
                ),
              if (isAssistant && widget.onEditReply != null && !_editing)
                _actionBtn(
                  BistreUiIcon.edit,
                  l10n.t(L10nKey.chatActionEditReply),
                  _startEdit,
                ),
              if (widget.onToggleExcluded != null && !_editing)
                _actionBtn(
                  widget.isExcluded ? BistreUiIcon.eye : BistreUiIcon.eyeOff,
                  l10n.t(
                    widget.isExcluded
                        ? L10nKey.chatActionIncludeContext
                        : L10nKey.chatActionExcludeContext,
                  ),
                  widget.onToggleExcluded,
                  active: widget.isExcluded,
                ),
              if (widget.onTranslate != null && !_editing)
                _actionBtn(
                  BistreUiIcon.globe,
                  l10n.t(L10nKey.chatActionTranslate),
                  widget.onTranslate,
                ),
              if (widget.onInspectTurnDetails != null)
                _actionBtn(
                  BistreUiIcon.info,
                  l10n.t(L10nKey.chatTurnDetails),
                  widget.onInspectTurnDetails,
                ),
              if (widget.onCopyPlain != null)
                _actionBtn(
                  BistreUiIcon.document,
                  l10n.t(L10nKey.chatActionCopyPlain),
                  widget.onCopyPlain,
                ),
              if (isAssistant && widget.onSaveAsSkill != null && !_editing)
                _actionBtn(
                  BistreUiIcon.bookOpen,
                  l10n.t(L10nKey.chatActionSaveSkill),
                  widget.onSaveAsSkill,
                ),
              if (widget.onBranchNewChat != null && !_editing)
                _actionBtn(
                  BistreUiIcon.newChat,
                  l10n.t(L10nKey.chatActionBranchNewChat),
                  widget.onBranchNewChat,
                ),
              if (widget.onDelete != null && !_editing)
                _actionBtn(
                  BistreUiIcon.trash,
                  l10n.t(L10nKey.chatActionDelete),
                  widget.onDelete,
                  size: 14,
                ),
            ],
            _actionBtn(
              _moreActionsOpen ? BistreUiIcon.chevronEnd : BistreUiIcon.sliders,
              l10n.t(L10nKey.chatActionMore),
              () => setState(() => _moreActionsOpen = !_moreActionsOpen),
              active: _moreActionsOpen,
            ),
          ],
        ),
      ),
    );
  }
}
