import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart'
    show BistreCopyIconButton;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller_models.dart';
import '../audio/audio_playback_card.dart';
import '../composer/composer_attachments_tray.dart' show attachmentTypeBadgeFor;
import '../feed/folio_message_cards.dart'
    show attachmentIconFor, middleEllipsis;
import 'attachment_lightbox_stage.dart';

export 'attachment_lightbox_stage.dart'
    show LightboxZoomController, kMaxPreviewDecodePx;

/// Most bytes of a text file the viewer reads and lays out.
const int kMaxViewerTextBytes = 256 * 1024;

/// Bespoke editorial lightbox and file inspector for images, code/text files,
/// PDFs, audio/video, and multi-attachment message sets.
class AttachmentViewerModal extends StatefulWidget {
  const AttachmentViewerModal({
    super.key,
    required this.attachment,
    required this.reduceMotionOverride,
    required this.onClose,
    this.attachments = const [],
    this.initialIndex = 0,
    this.onSelectAttachment,
    this.onOpenFolder,
    this.onOpenInApp,
    this.onSaveCopy,
    this.onCopyPicture,
    this.onPlay,
    this.onStop,
    this.onCopied,
  });

  final ComposerAttachment attachment;
  final List<ComposerAttachment> attachments;
  final int initialIndex;
  final ValueChanged<int>? onSelectAttachment;
  final bool reduceMotionOverride;
  final VoidCallback onClose;

  /// Each action is shown only when set (the platform and file allow it).
  final VoidCallback? onOpenFolder, onOpenInApp, onSaveCopy, onCopyPicture;
  final VoidCallback? onPlay, onStop, onCopied;

  @override
  State<AttachmentViewerModal> createState() => _AttachmentViewerModalState();
}

class _AttachmentViewerModalState extends State<AttachmentViewerModal>
    with SingleTickerProviderStateMixin {
  static const double _kQuietBarRestOpacity = 0.58;

  final FocusNode _focusNode = FocusNode(debugLabel: 'attachment_lightbox');
  final LightboxZoomController _zoom = LightboxZoomController();
  late final AnimationController _chromeCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.micro,
    value: _kQuietBarRestOpacity,
  );
  late int _activeIndex;
  bool _indexOpen = false;
  bool _surfaceHovered = false;
  bool _chromeFocused = false;
  (int, int)? _imageDims;
  Future<(String, bool)?>? _textFuture;
  String? _loadedText;
  bool _loadedTruncated = false;

  List<ComposerAttachment> get _items => widget.attachments.isNotEmpty
      ? widget.attachments
      : <ComposerAttachment>[widget.attachment];

  ComposerAttachment get _current =>
      _items[_activeIndex.clamp(0, _items.length - 1)];

  bool get _isImage => _current.mimeType.startsWith('image/');
  bool get _hasGallery => _items.length > 1;
  bool get _chromeElevated =>
      _surfaceHovered || _chromeFocused || _indexOpen || _zoom.scale > 1.01;

  bool _skipTextProbe(ComposerAttachment att) {
    final mime = att.mimeType.toLowerCase();
    return mime.startsWith('image/') ||
        mime.startsWith('audio/') ||
        mime.startsWith('video/') ||
        mime == 'application/pdf';
  }

  void _syncChromeProminence() {
    if (!mounted) return;
    final target = _chromeElevated ? 1.0 : _kQuietBarRestOpacity;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _chromeCtrl
        ..stop()
        ..value = 1.0;
      return;
    }
    if ((_chromeCtrl.value - target).abs() < 0.005) return;
    unawaited(_chromeCtrl.animateTo(target, curve: BistreMotion.easeOut));
  }

  @override
  void initState() {
    super.initState();
    _activeIndex = _resolveInitialIndex();
    _zoom.addListener(_syncChromeProminence);
    _loadCurrentText();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _chromeCtrl
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant AttachmentViewerModal oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prevId = oldWidget.attachment.id;
    final nextIdx = _resolveInitialIndex();
    if (widget.attachment.id != prevId ||
        widget.attachments.length != oldWidget.attachments.length) {
      _activeIndex = nextIdx;
      _imageDims = null;
      _loadCurrentText();
    }
  }

  @override
  void dispose() {
    widget.onStop?.call();
    _zoom
      ..removeListener(_syncChromeProminence)
      ..dispose();
    _chromeCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  int _resolveInitialIndex() {
    final list = _items;
    if (widget.initialIndex >= 0 && widget.initialIndex < list.length) {
      return widget.initialIndex;
    }
    final idx = list.indexWhere((a) => a.id == widget.attachment.id);
    return idx >= 0 ? idx : 0;
  }

  void _loadCurrentText() {
    final att = _current;
    _loadedText = null;
    _loadedTruncated = false;
    if (!_skipTextProbe(att) && att.path.isNotEmpty) {
      final fut = _readTextIfUtf8(att.path);
      _textFuture = fut;
      unawaited(
        fut.then((res) {
          if (mounted && identical(_textFuture, fut)) {
            setState(() {
              _loadedText = res?.$1;
              _loadedTruncated = res?.$2 ?? false;
            });
          }
        }),
      );
    } else {
      _textFuture = null;
      if (att.inlineReference.isNotEmpty) {
        _loadedText = att.inlineReference;
      }
    }
  }

  static Future<(String, bool)?> _readTextIfUtf8(String path) async {
    final file = await File(path).open();
    try {
      final total = await file.length();
      final bytes = await file.read(kMaxViewerTextBytes);
      if (bytes.contains(0)) return null;
      return (utf8.decode(bytes, allowMalformed: true), total > bytes.length);
    } finally {
      await file.close();
    }
  }

  void _selectIndex(int index) {
    final list = _items;
    if (index < 0 || index >= list.length || index == _activeIndex) return;
    setState(() {
      _activeIndex = index;
      _imageDims = null;
      _loadCurrentText();
    });
    widget.onSelectAttachment?.call(index);
  }

  void _stepItem(int delta) {
    if (!_hasGallery) return;
    final next = (_activeIndex + delta).clamp(0, _items.length - 1);
    _selectIndex(next);
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (_indexOpen) {
        setState(() => _indexOpen = false);
      } else {
        widget.onClose();
      }
      return KeyEventResult.handled;
    }
    final primaryFocus = FocusManager.instance.primaryFocus;
    if (primaryFocus != null && primaryFocus != _focusNode && _indexOpen) {
      return KeyEventResult.ignored;
    }
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    if (key == LogicalKeyboardKey.arrowLeft && _hasGallery) {
      _stepItem(isRtl ? 1 : -1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight && _hasGallery) {
      _stepItem(isRtl ? -1 : 1);
      return KeyEventResult.handled;
    }
    if (_isImage && _current.path.isNotEmpty) {
      if (key == LogicalKeyboardKey.equal ||
          key == LogicalKeyboardKey.add ||
          key == LogicalKeyboardKey.numpadAdd) {
        _zoom.zoomIn();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.minus ||
          key == LogicalKeyboardKey.numpadSubtract) {
        _zoom.zoomOut();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.digit0 ||
          key == LogicalKeyboardKey.numpad0) {
        _zoom.reset();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  int _loadedLineCount() {
    final text = _loadedText;
    if (text == null || text.isEmpty) return 0;
    return '\n'.allMatches(text).length + 1;
  }

  String _metadataLine(BistreLocalizationController l10n) {
    final att = _current;
    final lineCount = _loadedLineCount();
    final parts = <String>[
      attachmentTypeBadgeFor(att.mimeType, att.name),
      if (_isImage && _imageDims != null)
        '${_imageDims!.$1} × ${_imageDims!.$2}',
      if (att.sizeBytes > 0) l10n.fileSize(att.sizeBytes),
      if (lineCount > 0) '$lineCount L',
    ];
    return l10n.joinMeta(parts);
  }

  void _copyLoadedText() {
    final text = _loadedText;
    if (text == null || text.isEmpty) return;
    unawaited(
      Clipboard.setData(ClipboardData(text: text))
          .then((_) => widget.onCopied?.call()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final media = MediaQuery.sizeOf(context);
    final isCompact = media.width < 600;
    final maxW = isCompact
        ? (media.width - 16).clamp(280.0, 584.0)
        : (media.width * 0.92).clamp(320.0, 1080.0);
    final maxH = (media.height * (isCompact ? 0.90 : 0.88)).clamp(260.0, 860.0);
    final frameBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final pad = isCompact ? BistreSpacing.s8 : BistreSpacing.s16;

    final reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );

    return FolioModalBackdrop(
      debugLabel: 'attachment_lightbox',
      onDismiss: widget.onClose,
      reduceMotionOverride: widget.reduceMotionOverride,
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: _handleKeyEvent,
        child: Padding(
          padding: EdgeInsetsDirectional.all(pad),
          child: MouseRegion(
            opaque: false,
            onEnter: (_) {
              if (!_surfaceHovered) {
                _surfaceHovered = true;
                _syncChromeProminence();
              }
            },
            onExit: (_) {
              if (_surfaceHovered) {
                _surfaceHovered = false;
                _syncChromeProminence();
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: () {},
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxW, maxHeight: maxH),
                child: DecoratedBox(
                  key: const Key('attachment_lightbox_surface'),
                  decoration: BoxDecoration(
                    color: theme.bgElevated,
                    borderRadius: BistreRadius.circular(BistreRadius.r14),
                    border: Border.all(color: frameBorder),
                    boxShadow: theme.floatingShadow,
                  ),
                  child: ClipRRect(
                    borderRadius: BistreRadius.circular(BistreRadius.r14 - 1),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildHeader(theme, l10n, isCompact: isCompact),
                        const FolioDivider(),
                        Flexible(
                          child: _buildStageArea(theme, l10n, isCompact),
                        ),
                        ..._buildBottomBar(
                          theme,
                          l10n,
                          isCompact: isCompact,
                          reduceMotion: reduceMotion,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isCompact,
  }) {
    final att = _current;
    final meta = _metadataLine(l10n);
    final icon = attachmentIconFor(att.mimeType, att.name);
    final hasCopyText = _loadedText != null && _loadedText!.isNotEmpty;
    final btnTarget = isCompact ? 48.0 : minTapTarget;
    final btnDim = isCompact ? 40.0 : 34.0;
    final accentColor = theme.reducedEffects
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
          icon.glyph(15, accentColor),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Row(
                    key: const Key('lightbox_eyebrow'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_hasGallery) ...[
                        InkText(
                          '${_activeIndex + 1} / ${_items.length}',
                          key: const Key('lightbox_counter'),
                          role: InkTextRole.sectionEyebrow,
                          color: accentColor,
                          singleLine: true,
                          tabularFigures: true,
                        ),
                        if (meta.isNotEmpty)
                          InkText(
                            ' \u00b7 ',
                            role: InkTextRole.sectionEyebrow,
                            color: theme.inkMuted,
                            singleLine: true,
                          ),
                      ],
                      if (meta.isNotEmpty)
                        Flexible(
                          child: InkText(
                            meta,
                            key: const Key('lightbox_metadata'),
                            role: InkTextRole.sectionEyebrow,
                            color: theme.inkMuted,
                            singleLine: true,
                            tabularFigures: true,
                          ),
                        ),
                    ],
                  ),
                ),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: InkText(
                    middleEllipsis(att.name, max: 56),
                    key: const Key('lightbox_filename'),
                    role: InkTextRole.titleMedium,
                    color: theme.inkPrimary,
                    singleLine: true,
                    isHeader: true,
                  ),
                ),
              ],
            ),
          ),
          if (hasCopyText)
            TapTargetExpander(
              minSize: btnTarget,
              child: BistreCopyIconButton(
                key: const Key('lightbox_copy_text'),
                size: 14,
                dimension: btnDim,
                semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                onCopy: _copyLoadedText,
              ),
            ),
          if (_hasGallery)
            TapTargetExpander(
              minSize: btnTarget,
              child: BistreIconButton(
                key: const Key('lightbox_index_toggle'),
                icon: BistreUiIcon.search,
                size: 14,
                dimension: btnDim,
                active: _indexOpen,
                semanticsLabel: l10n.t(L10nKey.viewerIndexToggle),
                onPressed: () {
                  setState(() => _indexOpen = !_indexOpen);
                  _syncChromeProminence();
                },
              ),
            ),
          TapTargetExpander(
            minSize: btnTarget,
            child: bistreCloseButton(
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

  Widget _buildStageArea(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isCompact,
  ) {
    final stage = _buildPrimaryStage(theme, l10n);
    if (!_indexOpen || !_hasGallery) return stage;
    final indexPane = LightboxAttachmentIndex(
      key: const Key('lightbox_attachment_index'),
      items: _items,
      activeIndex: _activeIndex,
      searchFieldKey: const Key('lightbox_index_search'),
      onSelect: (idx) {
        _selectIndex(idx);
        if (isCompact) setState(() => _indexOpen = false);
      },
    );
    if (isCompact) {
      return SizedBox(height: 280, child: indexPane);
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(width: 260, child: indexPane),
        SizedBox(
          width: 1,
          child: ColoredBox(
            color: theme.reducedEffects
                ? theme.borderControl
                : theme.borderHairline,
          ),
        ),
        Expanded(child: stage),
      ],
    );
  }

  Widget _buildPrimaryStage(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final att = _current;
    final noPrev = _buildUnsupportedPlate(theme, l10n);
    if (_isImage && att.path.isNotEmpty) {
      final stageFill = theme.reducedEffects
          ? theme.bgSurface
          : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
      return ColoredBox(
        key: const Key('lightbox_image_plate'),
        color: stageFill,
        child: LightboxImageStage(
          key: ValueKey<String>('lightbox_img_${att.id}_${att.path}'),
          path: att.path,
          semanticLabel: att.name.trim().isNotEmpty
              ? att.name.trim()
              : l10n.t(L10nKey.viewerImageFallback),
          zoomController: _zoom,
          reduceMotionOverride: widget.reduceMotionOverride,
          errorFallback: noPrev,
          onDimensionsResolved: (dims) {
            if (mounted && _imageDims != dims) {
              setState(() => _imageDims = dims);
            }
          },
        ),
      );
    }
    if (att.mimeType.toLowerCase().startsWith('audio/')) {
      return Padding(
        padding: BistreSpacing.xy(BistreSpacing.s16, BistreSpacing.s24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: AudioPlaybackCard(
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
      return LightboxTextStage(
        text: loaded,
        fileName: att.name,
        truncated: _loadedTruncated,
        truncatedNote: l10n.t(L10nKey.viewerTextCut, {
          'size': l10n.fileSize(kMaxViewerTextBytes),
        }),
      );
    }
    final textFuture = _textFuture;
    if (textFuture == null) return noPrev;
    return FutureBuilder<(String, bool)?>(
      future: textFuture,
      builder: (context, snap) => snap.connectionState != ConnectionState.done
          ? const SizedBox(height: 64)
          : switch (snap.hasError ? null : snap.data) {
              final data? => LightboxTextStage(
                text: data.$1,
                fileName: att.name,
                truncated: data.$2,
                truncatedNote: l10n.t(L10nKey.viewerTextCut, {
                  'size': l10n.fileSize(kMaxViewerTextBytes),
                }),
              ),
              null => noPrev,
            },
    );
  }

  Widget _buildUnsupportedPlate(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final att = _current;
    final icon = attachmentIconFor(att.mimeType, att.name);
    return Padding(
      padding: BistreSpacing.xy(BistreSpacing.s24, BistreSpacing.s24),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            icon.glyph(24, theme.inkMuted),
            InkText.compact(
              l10n.t(L10nKey.viewerNoPreview),
              color: theme.inkMuted,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildBottomBar(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isCompact,
    required bool reduceMotion,
  }) {
    final showZoom = _isImage && _current.path.isNotEmpty;
    final btnTarget = isCompact ? 48.0 : minTapTarget;
    final actionSpecs = <(L10nKey, BistreUiIcon, VoidCallback?)>[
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
    ];
    final actionBtns = <Widget>[
      for (final (k, i, cb) in actionSpecs)
        if (cb != null)
          isCompact
              ? TapTargetExpander(
                  minSize: btnTarget,
                  child: BistreIconButton(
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
      return const <Widget>[];
    }
    final barContent = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (_chromeFocused != focused) {
          _chromeFocused = focused;
          _syncChromeProminence();
        }
      },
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
              _buildGalleryNav(theme, l10n, isCompact: isCompact),
            if (showZoom) _buildZoomControls(theme, l10n, isCompact: isCompact),
            if (actionBtns.isNotEmpty)
              bistreWrap(actionBtns, spacing: isCompact ? 2 : 4, center: true),
          ],
        ),
      ),
    );
    final Widget utilityBar =
        (!isCompact && !reduceMotion && !theme.reducedEffects)
        ? FadeTransition(
            opacity: _chromeCtrl,
            alwaysIncludeSemantics: true,
            child: barContent,
          )
        : barContent;
    return <Widget>[const FolioDivider(), utilityBar];
  }

  Widget _buildGalleryNav(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isCompact,
  }) {
    final target = isCompact ? 48.0 : minTapTarget;
    final dim = isCompact ? 38.0 : 30.0;
    return bistreRow([
      TapTargetExpander(
        minSize: target,
        child: BistreIconButton(
          key: const Key('lightbox_prev_item'),
          icon: BistreUiIcon.chevronStart,
          size: 14,
          dimension: dim,
          semanticsLabel: l10n.t(L10nKey.viewerPrevItem),
          onPressed: _activeIndex > 0 ? () => _stepItem(-1) : null,
        ),
      ),
      TapTargetExpander(
        minSize: target,
        child: BistreIconButton(
          key: const Key('lightbox_next_item'),
          icon: BistreUiIcon.chevronEnd,
          size: 14,
          dimension: dim,
          semanticsLabel: l10n.t(L10nKey.viewerNextItem),
          onPressed: _activeIndex < _items.length - 1
              ? () => _stepItem(1)
              : null,
        ),
      ),
    ], spacing: 4);
  }

  Widget _buildZoomControls(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool isCompact,
  }) {
    final target = isCompact ? 48.0 : minTapTarget;
    final dim = isCompact ? 38.0 : 28.0;
    return ListenableBuilder(
      listenable: _zoom,
      builder: (_, _) => Directionality(
        textDirection: TextDirection.ltr,
        child: bistreRow([
          TapTargetExpander(
            minSize: target,
            child: _ZoomStepButton(
              key: const Key('lightbox_zoom_out'),
              label: '−',
              dimension: dim,
              semanticsLabel: l10n.t(L10nKey.viewerZoomOut),
              enabled: _zoom.canZoomOut,
              onTap: _zoom.zoomOut,
            ),
          ),
          TapTargetExpander(
            minSize: target,
            child: BistreInteractive(
              key: const Key('lightbox_zoom_reset'),
              semanticsLabel: l10n.t(L10nKey.viewerZoomReset),
              onTap: _zoom.reset,
              builder: (_, hovered, _) => Padding(
                padding: BistreSpacing.xy(6, 4),
                child: InkText.caption(
                  '${_zoom.percent}%',
                  color: hovered ? theme.inkPrimary : theme.inkSecondary,
                  fontWeight: FontWeight.w500,
                  singleLine: true,
                  tabularFigures: true,
                ),
              ),
            ),
          ),
          TapTargetExpander(
            minSize: target,
            child: _ZoomStepButton(
              key: const Key('lightbox_zoom_in'),
              label: '+',
              dimension: dim,
              semanticsLabel: l10n.t(L10nKey.viewerZoomIn),
              enabled: _zoom.canZoomIn,
              onTap: _zoom.zoomIn,
            ),
          ),
        ], spacing: 2),
      ),
    );
  }
}

class _ZoomStepButton extends StatelessWidget {
  const _ZoomStepButton({
    super.key,
    required this.label,
    required this.semanticsLabel,
    required this.enabled,
    required this.onTap,
    this.dimension = 28,
  });

  final String label, semanticsLabel;
  final bool enabled;
  final double dimension;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreInteractive(
      semanticsLabel: semanticsLabel,
      onTap: enabled ? onTap : null,
      builder: (_, hovered, _) => SizedBox.square(
        dimension: dimension,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: enabled && hovered ? theme.hoverTint : null,
            borderRadius: BistreRadius.control,
          ),
          child: Center(
            child: InkText.compact(
              label,
              color: enabled ? theme.inkPrimary : theme.inkMuted,
              fontWeight: FontWeight.w500,
              singleLine: true,
            ),
          ),
        ),
      ),
    );
  }
}
