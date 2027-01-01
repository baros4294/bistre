part of 'folio_composer.dart';

extension _FolioComposerBars on _FolioComposerState {
  void _submitFromButton(BistreLocalizationController l10n, [String? lane]) =>
      unawaited(
        _session.submit(l10n, fromSendButton: true, steeringLane: lane),
      );

  Widget _buildActionBar(
    BistreLocalizationController l10n,
    EngineModelCatalogInfo? info, {
    required bool compact,
    required bool short,
    required double scale,
  }) {
    final ctrl = widget.controller;
    final voice = ctrl.voiceController;
    final pendingCount = ctrl.pendingSteering.length;
    List<Widget> trailingFor(bool c) => <Widget>[
      ValueListenableBuilder<int>(
        valueListenable: ctrl.voiceControlsState,
        builder: (context, _, _) => ComposerDesktopTrailingActions(
          textController: _session.textController,
          hasTextListenable: _session.hasNonEmptyText,
          submittingListenable:
              ctrl.composerDraftController.submittingListenable,
          hasAttachments: ctrl.attachments.isNotEmpty,
          pendingQueueCount: pendingCount,
          streaming: ctrl.isStreaming,
          dictating: voice.dictatingActive || voice.dictatingTranscribing,
          canDictate: BistreHostBridge.canDictateOrCaptureMic,
          canCaptureMic: BistreHostBridge.canCaptureMic,
          liveVoiceActive: voice.liveVoiceActive,
          compact: c,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onSend: () => _submitFromButton(l10n),
          onSteerNow: () => _submitFromButton(l10n, 'steer'),
          onStop: () =>
              unawaited(ctrl.composerDraftController.cancelStreaming()),
          onDictate: () => unawaited(_session.dictate()),
          onToggleLive: () => unawaited(voice.toggleLiveVoiceSession()),
        ),
      ),
    ];
    List<Widget> leadingFor(bool c, {bool spaced = false}) => <Widget>[
      ComposerAddControl(
        controller: ctrl,
        onInsertTrigger: _session.insertTrigger,
        compact: c,
      ),
      if (ctrl.hasConfiguredProvider && ctrl.activeProvider != null) ...[
        if (spaced) const SizedBox(width: 4),
        ComposerModelPill(controller: ctrl, compact: c),
      ],
    ];
    if (compact) {
      final hasModel =
          ctrl.hasConfiguredProvider && ctrl.activeProvider != null;
      final mediaCompact = buildComposerMediaControl(ctrl, info, compact: true);
      final showInlineModel = short && hasModel;
      return BistreSpacing.steb(8, short ? 0 : 2, 8, short ? 0 : 6).pad(
        FocusTraversalGroup(
          child: ComposerToolbarLayout(
            key: const Key('composer_action_bar'),
            minHeight: short ? 32 : 38,
            minLeadingWidth:
                44.0 +
                (showInlineModel ? 96.0 : 0.0) +
                (mediaCompact != null ? 68.0 : 0.0),
            gap: 6,
            trailingGap: 4,
            rowGap: 4,
            leading: bistreRow([
              ComposerAddControl(
                controller: ctrl,
                onInsertTrigger: _session.insertTrigger,
                compact: true,
              ),
              if (showInlineModel)
                ComposerModelPill(controller: ctrl, compact: true).flexible,
              ?mediaCompact,
            ], spacing: 6),
            gauge: _gauge(true),
            trailing: bistreRow(trailingFor(true)),
          ),
        ),
      );
    }
    return BistreSpacing.steb(8, short ? 0 : 2, 8, short ? 4 : 6).pad(
      ComposerToolbar(
        key: const Key('composer_action_bar'),
        minHeight: short ? 32 : 36,
        measureKey: (
          scale,
          l10n.activeLocale,
          ctrl.activeProviderModelDisplay,
          ctrl.activeThreadMode == 'plan',
          isExplicitThinkingValue(ctrl.settings.reasoningEffort),
          info?.writesText,
          info?.reasoning,
          info?.hasMediaChoices,
          pendingCount,
        ),
        gauge: (c) => _gauge(c || scale >= kHeaderStackTextScale),
        leading: (c) => <Widget>[
          ...leadingFor(c, spaced: true),
          ...buildComposerModelControls(ctrl, info, compact: c),
        ],
        trailing: trailingFor,
      ),
    );
  }
}
