import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/desktop_host.dart';
import '../chat/composer/composer_notice.dart';
import '../chat/composer/folio_composer_parts.dart' show ComposerBackoffNotice;
import '../chat/feed/folio_message_feed.dart';
import '../shell/chrome/model_picker_popover.dart';
import '../shell/controller/folio_controller.dart';
import 'quick_ask_composer.dart';

/// Compact always-on-top Quick Ask mini-window workspace:
/// - Model selector pill, new chat button, pin toggle, and Open in main window handoff
/// - Live streaming reply feed backed by [FolioController] and `bistre-core`
/// - Explicit-click clipboard attach (text, image, or file) — never auto-reads clipboard
/// - Dismisses on Escape when unpinned
class QuickAskScreen extends StatefulWidget {
  const QuickAskScreen({
    super.key,
    required this.controller,
    this.onReadClipboardAttachments,
    this.onReadClipboardText,
    this.onPickLocalFile,
    this.onCaptureScreenshot,
  });

  final FolioController controller;

  @visibleForTesting
  final Future<({List<String> files, Uint8List? png})> Function()?
  onReadClipboardAttachments;

  @visibleForTesting
  final Future<String?> Function()? onReadClipboardText;

  @visibleForTesting
  final Future<void> Function()? onPickLocalFile;

  @visibleForTesting
  final Future<Uint8List?> Function()? onCaptureScreenshot;

  @override
  State<QuickAskScreen> createState() => _QuickAskScreenState();
}

class _QuickAskScreenState extends State<QuickAskScreen> {
  final TextEditingController _textController = TextEditingController();
  final FocusNode _composerFocus = FocusNode();
  final FolioOverlayController _modelPopoverCtrl = FolioOverlayController();
  final LayerLink _modelPillLink = LayerLink();
  final GlobalKey _modelPillKey = GlobalKey();
  VoidCallback? _detachShown;
  bool _pinned = false, _busyAttachment = false;

  @override
  void initState() {
    super.initState();
    _detachShown = BistreQuickAskHost.attachQuickAskShownListener(_onShown);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _composerFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _detachShown?.call();
    _textController.dispose();
    _composerFocus.dispose();
    super.dispose();
  }

  void _onShown() {
    if (mounted) _composerFocus.requestFocus();
  }

  void _handleEscape() {
    if (AnchoredPopoverRegistry.dismissTop()) return;
    if (_modelPopoverCtrl.isShowing) {
      _modelPopoverCtrl.hide();
      return;
    }
    if (!_pinned) {
      unawaited(BistreQuickAskHost.hideQuickAskWindow());
    }
  }

  Future<void> _togglePin() async {
    final next = !_pinned;
    setState(() => _pinned = next);
    await BistreQuickAskHost.setQuickAskPinned(next);
  }

  Future<void> _openInMain() async {
    final threadId = widget.controller.activeThread?.id;
    await BistreQuickAskHost.openInMainWindow(threadId: threadId);
  }

  Future<void> _startNewChat() async {
    _textController.clear();
    await widget.controller.createNewFolio();
    if (mounted) _composerFocus.requestFocus();
  }

  Future<void> _submit() async {
    final ctrl = widget.controller;
    if (ctrl.isStreaming) {
      await ctrl.cancelStreaming();
      return;
    }
    final text = _textController.text.trim();
    if (text.isEmpty && ctrl.attachments.isEmpty) return;
    _textController.clear();
    final sent = await ctrl.submitPassage(text);
    if (!sent && mounted && _textController.text.isEmpty) {
      _textController.text = text;
    }
  }

  Future<void> _runAttachmentAction(Future<void> Function() action) async {
    if (_busyAttachment) return;
    setState(() => _busyAttachment = true);
    try {
      await action();
    } finally {
      if (mounted) {
        setState(() => _busyAttachment = false);
        _composerFocus.requestFocus();
      }
    }
  }

  Future<void> _attachFromClipboard() => _runAttachmentAction(() async {
    final ctrl = widget.controller;
    final media =
        await (widget.onReadClipboardAttachments ??
            BistreDesktopHost.clipboardAttachments)();
    var attached = false;
    for (final path in media.files) {
      final before = ctrl.attachments.length;
      ctrl.attachLocalFile(path);
      if (ctrl.attachments.length > before) attached = true;
    }
    if (!attached && media.png != null && media.png!.isNotEmpty) {
      attached = await ctrl.attachInsertedImage(
        mimeType: 'image/png',
        bytes: media.png,
        imageFileName: 'clipboard_${DateTime.now().millisecondsSinceEpoch}',
      );
    }
    if (!attached) {
      final text = widget.onReadClipboardText != null
          ? await widget.onReadClipboardText!()
          : (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      final trimmed = text?.trim() ?? '';
      if (trimmed.isNotEmpty) {
        final existing = _textController.text;
        final next = existing.isEmpty ? trimmed : '$existing\n$trimmed';
        _textController.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
        attached = true;
      }
    }
    if (!attached && mounted) ctrl.showToast(L10nKey.quickAskClipboardEmpty);
  });

  Future<void> _pickLocalFile(String label) => _runAttachmentAction(
    () =>
        widget.onPickLocalFile?.call() ??
        widget.controller.pickComposerAttachment(
          title: label,
          filterLabel: label,
        ),
  );

  Future<void> _captureScreenshot() => _runAttachmentAction(() async {
    final ctrl = widget.controller;
    final png =
        await (widget.onCaptureScreenshot ??
            BistreQuickAskHost.captureQuickAskScreenshot)();
    final attached =
        png != null &&
        png.isNotEmpty &&
        await ctrl.attachInsertedImage(
          mimeType: 'image/png',
          bytes: png,
          imageFileName: 'screenshot_${DateTime.now().millisecondsSinceEpoch}',
        );
    if (!attached && mounted) ctrl.showToast(L10nKey.quickAskScreenshotFailed);
  });

  void _insertQuote(String passage) {
    final clean = passage.trim();
    if (clean.isEmpty) return;
    final prefix = '> ${clean.replaceAll('\n', '\n> ')}\n\n';
    final next = '$prefix${_textController.text}';
    _textController.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _composerFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): _handleEscape,
      },
      child: Focus(
        child: bistrePanel(
          theme.bgCanvas,
          child: ListenableBuilder(
            listenable: ctrl,
            builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _buildHeader(theme, l10n, ctrl),
                _buildBody(theme, l10n, ctrl).exp,
                _buildToastBanner(theme, l10n, ctrl),
                _buildNotices(ctrl),
                buildQuickAskComposer(
                  theme: theme,
                  l10n: l10n,
                  controller: ctrl,
                  textController: _textController,
                  focusNode: _composerFocus,
                  onPickLocalFile: _busyAttachment
                      ? null
                      : () => unawaited(
                          _pickLocalFile(l10n.t(L10nKey.composerAttachFile)),
                        ),
                  onAttachClipboard: _busyAttachment
                      ? null
                      : () => unawaited(_attachFromClipboard()),
                  onCaptureScreenshot: _busyAttachment
                      ? null
                      : () => unawaited(_captureScreenshot()),
                  onSubmit: () => unawaited(_submit()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildModelPill(BistreThemeData theme, String modelLabel) {
    return FolioOverlay(
      controller: _modelPopoverCtrl,
      overlayBuilder: (_) => ModelPickerPopover(
        controller: widget.controller,
        link: _modelPillLink,
        anchorKey: _modelPillKey,
        onDismiss: _modelPopoverCtrl.hide,
      ),
      child: CompositedTransformTarget(
        link: _modelPillLink,
        child: BistreInteractive(
          key: _modelPillKey,
          onTap: _modelPopoverCtrl.toggle,
          semanticsLabel: modelLabel,
          builder: (context, hovered, focused) => bistrePanel(
            hovered ? theme.hoverTint : theme.bgCanvas.withValues(alpha: 0.6),
            radius: BistreRadius.control,
            border: focused ? theme.accentBrass : theme.borderHairline,
            child: (const EdgeInsets.symmetric(horizontal: 8, vertical: 5)).pad(
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: <Widget>[
                  Text(
                    modelLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BistreTypography.captionMeta(theme.inkPrimary)
                        .copyWith(fontWeight: FontWeight.w500),
                  ).flexible,
                  BistreUiIcon.chevronDown.glyph(13, theme.inkMuted),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final modelLabel = ctrl.activeProviderModelDisplay.isNotEmpty
        ? ctrl.activeProviderModelDisplay
        : l10n.t(L10nKey.quickAskTitle);
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: theme.bgSurface,
        border: Border(bottom: BorderSide(color: theme.borderHairline)),
      ),
      child: Row(
        children: <Widget>[
          _buildModelPill(theme, modelLabel).exp,
          const SizedBox(width: 6),
          quickAskIconButton(
            BistreUiIcon.newChat,
            l10n.t(L10nKey.sidebarNewFolio),
            () => unawaited(_startNewChat()),
          ),
          quickAskIconButton(
            _pinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            l10n.t(_pinned ? L10nKey.quickAskUnpin : L10nKey.quickAskPin),
            () => unawaited(_togglePin()),
            active: _pinned,
            selected: _pinned,
          ),
          quickAskIconButton(
            BistreUiIcon.exportIcon,
            l10n.t(L10nKey.quickAskOpenInMain),
            () => unawaited(_openInMain()),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming
      ? (const EdgeInsets.symmetric(horizontal: 24))
            .pad(
              Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: <Widget>[
                  Text(
                    l10n.t(L10nKey.quickAskTitle),
                    style: BistreTypography.titleMedium(theme.inkPrimary),
                    textAlign: TextAlign.center,
                  ),
                  InkText.caption(
                    l10n.t(L10nKey.quickAskEmptyHint),
                    color: theme.inkMuted,
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            )
            .centered
      : FolioMessageFeed(controller: ctrl, onReplyToPassage: _insertQuote);

  Widget _buildToastBanner(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => ListenableBuilder(
    listenable: ctrl.toast,
    builder: (context, _) {
      final toast = ctrl.toast.value;
      if (toast == null) return const SizedBox.shrink();
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        color: theme.bgSurface,
        child: InkText.caption(l10n.t(toast.key), color: theme.inkSecondary),
      );
    },
  );

  Widget _buildNotices(FolioController ctrl) {
    final banners = <Widget>[
      if (ctrl.backoffRetryAt != null)
        ComposerBackoffNotice(
          retryAt: ctrl.backoffRetryAt!,
          attempt: ctrl.backoffAttempt,
          reasonDetail: ctrl.retryReasonDetail,
          onRetryNow: () => unawaited(ctrl.retryNow()),
        ),
      if (ComposerNotice.shows(ctrl))
        ComposerNotice(
          controller: ctrl,
          onOpenMainWindow: () => unawaited(_openInMain()),
        ),
    ];
    if (banners.isEmpty) return const SizedBox.shrink();
    return SingleChildScrollView(
      child: BistreSpacing.steb(10, 4, 10, 6).pad(
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: banners,
        ),
      ),
    ).constrain(maxHeight: 132);
  }
}
