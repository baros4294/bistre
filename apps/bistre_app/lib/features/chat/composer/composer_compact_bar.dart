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
    required double scale,
  }) {
    final ctrl = widget.controller;
    List<Widget> trailingFor(bool c) => <Widget>[
      ValueListenableBuilder<int>(
        valueListenable: ctrl.voiceControlsState,
        builder: (context, _, _) => ComposerDesktopTrailingActions(
          textController: _session.textController,
          hasTextListenable: _session.hasNonEmptyText,
          hasAttachments: ctrl.attachments.isNotEmpty,
          streaming: ctrl.isStreaming,
          dictating: ctrl.voiceController.dictatingActive,
          canDictate: BistreHostBridge.canDictateOrCaptureMic,
          canCaptureMic: BistreHostBridge.canCaptureMic,
          liveVoiceActive: ctrl.voiceController.liveVoiceActive,
          compact: c,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onSend: () => _submitFromButton(l10n),
          onSteerNow: () => _submitFromButton(l10n, 'steer'),
          onStop: () =>
              unawaited(ctrl.composerDraftController.cancelStreaming()),
          onDictate: () => unawaited(_session.dictate()),
          onToggleLive: () =>
              unawaited(ctrl.voiceController.toggleLiveVoiceSession()),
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
      final mediaCompact = buildComposerMediaControl(ctrl, info, compact: true);
      return BistreSpacing.steb(8, 2, 8, 6).pad(
        FocusTraversalGroup(
          child: ComposerToolbarLayout(
            key: const Key('composer_action_bar'),
            minHeight: 44,
            gap: 4,
            trailingGap: 4,
            rowGap: 4,
            leading: bistreWrap(
              [...leadingFor(true), ?mediaCompact],
              spacing: 4,
              runSpacing: 4,
              center: true,
            ),
            gauge: _gauge(true),
            trailing: bistreWrap(
              trailingFor(true),
              runSpacing: 4,
              alignment: WrapAlignment.end,
              center: true,
            ),
          ),
        ),
      );
    }
    return BistreSpacing.steb(8, 2, 8, 6).pad(
      ComposerToolbar(
        key: const Key('composer_action_bar'),
        minHeight: 36,
        measureKey: (
          scale,
          l10n.activeLocale,
          ctrl.activeProviderModelDisplay,
          ctrl.activeThreadMode == 'plan',
          isExplicitThinkingValue(ctrl.settings.reasoningEffort),
          info?.writesText,
          info?.reasoning,
          info?.hasMediaChoices,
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

  Widget _buildCompactRow(
    BuildContext context,
    EngineModelCatalogInfo? info,
    Widget composerField,
  ) {
    final ctrl = widget.controller;
    final l10n = BistreLocalizations.of(context);
    final bd = ctrl.contextBreakdown.value;
    final limit = bd.limitTokens ?? ctrl.activeContextLimitOrFetch;
    final showGauge =
        limit != null &&
        (limit > 0 ? bd.totalSent >= limit * 0.75 : bd.totalSent > limit);
    final rowH = 36 * iconScaleOf(context);
    final gaugeBox = showGauge
        ? SizedBox(height: rowH, child: _gauge(true).centered)
        : null;
    final trayToggle = ComposerTrayToggle(
      open: _trayOpen,
      marked:
          ctrl.activeThreadMode == 'plan' ||
          isExplicitThinkingValue(ctrl.settings.reasoningEffort) ||
          !ctrl.isPersistentMode ||
          (info != null && ctrl.mediaOptions.hasActiveFor(info)),
      onToggle: _toggleTray,
    );
    final keyedField = KeyedSubtree(
      key: _compactFieldKey,
      child: composerField,
    ).align(AlignmentDirectional.centerStart).constrain(minHeight: rowH);
    return ListenableBuilder(
      listenable: Listenable.merge([
        _session.hasNonEmptyText,
        ctrl.voiceControlsState,
      ]),
      builder: (context, _) {
        final hasText =
            _session.hasNonEmptyText.value || ctrl.attachments.isNotEmpty;
        final actions = buildComposerSendActions(
          context,
          ctrl,
          hasText: hasText,
          onSend: () => _submitFromButton(l10n),
          onSteerNow: () => _submitFromButton(l10n, 'steer'),
          onDictate: () => unawaited(_session.dictate()),
        );
        if (ctrl.isStreaming &&
            (hasText || textScaleOf(context) > kHeaderStackTextScale)) {
          return bistreColumn([
            keyedField,
            SizedBox(
              width: double.infinity,
              child: bistreWrap(
                [
                  bistreRow([trayToggle, ?gaugeBox], spacing: 8),
                  actions,
                ],
                spacing: 6,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              ),
            ),
          ], spacing: 6);
        }
        return bistreRow([
          trayToggle,
          if (gaugeBox != null) BistreSpacing.only(s: 8).pad(gaugeBox),
          BistreSpacing.only(s: 8, e: 4).pad(keyedField).exp,
          actions,
        ], max: true);
      },
    );
  }

  Widget _buildCompactTray(BuildContext context, EngineModelCatalogInfo? info) {
    final theme = BistreTheme.of(context);
    final ctrl = widget.controller;
    final leadingIcons = <Widget>[
      ComposerAddControl(
        controller: ctrl,
        onInsertTrigger: _session.insertTrigger,
        compact: true,
      ),
      if (BistreHostBridge.canCaptureMic)
        ValueListenableBuilder<int>(
          valueListenable: ctrl.voiceControlsState,
          builder: (_, _, _) => composerVoiceIconButton(
            context,
            BistreUiIcon.audioLines,
            ctrl.voiceController.liveVoiceActive,
            L10nKey.composerLiveVoicePill,
            () => unawaited(ctrl.voiceController.toggleLiveVoiceSession()),
          ),
        ),
    ];
    return DisclosureReveal(
      open: _trayOpen,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      childBuilder: (_) => bistrePanel(
        theme.bgSurface.withValues(alpha: theme.isDark ? 0.45 : 0.50),
        radius: const BorderRadius.vertical(bottom: Radius.circular(13)),
        child: BistreSpacing.sym(10, 7).pad(
          bistreRow(
            [
              ComposerTrayWrap(
                dividerIndex: leadingIcons.length,
                dividerColor: theme.borderHairline,
                spacing: 4,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ...leadingIcons,
                  const SizedBox(width: 5, height: 16),
                  ComposerModelPill(controller: ctrl, compact: true),
                  ...buildComposerModelControls(ctrl, info, compact: true),
                ],
              ).exp,
              _gauge(true),
            ],
            spacing: 6,
            max: true,
          ),
        ),
      ),
    );
  }
}
