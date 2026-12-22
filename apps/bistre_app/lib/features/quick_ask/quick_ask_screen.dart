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
  bool _pinned = false, _attachingClipboard = false;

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

  void _handleEscape() {
    if (AnchoredPopoverRegistry.dismissTop()) return;
    if (_modelPopoverCtrl.isShowing) return _modelPopoverCtrl.hide();
    if (!_pinned) unawaited(BistreQuickAskHost.hideQuickAskWindow());
  }

  Future<void> _togglePin() async {
    final next = !_pinned;
    setState(() => _pinned = next);
    await BistreQuickAskHost.setQuickAskPinned(next);
  }

  Future<void> _openInMain() => BistreQuickAskHost.openInMainWindow(
    threadId: widget.controller.activeThread?.id,
  );

  Future<void> _startNewChat() async {
    _textController.clear();
    await widget.controller.createNewFolio();
    if (mounted) _composerFocus.requestFocus();
  }

  Future<void> _submit() async {
    final ctrl = widget.controller;
    if (ctrl.isStreaming) return ctrl.cancelStreaming();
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
          _textController.setTextCollapsed(
            existing.isEmpty ? trimmed : '$existing\n$trimmed',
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
    _textController.setTextCollapsed(
      '> ${clean.replaceAll('\n', '\n> ')}\n\n${_textController.text}',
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
          canRequestFocus: false,
          skipTraversal: true,
          child: bistrePanel(
            theme.bgCanvas,
            child: ListenableBuilder(
              listenable: ctrl,
              builder: (context, _) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _buildHeader(theme, l10n),
                  _buildBody(theme, l10n).exp,
                  _buildToastBanner(theme, l10n),
                  _buildComposer(theme, l10n),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildModelPill(BistreThemeData theme, String modelLabel) =>
      FolioOverlay(
        controller: _modelPopoverCtrl,
        overlayBuilder: (_) => ModelPickerPopover(
          controller: widget.controller,
          link: _modelPillLink,
          anchorKey: _modelPillKey,
          onDismiss: _modelPopoverCtrl.hide,
        ),
        child: CompositedTransformTarget(
          link: _modelPillLink,
          child: ValueListenableBuilder<bool>(
            valueListenable: _modelPopoverCtrl.openListenable,
            builder: (_, open, _) => BistreInteractive(
              key: _modelPillKey,
              onTap: _modelPopoverCtrl.toggle,
              semanticsLabel: modelLabel,
              expanded: open,
              builder: (context, hovered, focused) => bistrePanel(
                hovered
                    ? theme.hoverTint
                    : theme.bgCanvas.withValues(alpha: 0.6),
                radius: BistreRadius.chip,
                border: focused ? theme.accentBrass : theme.borderHairline,
                child: BistreSpacing.xy(8, 5).pad(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      InkText.caption(
                        modelLabel,
                        color: theme.inkPrimary,
                        singleLine: true,
                      ).flexible,
                      const SizedBox(width: 4),
                      BistreUiIcon.chevronDown.glyph(13, theme.inkMuted),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Widget _iconBtn(
    BistreLocalizationController l10n,
    BistreUiIcon icon,
    L10nKey key,
    VoidCallback? onPressed, {
    double dimension = 30,
    bool? active,
    bool? selected,
    Color? color,
  }) => BistreIconButton(
    icon: icon,
    dimension: dimension,
    size: 15,
    active: active,
    selected: selected,
    color: color,
    semanticsLabel: l10n.t(key),
    onPressed: onPressed,
  );

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final modelLabel = widget.controller.activeProviderModelDisplay.isNotEmpty
        ? widget.controller.activeProviderModelDisplay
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
          _iconBtn(
            l10n,
            BistreUiIcon.newChat,
            L10nKey.sidebarNewFolio,
            () => unawaited(_startNewChat()),
          ),
          _iconBtn(
            l10n,
            _pinned ? BistreUiIcon.pinFilled : BistreUiIcon.pin,
            _pinned ? L10nKey.quickAskUnpin : L10nKey.quickAskPin,
            () => unawaited(_togglePin()),
            active: _pinned,
            selected: _pinned,
          ),
          _iconBtn(
            l10n,
            BistreUiIcon.exportIcon,
            L10nKey.quickAskOpenInMain,
            () => unawaited(_openInMain()),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(BistreThemeData theme, BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    if (ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming) {
      return (const EdgeInsets.symmetric(horizontal: 24))
          .pad(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                InkText(
                  l10n.t(L10nKey.quickAskTitle),
                  role: InkTextRole.titleMedium,
                  color: theme.inkPrimary,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 6),
                InkText.caption(
                  l10n.t(L10nKey.quickAskEmptyHint),
                  color: theme.inkMuted,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          )
          .centered;
    }
    return FolioMessageFeed(controller: ctrl, onReplyToPassage: _insertQuote);
  }

  Widget _buildToastBanner(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) => ListenableBuilder(
    listenable: widget.controller.toast,
    builder: (context, _) {
      final toast = widget.controller.toast.value;
      if (toast == null) return const SizedBox.shrink();
      return ColoredBox(
        color: theme.bgSurface,
        child: BistreSpacing.xy(
          12,
          6,
        ).pad(InkText.caption(l10n.t(toast.key), color: theme.inkSecondary)),
      );
    },
  );

  Widget _buildComposer(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final ctrl = widget.controller;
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
            spacing: 6,
            children: [
              _iconBtn(
                l10n,
                BistreUiIcon.paperclip,
                L10nKey.quickAskAttachClipboard,
                _attachingClipboard
                    ? null
                    : () => unawaited(_attachFromClipboard()),
                dimension: 32,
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
              ).exp,
              _iconBtn(
                l10n,
                streaming ? BistreUiIcon.stop : BistreUiIcon.send,
                streaming ? L10nKey.chatActionStop : L10nKey.shellComposerSend,
                () => unawaited(_submit()),
                dimension: 32,
                color: streaming ? theme.statusErr : theme.accentWax,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
