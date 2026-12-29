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

part 'attachment_lightbox_bars.dart';

/// Most bytes of a text file the viewer reads and lays out.
const int kMaxViewerTextBytes = 256 * 1024;

/// Lightbox and file inspector for images, code/text files,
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
  bool _indexOpen = false, _surfaceHovered = false, _chromeFocused = false;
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
  bool get _reduceMotion => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  bool _skipTextProbe(ComposerAttachment att) {
    final m = att.mimeType.toLowerCase();
    return m.startsWith('image/') ||
        m.startsWith('audio/') ||
        m.startsWith('video/') ||
        m == 'application/pdf';
  }

  void _syncChromeProminence() {
    if (!mounted) return;
    if (_reduceMotion) {
      _chromeCtrl
        ..stop()
        ..value = 1.0;
      return;
    }
    final elevated =
        _surfaceHovered || _chromeFocused || _indexOpen || _zoom.scale > 1.01;
    final target = elevated ? 1.0 : _kQuietBarRestOpacity;
    if ((_chromeCtrl.value - target).abs() >= 0.005) {
      unawaited(_chromeCtrl.animateTo(target, curve: BistreMotion.easeOut));
    }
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
    if (_reduceMotion) _syncChromeProminence();
  }

  @override
  void didUpdateWidget(covariant AttachmentViewerModal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.attachment.id != oldWidget.attachment.id ||
        widget.attachments.length != oldWidget.attachments.length) {
      _activeIndex = _resolveInitialIndex();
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
      return;
    }
    _textFuture = null;
    if (att.inlineReference.isNotEmpty) _loadedText = att.inlineReference;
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
    if (index < 0 || index >= _items.length || index == _activeIndex) return;
    setState(() {
      _activeIndex = index;
      _imageDims = null;
      _loadCurrentText();
    });
    widget.onSelectAttachment?.call(index);
  }

  void _stepItem(int delta) {
    if (_hasGallery) {
      _selectIndex((_activeIndex + delta).clamp(0, _items.length - 1));
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _indexOpen ? setState(() => _indexOpen = false) : widget.onClose();
      return KeyEventResult.handled;
    }
    final primaryFocus = FocusManager.instance.primaryFocus;
    if (primaryFocus != null && primaryFocus != _focusNode && _indexOpen) {
      return KeyEventResult.ignored;
    }
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    if (_hasGallery && key == LogicalKeyboardKey.arrowLeft) {
      _stepItem(isRtl ? 1 : -1);
      return KeyEventResult.handled;
    }
    if (_hasGallery && key == LogicalKeyboardKey.arrowRight) {
      _stepItem(isRtl ? -1 : 1);
      return KeyEventResult.handled;
    }
    if (_isImage && _current.path.isNotEmpty) {
      switch (key) {
        case LogicalKeyboardKey.equal ||
            LogicalKeyboardKey.add ||
            LogicalKeyboardKey.numpadAdd:
          _zoom.zoomIn();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract:
          _zoom.zoomOut();
          return KeyEventResult.handled;
        case LogicalKeyboardKey.digit0 || LogicalKeyboardKey.numpad0:
          _zoom.reset();
          return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  String _metadataLine(BistreLocalizationController l10n) {
    final att = _current;
    final text = _loadedText;
    final lines = (text == null || text.isEmpty)
        ? 0
        : '\n'.allMatches(text).length + 1;
    return l10n.joinMeta(<String>[
      attachmentTypeBadgeFor(att.mimeType, att.name),
      if (_isImage && _imageDims != null)
        '${_imageDims!.$1} × ${_imageDims!.$2}',
      if (att.sizeBytes > 0) l10n.fileSize(att.sizeBytes),
      if (lines > 0) '$lines L',
    ]);
  }

  void _copyLoadedText() {
    final text = _loadedText;
    if (text == null || text.isEmpty) return;
    unawaited(
      Clipboard.setData(ClipboardData(text: text))
          .then((_) => widget.onCopied?.call()),
    );
  }

  void _onDimensionsResolved((int, int)? dims) {
    if (mounted && _imageDims != dims) setState(() => _imageDims = dims);
  }

  void _toggleIndex() {
    setState(() => _indexOpen = !_indexOpen);
    _syncChromeProminence();
  }

  void _setChromeFlag({bool? hovered, bool? focused}) {
    if (hovered != null && _surfaceHovered != hovered) {
      _surfaceHovered = hovered;
      _syncChromeProminence();
    }
    if (focused != null && _chromeFocused != focused) {
      _chromeFocused = focused;
      _syncChromeProminence();
    }
  }

  Widget _buildStageArea(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isCompact,
  ) {
    final stage = _buildPrimaryStage(theme, l10n);
    final Widget content;
    if (!_indexOpen || !_hasGallery) {
      content = stage;
    } else {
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
      content = isCompact
          ? SizedBox(height: 280, child: indexPane)
          : Row(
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
    return FolioSwitchTransition(
      transitionKey: 'lightbox_stage:$_indexOpen:$isCompact',
      beginOpacity: 0.2,
      duration: BistreMotion.micro,
      reduceMotionOverride: widget.reduceMotionOverride,
      child: content,
    );
  }

  Widget _buildSurface(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    bool isCompact,
  ) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _buildHeaderBar(theme, l10n, isCompact),
      const FolioDivider(),
      Flexible(child: _buildStageArea(theme, l10n, isCompact)),
      _buildUtilityBar(theme, l10n, isCompact),
    ],
  );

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
    return FolioModalBackdrop(
      debugLabel: 'attachment_lightbox',
      onDismiss: widget.onClose,
      reduceMotionOverride: widget.reduceMotionOverride,
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: _handleKeyEvent,
        child: Padding(
          padding: EdgeInsetsDirectional.all(
            isCompact ? BistreSpacing.s8 : BistreSpacing.s16,
          ),
          child: MouseRegion(
            opaque: false,
            onEnter: (_) => _setChromeFlag(hovered: true),
            onExit: (_) => _setChromeFlag(hovered: false),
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
                    child: _buildSurface(theme, l10n, isCompact),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
