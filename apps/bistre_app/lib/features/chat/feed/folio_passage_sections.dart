part of 'folio_passage_item.dart';

void _passageNoopLink(String _) {}

/// Builds a compact tonal context reference chip shown above a user passage.
Widget buildPassageContextChip(BistreThemeData theme, EngineContextChip chip) {
  final icon = switch (chip.kind) {
    'file' => BistreUiIcon.document,
    'folder' || 'mount' => BistreUiIcon.folder,
    'diff' => BistreUiIcon.code,
    'memory' => BistreUiIcon.bookOpen,
    'thread' => BistreUiIcon.chat,
    'mcp' => BistreUiIcon.server,
    _ => BistreUiIcon.document,
  };
  return Semantics(
    label: chip.displayLabel,
    child: bistrePanel(
      theme.bgSurface,
      radius: BistreRadius.tiny,
      border: theme.reducedEffects ? theme.borderControl : null,
      padding: BistreSpacing.xy(7, 3),
      child: bistreRow([
        icon.glyph(11, theme.accentBrass),
        Flexible(
          child: InkText.caption(
            chip.displayLabel,
            color: theme.inkSecondary,
            singleLine: true,
            textDirection: TextDirection.ltr,
          ),
        ),
      ], spacing: 5),
    ),
  );
}

extension _PassageSections on _PassageItemState {
  Widget _buildInlineEditor(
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
    BistreLocalizationController l10n,
    NodeUsageMeta usage,
  ) {
    if (!usage.hasTokens && usage.costMicros <= 0) {
      return const SizedBox.shrink();
    }
    final hasCost = usage.costMicros > 0;
    final args = <String, Object?>{
      'input': usage.inputTokens,
      'output': usage.outputTokens,
      'cost': hasCost
          ? formatMicrosUsd(
              usage.costMicros,
              showSubCent: true,
              isolateLtr: l10n.textDirection == TextDirection.rtl,
            )
          : '',
    };
    return bistreRow([
      UsageDetailsPill(
        usage: usage,
        turnUsage: widget.renderTurn?.turnUsage,
        summaryText: l10n.t(
          hasCost ? L10nKey.chatTokensMetaCost : L10nKey.chatTokensMeta,
          args,
        ),
        spokenLabel: l10n.t(
          hasCost ? L10nKey.chatTokensSpokenCost : L10nKey.chatTokensSpoken,
          args,
        ),
        reduceMotionOverride: widget.reduceMotionOverride,
      ).align(AlignmentDirectional.centerStart).exp,
      if (!usage.costKnown && usage.hasTokens)
        CostUnavailableButton(usage: usage),
    ], max: true);
  }

  Widget _buildSpeakerHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isAssistant,
    required Widget actionBar,
    NodeUsageMeta? usage,
  }) {
    final item = widget;
    final speaker = isAssistant
        ? item.assistantName
        : (item.prefs.showUserName ? item.userName : '');
    final modelLabel =
        (usage == null || usage.modelId.isEmpty || !item.prefs.showModelName)
        ? null
        : (!item.prefs.showProviderAfterModel || usage.providerName.isEmpty)
        ? l10n.isolate(usage.modelId)
        : l10n.t(L10nKey.shellModelOnProvider, {
            'model': l10n.isolate(usage.modelId),
            'provider': l10n.isolate(usage.providerName),
          });
    final timeLabel = item.prefs.showUserTimestamp && item.node.createdAtMs > 0
        ? l10n.formatClockTime(
            DateTime.fromMillisecondsSinceEpoch(item.node.createdAtMs),
          )
        : null;
    final isRtl = Directionality.maybeOf(context) == TextDirection.rtl;
    final metaStyle =
        BistreTypography.codeBlock(
          theme.inkMuted,
          config: theme.typography,
          tabularFigures: true,
        ).copyWith(
          fontSize: (theme.typography.baseFontSizePx - 3.0).clamp(10.5, 16.0),
          height: 1.35,
        );
    final showLeadingIcon = !isAssistant || item.prefs.showModelIcon;
    return bistreRow(
      [
        if (showLeadingIcon)
          if (isAssistant)
            LabIcon(
              iconSlug: usage?.iconSlug.isNotEmpty == true
                  ? usage!.iconSlug
                  : item.activeProvider?.iconSlug,
              customIconPath: item.activeProvider?.customIconPath,
              dialect: item.activeProvider?.dialect,
              providerName: usage?.providerName.isNotEmpty == true
                  ? usage!.providerName
                  : item.activeProvider?.name,
              modelId: usage?.modelId,
              size: 16,
            )
          else if (item.prefs.showUserAvatar && item.userAvatarPath.isNotEmpty)
            UserAvatarThumb(
              path: item.userAvatarPath,
              size: 18,
              fallbackIcon: BistreUiIcon.user,
              fallbackColor: theme.inkSecondary,
            )
          else
            BistreUiIcon.user.glyph(14, theme.inkSecondary),
        LabelControlLayout(
          gap: BistreSpacing.s8,
          stackGap: BistreSpacing.s4,
          minLabelWidth: 72,
          control: actionBar,
          label: Wrap(
            spacing: BistreSpacing.s8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (speaker.isNotEmpty)
                Text(
                  l10n.isolate(speaker),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: isAssistant
                      ? BistreTypography.titleMedium(
                          theme.inkPrimary,
                          config: theme.typography,
                          isRtl: isRtl,
                        ).copyWith(
                          fontSize: (theme.typography.baseFontSizePx + 1.5)
                              .clamp(14.5, 22.0),
                          height: 1.25,
                        )
                      : BistreTypography.labelStrong(
                          theme.inkSecondary,
                          config: theme.typography,
                          isRtl: isRtl,
                        ),
                ),
              if (modelLabel != null)
                Text(
                  modelLabel,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: metaStyle,
                ),
              if (timeLabel != null)
                Text(
                  timeLabel,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: metaStyle,
                ),
            ],
          ),
        ).exp,
      ],
      spacing: BistreSpacing.s8,
      max: true,
    ).constrain(minHeight: isAssistant && !isPhoneWidth(context) ? 32 : 0);
  }

  Widget _collapsedIfLong(
    BuildContext context,
    Widget message,
    BistreLocalizationController l10n,
    bool isAssistant,
  ) {
    if ((isAssistant && !widget.prefs.collapseLongMessages) ||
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
          onPressed: _toggleLongOpen,
        ),
      ],
      spacing: BistreSpacing.s4,
      start: true,
    );
  }

  Widget _buildReadBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isAssistant,
    NodeUsageMeta? usage,
  ) {
    final item = widget;
    final text = _displayContent;
    final chips = _effectiveContextChips;
    return bistreColumn([
      if (item.renderTurn case final rt? when isAssistant && rt.hasSteps)
        UnifiedThinkingToolDrawer(
          steps: renderStepsToTimeline(rt.steps, item.node.threadId),
          totalDurationMs: rt.totalDurationMs,
          hasSignature: rt.hasSignature,
          autoCollapse: item.prefs.autoCollapseThinking,
          renderMath: item.prefs.renderMathFormulas,
          foldCodeBlocks: item.prefs.autoCollapseCodeBlocks,
          reduceMotionOverride: item.reduceMotionOverride,
          onCopyCode: item.onCopyCode,
          onQuoteThinking: item.onQuoteThinking,
          onRewindCheckpoint: item.onRewindCheckpoint,
          onOpenLink: item.onOpenLink,
          onOpenAttachment: item.onOpenAttachment,
          attachmentPathResolver: item.attachmentPath,
        ),
      if (!isAssistant && chips.isNotEmpty)
        bistreVerticalList(
          [for (final c in chips) buildPassageContextChip(theme, c)],
          key: const ValueKey<String>('passage_context_chips_list'),
          padding: BistreSpacing.only(b: 6),
        ),
      if (!isAssistant && !item.prefs.renderUserMarkdown)
        _collapsedIfLong(
          context,
          buildHighlightedPlainText(context, text),
          l10n,
          isAssistant,
        )
      else if (!isAssistant || text.trim().isNotEmpty)
        _collapsedIfLong(
          context,
          MarkdownFolioView(
            onSaveCode: _handleSaveCode,
            onOpenLink: item.onOpenLink,
            markdown: text,
            onCopyCode: item.onCopyCode,
            renderMath: item.prefs.renderMathFormulas,
            foldCodeBlocks: item.prefs.autoCollapseCodeBlocks,
            sources: item.sources,
            reduceMotionOverride: item.reduceMotionOverride,
          ),
          l10n,
          isAssistant,
        ),
      if (isAssistant && item.node.isIncomplete)
        BistreSpacing.only(t: 8).pad(
          bistreRow(
            [
              BistreUiIcon.info.glyph(13, theme.statusWarn),
              InkText.caption(
                l10n.t(
                  item.node.truncated
                      ? L10nKey.chatTruncatedReply
                      : L10nKey.chatIncompleteReply,
                ),
                color: theme.inkSecondary,
              ).exp,
              if (item.onContinue case final onContinue?)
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
      if (item.node.attachments.isNotEmpty &&
          (isAssistant || item.prefs.showSentFiles))
        BistreSpacing.only(t: 8).pad(
          SentAttachmentStrip(
            attachments: item.node.attachments,
            attachmentPath: item.attachmentPath,
            audioSession:
                item.controller?.threadTransferController.audioSession,
            frameless: !isAssistant,
            reduceMotionOverride: item.reduceMotionOverride,
            onOpenAttachment: item.onOpenAttachment,
          ),
        ),
      if (isAssistant &&
          item.showTokenMetrics &&
          usage != null &&
          (usage.hasTokens || usage.modelId.isNotEmpty)) ...[
        const SizedBox(height: 12),
        FolioFadeSlide(
          beginOffset: const Offset(0, 0.08),
          fade: true,
          reduceMotionOverride: item.reduceMotionOverride,
          child: _buildMetricsFooter(l10n, usage),
        ),
      ],
      if (isAssistant && item.sources.isNotEmpty)
        InlineSourcesDrawer(
          sources: item.sources,
          reduceMotionOverride: item.reduceMotionOverride,
          onOpenLink: item.onOpenLink ?? _passageNoopLink,
          onCopyLink: item.onCopyCode,
        ),
    ]);
  }
}
