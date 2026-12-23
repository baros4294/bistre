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
import '../chat/composer/composer_asides.dart' show buildComposerAttachmentChip;
import '../chat/composer/composer_notice.dart';
import '../chat/composer/folio_composer_parts.dart' show ComposerBackoffNotice;
import '../chat/feed/folio_message_feed.dart';
import '../shell/chrome/model_picker_popover.dart';
import '../shell/controller/folio_controller.dart';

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
    WidgetsBinding.instance.addPostFrameCallback((_) => _onShown());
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

  Object? _handleEscape() {
    if (AnchoredPopoverRegistry.dismissTop()) return null;
    if (_modelPopoverCtrl.isShowing) {
      _modelPopoverCtrl.hide();
    } else if (!_pinned) {
      unawaited(BistreQuickAskHost.hideQuickAskWindow());
    }
    return null;
  }

  Future<void> _togglePin() async {
    setState(() => _pinned = !_pinned);
    await BistreQuickAskHost.setQuickAskPinned(_pinned);
  }

  Future<void> _openInMain() => BistreQuickAskHost.openInMainWindow(
    threadId: widget.controller.activeThread?.id,
  );

  Future<void> _startNewChat() async {
    _textController.clear();
    await widget.controller.createNewFolio();
    _onShown();
  }

  Future<void> _submit() async {
    final ctrl = widget.controller;
    if (ctrl.isStreaming) return ctrl.cancelStreaming();
    final text = _textController.text.trim();
    if (text.isEmpty && ctrl.attachments.isEmpty) return;
    _textController.clear();
    if (!await ctrl.submitPassage(text) &&
        mounted &&
        _textController.text.isEmpty) {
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

  Future<bool> _attachPng(String prefix, Uint8List? png) async =>
      png != null &&
      png.isNotEmpty &&
      await widget.controller.attachInsertedImage(
        mimeType: 'image/png',
        bytes: png,
        imageFileName: '${prefix}_${DateTime.now().millisecondsSinceEpoch}',
      );

  Future<void> _attachFromClipboard() => _runAttachmentAction(() async {
    final ctrl = widget.controller;
    final media =
        await (widget.onReadClipboardAttachments ??
            BistreDesktopHost.clipboardAttachments)();
    final before = ctrl.attachments.length;
    media.files.forEach(ctrl.attachLocalFile);
    var attached = ctrl.attachments.length > before;
    if (!attached) attached = await _attachPng('clipboard', media.png);
    if (!attached) {
      final text = widget.onReadClipboardText != null
          ? await widget.onReadClipboardText!()
          : (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      final trimmed = text?.trim() ?? '';
      if (trimmed.isNotEmpty) {
        final existing = _textController.text;
        _textController.setTextCollapsed(
          existing.isEmpty ? trimmed : '$existing\n$trimmed',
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
    final png =
        await (widget.onCaptureScreenshot ??
            BistreQuickAskHost.captureQuickAskScreenshot)();
    if (!await _attachPng('screenshot', png) && mounted) {
      widget.controller.showToast(L10nKey.quickAskScreenshotFailed);
    }
  });

  void _insertQuote(String passage) {
    final clean = passage.trim();
    if (clean.isEmpty) return;
    _textController.setTextCollapsed(
      '> ${clean.replaceAll('\n', '\n> ')}\n\n${_textController.text}',
    );
    _composerFocus.requestFocus();
  }

  VoidCallback? _guard(Future<void> Function() fn) =>
      _busyAttachment ? null : () => unawaited(fn());

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (_) => _handleEscape(),
          ),
        },
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          child: bistrePanel(
            theme.bgCanvas,
            child: ListenableBuilder(
              listenable: ctrl,
              builder: (_, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeader(theme, l10n, ctrl),
                  _buildBody(theme, l10n, ctrl).exp,
                  _buildToastBanner(theme, l10n, ctrl),
                  _buildNotices(ctrl),
                  _buildComposer(theme, l10n, ctrl),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildModelPill(BistreThemeData theme, String modelLabel) =>
      anchoredPopoverTrigger(
        targetKey: _modelPillKey,
        controller: _modelPopoverCtrl,
        link: _modelPillLink,
        overlayBuilder: (_) => ModelPickerPopover(
          controller: widget.controller,
          link: _modelPillLink,
          anchorKey: _modelPillKey,
          onDismiss: _modelPopoverCtrl.hide,
        ),
        builder: (_, open) => BistreInteractive(
          onTap: _modelPopoverCtrl.toggle,
          semanticsLabel: modelLabel,
          expanded: open,
          builder: (context, hovered, focused) => bistrePanel(
            hovered ? theme.hoverTint : theme.bgCanvas.withValues(alpha: 0.6),
            radius: BistreRadius.control,
            border: focused ? theme.accentBrass : theme.borderControl,
            child: BistreSpacing.xy(8, 5).pad(
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [
                  InkText.caption(
                    modelLabel,
                    color: theme.inkPrimary,
                    fontWeight: FontWeight.w500,
                    singleLine: true,
                  ).flexible,
                  BistreUiIcon.chevronDown.glyph(13, theme.inkMuted),
                ],
              ),
            ),
          ),
        ),
      );

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => Container(
    height: 44,
    padding: BistreSpacing.xy(10, 0),
    decoration: BoxDecoration(
      color: theme.bgSurface,
      border: Border(bottom: BorderSide(color: theme.borderHairline)),
    ),
    child: Row(
      children: [
        _buildModelPill(
          theme,
          ctrl.activeProviderModelDisplay.isNotEmpty
              ? ctrl.activeProviderModelDisplay
              : l10n.t(L10nKey.quickAskTitle),
        ).exp,
        const SizedBox(width: 6),
        _iconButton(
          BistreUiIcon.newChat,
          l10n.t(L10nKey.sidebarNewFolio),
          () => unawaited(_startNewChat()),
        ),
        _iconButton(
          _pinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
          l10n.t(_pinned ? L10nKey.quickAskUnpin : L10nKey.quickAskPin),
          () => unawaited(_togglePin()),
          pinned: _pinned,
        ),
        _iconButton(
          BistreUiIcon.exportIcon,
          l10n.t(L10nKey.quickAskOpenInMain),
          () => unawaited(_openInMain()),
        ),
      ],
    ),
  );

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
    builder: (_, _) => ctrl.toast.value == null
        ? const SizedBox.shrink()
        : Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: theme.bgSurface,
            child: InkText.caption(
              l10n.t(ctrl.toast.value!.key),
              color: theme.inkSecondary,
            ),
          ),
  );

  Widget _buildNotices(FolioController ctrl) {
    final banners = [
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
    return banners.isEmpty
        ? const SizedBox.shrink()
        : SingleChildScrollView(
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

  Widget _iconButton(
    BistreUiIcon icon,
    String label,
    VoidCallback? onPressed, {
    bool pinned = false,
    Color? color,
  }) => BistreIconButton(
    icon: icon,
    dimension: 30,
    size: 15,
    active: pinned,
    selected: pinned,
    color: color,
    semanticsLabel: label,
    onPressed: onPressed,
  );

  Widget _buildComposer(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final attachments = ctrl.attachments;
    final streaming = ctrl.isStreaming;
    final attachLabel = l10n.t(L10nKey.composerAttachFile);
    Widget guardedBtn(BistreUiIcon i, L10nKey k, Future<void> Function() fn) =>
        _iconButton(i, l10n.t(k), _guard(fn));
    return Container(
      padding: BistreSpacing.xy(10, 6),
      decoration: BoxDecoration(
        color: theme.bgSurface,
        border: Border(top: BorderSide(color: theme.borderHairline)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          if (attachments.isNotEmpty)
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                spacing: 6,
                children: [
                  for (final att in attachments)
                    buildComposerAttachmentChip(theme, l10n, ctrl, att),
                ],
              ),
            ),
          QuillInput(
            controller: _textController,
            focusNode: _composerFocus,
            placeholder: l10n.t(L10nKey.quickAskPlaceholder),
            semanticsLabel: l10n.t(L10nKey.quickAskTitle),
            maxLines: 4,
            compact: true,
            submitOnEnter: ctrl.sendOnEnter,
            onSubmitted: () => unawaited(_submit()),
          ),
          Row(
            spacing: 6,
            children: [
              guardedBtn(
                BistreUiIcon.paperclip,
                L10nKey.composerAttachFile,
                () => _pickLocalFile(attachLabel),
              ),
              guardedBtn(
                BistreUiIcon.copy,
                L10nKey.quickAskAttachClipboard,
                _attachFromClipboard,
              ),
              guardedBtn(
                BistreUiIcon.eye,
                L10nKey.quickAskTakeScreenshot,
                _captureScreenshot,
              ),
              const Spacer(),
              _iconButton(
                streaming ? BistreUiIcon.stop : BistreUiIcon.send,
                l10n.t(
                  streaming
                      ? L10nKey.chatActionStop
                      : L10nKey.shellComposerSend,
                ),
                () => unawaited(_submit()),
                color: streaming ? theme.statusErr : theme.accentWax,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
