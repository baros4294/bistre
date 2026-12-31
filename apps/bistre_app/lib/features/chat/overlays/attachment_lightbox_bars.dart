part of 'attachment_lightbox_viewer.dart';

Widget _lightboxTap(double minSize, Widget child) =>
    TapTargetExpander(minSize: minSize, child: child);

extension _AttachmentLightboxBars on _AttachmentViewerModalState {
  Widget _buildHeaderBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isCompact,
  ) {
    final att = _current;
    final metadata = _metadataLine(l10n);
    final hasCopyText = _loadedText != null && _loadedText!.isNotEmpty;
    final btnTarget = isCompact ? 48.0 : minTapTarget;
    final btnDim = isCompact ? 40.0 : 34.0;
    final accent = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return Padding(
      padding: BistreSpacing.steb(
        16,
        isCompact ? 6 : 10,
        10,
        isCompact ? 6 : 10,
      ),
      child: bistreRow(
        [
          attachmentIconFor(att.mimeType, att.name).glyph(15, accent),
          Expanded(
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2,
                children: [
                  Row(
                    key: const Key('lightbox_eyebrow'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_hasGallery) ...[
                        InkText(
                          '${_activeIndex + 1} / ${_items.length}',
                          key: const Key('lightbox_counter'),
                          role: InkTextRole.sectionEyebrow,
                          color: accent,
                          singleLine: true,
                          tabularFigures: true,
                        ),
                        if (metadata.isNotEmpty)
                          BistreSpacing.sym(6).pad(
                            ColoredBox(
                              color: theme.reducedEffects
                                  ? theme.borderControl
                                  : theme.borderHairline,
                              child: const SizedBox(width: 1, height: 10),
                            ),
                          ),
                      ],
                      if (metadata.isNotEmpty)
                        Flexible(
                          child: InkText(
                            metadata,
                            key: const Key('lightbox_metadata'),
                            role: InkTextRole.sectionEyebrow,
                            color: theme.inkMuted,
                            singleLine: true,
                            tabularFigures: true,
                          ),
                        ),
                    ],
                  ),
                  InkText(
                    middleEllipsis(att.name, max: 56),
                    key: const Key('lightbox_filename'),
                    role: InkTextRole.titleMedium,
                    color: theme.inkPrimary,
                    singleLine: true,
                    isHeader: true,
                  ),
                ],
              ),
            ),
          ),
          if (hasCopyText)
            _lightboxTap(
              btnTarget,
              BistreCopyIconButton(
                key: const Key('lightbox_copy_text'),
                size: 14,
                dimension: btnDim,
                semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                onCopy: _copyLoadedText,
              ),
            ),
          if (_hasGallery)
            _lightboxTap(
              btnTarget,
              BistreIconButton(
                key: const Key('lightbox_index_toggle'),
                icon: BistreUiIcon.search,
                size: 14,
                dimension: btnDim,
                active: _indexOpen,
                semanticsLabel: l10n.t(L10nKey.viewerIndexToggle),
                onPressed: _toggleIndex,
              ),
            ),
          _lightboxTap(
            btnTarget,
            bistreCloseButton(
              l10n.t(L10nKey.shellClose),
              widget.onClose,
              size: 15,
              dimension: btnDim,
            ),
          ),
        ],
        spacing: 8,
        max: true,
      ),
    );
  }

  Widget _buildPrimaryStage(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final att = _current;
    Widget textStage(String text, bool truncated) => LightboxTextStage(
      text: text,
      fileName: att.name,
      truncated: truncated,
      truncatedNote: l10n.t(L10nKey.viewerTextCut, {
        'size': l10n.fileSize(kMaxViewerTextBytes),
      }),
    );

    final noPrev = Padding(
      padding: BistreSpacing.xy(BistreSpacing.s24, BistreSpacing.s24),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            attachmentIconFor(att.mimeType, att.name).glyph(24, theme.inkMuted),
            InkText.compact(
              l10n.t(L10nKey.viewerNoPreview),
              color: theme.inkMuted,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
    if (_isImage && att.path.isNotEmpty) {
      return ColoredBox(
        key: const Key('lightbox_image_plate'),
        color: theme.reducedEffects
            ? theme.bgSurface
            : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04),
        child: LightboxImageStage(
          key: ValueKey<String>('lightbox_img_${att.id}_${att.path}'),
          path: att.path,
          semanticLabel: att.name.trim().isNotEmpty
              ? att.name.trim()
              : l10n.t(L10nKey.viewerImageFallback),
          zoomController: _zoom,
          reduceMotionOverride: widget.reduceMotionOverride,
          errorFallback: noPrev,
          onDimensionsResolved: _onDimensionsResolved,
        ),
      );
    }
    if (att.mimeType.toLowerCase().startsWith('audio/')) {
      final session = widget.audioSession;
      final track = AudioTrackDescriptor(
        id: att.id.isNotEmpty ? att.id : att.name,
        path: att.path,
        title: att.name,
        sizeBytes: att.sizeBytes,
        transcript: att.inlineReference,
      );
      return Padding(
        padding: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: session != null
                ? SessionAudioPlaybackCard(
                    key: ValueKey<String>('lightbox_audio_${att.id}'),
                    session: session,
                    track: track,
                    initiallyExpandedTranscript: att.inlineReference.isNotEmpty,
                    reduceMotionOverride: widget.reduceMotionOverride,
                    onCopiedTranscript: widget.onCopied,
                  )
                : AudioPlaybackCard(
                    key: ValueKey<String>('lightbox_audio_${att.id}'),
                    title: att.name,
                    sizeBytes: att.sizeBytes,
                    transcript: att.inlineReference,
                    initiallyExpandedTranscript: att.inlineReference.isNotEmpty,
                    reduceMotionOverride: widget.reduceMotionOverride,
                    onPlay: widget.onPlay,
                    onPause: widget.onStop,
                    onCopiedTranscript: widget.onCopied,
                  ),
          ),
        ),
      );
    }
    if (_loadedText case final loaded?) {
      return textStage(loaded, _loadedTruncated);
    }
    if (_textFuture == null) return noPrev;
    return FutureBuilder<(String, bool)?>(
      future: _textFuture,
      builder: (_, snap) => snap.connectionState != ConnectionState.done
          ? const SizedBox(height: 64)
          : switch (snap.hasError ? null : snap.data) {
              final data? => textStage(data.$1, data.$2),
              null => noPrev,
            },
    );
  }

  Widget _buildUtilityBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isCompact,
  ) {
    final showZoom = _isImage && _current.path.isNotEmpty;
    final target = isCompact ? 48.0 : minTapTarget;
    final actionBtns = <Widget>[
      for (final (k, i, cb) in [
        (L10nKey.viewerPlay, BistreUiIcon.volume, widget.onPlay),
        (L10nKey.chatActionStop, BistreUiIcon.stop, widget.onStop),
        (L10nKey.viewerCopyPicture, BistreUiIcon.copy, widget.onCopyPicture),
        (L10nKey.viewerSaveCopy, BistreUiIcon.download, widget.onSaveCopy),
        (L10nKey.viewerOpenApp, BistreUiIcon.exportIcon, widget.onOpenInApp),
        (
          L10nKey.settingsStorageOpenFolder,
          BistreUiIcon.folder,
          widget.onOpenFolder,
        ),
      ])
        if (cb != null)
          isCompact
              ? _lightboxTap(
                  target,
                  BistreIconButton(
                    icon: i,
                    size: 15,
                    dimension: 38,
                    semanticsLabel: l10n.t(k),
                    onPressed: cb,
                  ),
                )
              : EngravedButton(
                  label: l10n.t(k),
                  compact: true,
                  quiet: true,
                  icon: i,
                  onPressed: cb,
                ),
    ];
    if (!showZoom && !_hasGallery && actionBtns.isEmpty) {
      return const SizedBox.shrink();
    }

    Widget zoomBtn(Key key, String label, L10nKey sem, VoidCallback? onTap) {
      final dim = isCompact ? 38.0 : 28.0;
      return _lightboxTap(
        target,
        BistreInteractive(
          key: key,
          semanticsLabel: l10n.t(sem),
          onTap: onTap,
          builder: (_, hovered, _) => SizedBox.square(
            dimension: dim,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: onTap != null && hovered ? theme.hoverTint : null,
                borderRadius: BistreRadius.control,
              ),
              child: Center(
                child: InkText.compact(
                  label,
                  color: onTap != null ? theme.inkPrimary : theme.inkMuted,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                ),
              ),
            ),
          ),
        ),
      );
    }

    final navDim = isCompact ? 38.0 : 30.0;
    final barContent = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (f) => _setChromeFlag(focused: f),
      child: Padding(
        key: const Key('lightbox_utility_bar'),
        padding: BistreSpacing.steb(
          12,
          isCompact ? 4 : 6,
          12,
          isCompact ? 4 : 6,
        ),
        child: Wrap(
          spacing: isCompact ? 4 : 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            if (_hasGallery)
              bistreRow([
                for (final (key, icon, sem, delta, enabled) in [
                  (
                    const Key('lightbox_prev_item'),
                    BistreUiIcon.chevronStart,
                    L10nKey.viewerPrevItem,
                    -1,
                    _activeIndex > 0,
                  ),
                  (
                    const Key('lightbox_next_item'),
                    BistreUiIcon.chevronEnd,
                    L10nKey.viewerNextItem,
                    1,
                    _activeIndex < _items.length - 1,
                  ),
                ])
                  _lightboxTap(
                    target,
                    BistreIconButton(
                      key: key,
                      icon: icon,
                      size: 14,
                      dimension: navDim,
                      semanticsLabel: l10n.t(sem),
                      onPressed: enabled ? () => _stepItem(delta) : null,
                    ),
                  ),
              ], spacing: 4),
            if (showZoom)
              ListenableBuilder(
                listenable: _zoom,
                builder: (_, _) => Directionality(
                  textDirection: TextDirection.ltr,
                  child: bistreRow([
                    zoomBtn(
                      const Key('lightbox_zoom_out'),
                      '−',
                      L10nKey.viewerZoomOut,
                      _zoom.canZoomOut ? _zoom.zoomOut : null,
                    ),
                    _lightboxTap(
                      target,
                      BistreInteractive(
                        key: const Key('lightbox_zoom_reset'),
                        semanticsLabel: l10n.t(L10nKey.viewerZoomReset),
                        onTap: _zoom.reset,
                        builder: (_, hovered, _) => Padding(
                          padding: BistreSpacing.xy(6, 4),
                          child: InkText.caption(
                            '${_zoom.percent}%',
                            color: hovered
                                ? theme.inkPrimary
                                : theme.inkSecondary,
                            fontWeight: FontWeight.w500,
                            singleLine: true,
                            tabularFigures: true,
                          ),
                        ),
                      ),
                    ),
                    zoomBtn(
                      const Key('lightbox_zoom_in'),
                      '+',
                      L10nKey.viewerZoomIn,
                      _zoom.canZoomIn ? _zoom.zoomIn : null,
                    ),
                  ], spacing: 2),
                ),
              ),
            if (actionBtns.isNotEmpty)
              bistreWrap(actionBtns, spacing: isCompact ? 2 : 4, center: true),
          ],
        ),
      ),
    );
    final Widget utilityBar =
        (!isCompact && !_reduceMotion && !theme.reducedEffects)
        ? RepaintBoundary(
            child: FadeTransition(
              opacity: _chromeCtrl,
              alwaysIncludeSemantics: true,
              child: barContent,
            ),
          )
        : barContent;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [const FolioDivider(), utilityBar],
    );
  }
}
