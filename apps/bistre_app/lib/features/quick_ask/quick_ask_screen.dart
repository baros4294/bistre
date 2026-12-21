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
import '../chat/feed/folio_message_feed.dart';
import '../shell/chrome/model_picker_popover.dart';
import '../shell/controller/folio_controller.dart';
import 'quick_ask_app.dart' show QuickAskAttachmentChip;

class _QuickAskDismissIntent extends Intent {
  const _QuickAskDismissIntent();
}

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
  });

  final FolioController controller;

  @visibleForTesting
  final Future<({List<String> files, Uint8List? png})> Function()?
  onReadClipboardAttachments;

  @visibleForTesting
  final Future<String?> Function()? onReadClipboardText;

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
  bool _pinned = false;
  bool _attachingClipboard = false;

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
    if (!mounted) return;
    _composerFocus.requestFocus();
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

  Future<void> _attachFromClipboard() async {
    if (_attachingClipboard) return;
    setState(() => _attachingClipboard = true);
    try {
      final ctrl = widget.controller;
      final readFiles =
          widget.onReadClipboardAttachments ??
          BistreDesktopHost.clipboardAttachments;
      final media = await readFiles();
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
      if (!attached && mounted) {
        ctrl.showToast(L10nKey.quickAskClipboardEmpty);
      }
    } finally {
      if (mounted) {
        setState(() => _attachingClipboard = false);
        _composerFocus.requestFocus();
      }
    }
  }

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

    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.escape): _QuickAskDismissIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          _QuickAskDismissIntent: CallbackAction<_QuickAskDismissIntent>(
            onInvoke: (_) {
              _handleEscape();
              return null;
            },
          ),
        },
        child: Focus(
          child: DecoratedBox(
            decoration: BoxDecoration(color: theme.bgCanvas),
            child: ListenableBuilder(
              listenable: ctrl,
              builder: (context, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _buildHeader(theme, l10n, ctrl),
                  Expanded(child: _buildBody(theme, l10n, ctrl)),
                  _buildToastBanner(theme, l10n, ctrl),
                  _buildComposer(theme, l10n, ctrl),
                ],
              ),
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
          builder: (context, hovered, focused) => Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: hovered
                  ? theme.hoverTint
                  : theme.bgCanvas.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(BistreRadius.r6),
              border: Border.all(
                color: focused ? theme.accentBrass : theme.borderHairline,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Flexible(
                  child: Text(
                    modelLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BistreTypography.captionMeta(theme.inkPrimary)
                        .copyWith(fontWeight: FontWeight.w500),
                  ),
                ),
                const SizedBox(width: 4),
                BistreIcon(
                  BistreUiIcon.chevronDown,
                  size: 13,
                  color: theme.inkMuted,
                ),
              ],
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
          Expanded(child: _buildModelPill(theme, modelLabel)),
          const SizedBox(width: 6),
          BistreIconButton(
            icon: BistreUiIcon.newChat,
            dimension: 30,
            size: 15,
            semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
            tooltip: l10n.t(L10nKey.sidebarNewFolio),
            onPressed: () => unawaited(_startNewChat()),
          ),
          BistreIconButton(
            icon: _pinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            dimension: 30,
            size: 15,
            active: _pinned,
            selected: _pinned,
            semanticsLabel: l10n.t(
              _pinned ? L10nKey.quickAskUnpin : L10nKey.quickAskPin,
            ),
            tooltip: l10n.t(
              _pinned ? L10nKey.quickAskUnpin : L10nKey.quickAskPin,
            ),
            onPressed: () => unawaited(_togglePin()),
          ),
          BistreIconButton(
            icon: BistreUiIcon.exportIcon,
            dimension: 30,
            size: 15,
            semanticsLabel: l10n.t(L10nKey.quickAskOpenInMain),
            tooltip: l10n.t(L10nKey.quickAskOpenInMain),
            onPressed: () => unawaited(_openInMain()),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    if (ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                l10n.t(L10nKey.quickAskTitle),
                style: BistreTypography.titleMedium(theme.inkPrimary),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                l10n.t(L10nKey.quickAskEmptyHint),
                style: BistreTypography.captionMeta(theme.inkMuted),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }
    return FolioMessageFeed(
      controller: ctrl,
      onReplyToPassage: _insertQuote,
      onSelectSearchHit: (_) {},
    );
  }

  Widget _buildToastBanner(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    return ListenableBuilder(
      listenable: ctrl.toast,
      builder: (context, _) {
        final toast = ctrl.toast.value;
        if (toast == null) return const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          color: theme.bgSurface,
          child: Text(
            l10n.t(toast.key),
            style: BistreTypography.captionMeta(theme.inkSecondary),
          ),
        );
      },
    );
  }

  Widget _buildComposer(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final attachments = ctrl.attachments;
    final streaming = ctrl.isStreaming;
    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(10, 8, 10, 10),
      decoration: BoxDecoration(
        color: theme.bgSurface,
        border: Border(top: BorderSide(color: theme.borderHairline)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (attachments.isNotEmpty) ...<Widget>[
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final att in attachments)
                  QuickAskAttachmentChip(
                    name: att.name,
                    onRemove: () => ctrl.removeAttachment(att.id),
                  ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              BistreIconButton(
                icon: BistreUiIcon.paperclip,
                dimension: 32,
                size: 15,
                semanticsLabel: l10n.t(L10nKey.quickAskAttachClipboard),
                tooltip: l10n.t(L10nKey.quickAskAttachClipboard),
                onPressed: _attachingClipboard
                    ? null
                    : () => unawaited(_attachFromClipboard()),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: QuillInput(
                  controller: _textController,
                  focusNode: _composerFocus,
                  placeholder: l10n.t(L10nKey.quickAskPlaceholder),
                  semanticsLabel: l10n.t(L10nKey.quickAskTitle),
                  maxLines: 4,
                  compact: true,
                  submitOnEnter: ctrl.sendOnEnter,
                  onSubmitted: () => unawaited(_submit()),
                ),
              ),
              const SizedBox(width: 6),
              BistreIconButton(
                icon: streaming ? BistreUiIcon.stop : BistreUiIcon.send,
                dimension: 32,
                size: 15,
                active: streaming,
                color: streaming ? theme.statusErr : theme.accentWax,
                semanticsLabel: l10n.t(
                  streaming
                      ? L10nKey.chatActionStop
                      : L10nKey.shellComposerSend,
                ),
                tooltip: l10n.t(
                  streaming
                      ? L10nKey.chatActionStop
                      : L10nKey.shellComposerSend,
                ),
                onPressed: () => unawaited(_submit()),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
