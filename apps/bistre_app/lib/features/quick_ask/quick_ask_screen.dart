import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../app/shell_notifiers.dart' show ToastTone;
import '../../design/overlays/popover_placement.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../../platform/desktop_host.dart';
import '../chat/composer/composer_asides.dart' show buildComposerAttachmentChip;
import '../chat/composer/composer_phone_controls.dart'
    show ComposerCircleAction;
import '../chat/feed/folio_message_feed.dart';
import '../shell/chrome/model_picker_popover.dart';
import '../shell/controller/folio_controller.dart';
import '../shell/screen/folio_shell_overlays.dart'
    show buildFolioDetailOverlayLayer;
import 'quick_ask_context_popover.dart';

/// Compact always-on-top Quick Ask mini-window workspace:
/// - Model selector pill, new chat button, pin toggle, and Open in main window handoff
/// - Live streaming reply feed backed by [FolioController] and `bistre-core`
/// - Explicit-click clipboard attach (text, image, or file); never auto-reads clipboard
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
  final FolioOverlayController _contextPopoverCtrl = FolioOverlayController();
  final LayerLink _modelPillLink = LayerLink();
  final LayerLink _contextPillLink = LayerLink();
  final GlobalKey _modelPillKey = GlobalKey();
  final GlobalKey _contextPillKey = GlobalKey();
  VoidCallback? _detachShown;
  String? _selectedProjectId;
  String? _lastActiveThreadId;
  bool _pinned = false, _busyAttachment = false, _focused = false;
  bool _hasText = false;

  @override
  void initState() {
    super.initState();
    _syncActiveThreadProject(widget.controller);
    _composerFocus.addListener(_onFocusChanged);
    _textController.addListener(_onTextChanged);
    _detachShown = BistreQuickAskHost.attachQuickAskShownListener(_onShown);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onShown());
  }

  void _onFocusChanged() {
    if (_focused != _composerFocus.hasFocus && mounted) {
      setState(() => _focused = _composerFocus.hasFocus);
    }
  }

  void _onTextChanged() {
    final has = _textController.text.trim().isNotEmpty;
    if (has != _hasText && mounted) setState(() => _hasText = has);
  }

  void _syncActiveThreadProject(FolioController ctrl) {
    final activeId = ctrl.activeThread?.id;
    if (activeId == _lastActiveThreadId) return;
    _lastActiveThreadId = activeId;
    _selectedProjectId = ctrl.activeThread?.workspaceId;
  }

  @override
  void dispose() {
    _detachShown?.call();
    _composerFocus
      ..removeListener(_onFocusChanged)
      ..dispose();
    _textController
      ..removeListener(_onTextChanged)
      ..dispose();
    super.dispose();
  }

  void _onShown() {
    if (mounted) _composerFocus.requestFocus();
  }

  Object? _handleEscape() {
    if (AnchoredPopoverRegistry.dismissTop()) return null;
    if (_contextPopoverCtrl.isShowing) {
      _contextPopoverCtrl.hide();
    } else if (_modelPopoverCtrl.isShowing) {
      _modelPopoverCtrl.hide();
    } else if (widget.controller.previewingAttachment != null) {
      widget.controller.closeAttachmentPreview();
    } else if (widget.controller.inspectingTurnNode != null) {
      widget.controller.closeTurnDetails();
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

  Future<void> _sendToActiveMainChat() async {
    final ctrl = widget.controller;
    final text = _textController.text.trim();
    final paths = [
      for (final att in ctrl.attachments)
        if (att.path.isNotEmpty) att.path,
    ];
    if (text.isEmpty && paths.isEmpty) {
      ctrl.showToast(L10nKey.quickAskNothingToSend);
      return;
    }
    final sent = await BistreQuickAskHost.sendToActiveMainChat(
      text: text,
      attachmentPaths: paths,
    );
    if (!sent || !mounted) return;
    _textController.clear();
    List.of(ctrl.attachments).map((a) => a.id).forEach(ctrl.removeAttachment);
    ctrl.showToast(L10nKey.quickAskSentToMain, tone: ToastTone.ok);
    _composerFocus.requestFocus();
  }

  Future<void> _startNewChat() async {
    _textController.clear();
    await widget.controller.createNewFolio(projectId: _selectedProjectId);
    _onShown();
  }

  Future<void> _submit() async {
    final ctrl = widget.controller, text = _textController.text.trim();
    if (ctrl.isStreaming
        ? text.isEmpty
        : (text.isEmpty && ctrl.attachments.isEmpty)) {
      return;
    }
    _textController.clear();
    final ok = await ctrl.submitPassage(
      text,
      lane: ctrl.isStreaming ? 'follow_up' : 'steer',
    );
    if (!ok && mounted && _textController.text.isEmpty) {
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
    var attached =
        ctrl.attachments.length > before ||
        await _attachPng('clipboard', media.png);
    if (!attached) {
      final text =
          await (widget.onReadClipboardText?.call() ??
              Clipboard.getData(Clipboard.kTextPlain).then((d) => d?.text));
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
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
            child: Stack(
              fit: StackFit.expand,
              children: [
                ListenableBuilder(
                  listenable: ctrl,
                  builder: (_, _) {
                    _syncActiveThreadProject(ctrl);
                    return bistreColumn([
                      _buildHeader(theme, l10n, ctrl),
                      _buildBody(theme, l10n, ctrl).exp,
                      buildQuickAskToastBanner(theme, l10n, ctrl),
                      buildQuickAskNotices(
                        ctrl,
                        () => unawaited(_openInMain()),
                      ),
                      _buildComposer(theme, l10n, ctrl),
                    ], max: true);
                  },
                ),
                buildFolioDetailOverlayLayer(ctrl),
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
    final proj = _selectedProjectId == null
        ? null
        : ctrl.projects.where((p) => p.id == _selectedProjectId).firstOrNull;
    final projName = proj?.name.trim().isNotEmpty == true
        ? proj!.name.trim()
        : l10n.t(L10nKey.quickAskContextLoose);
    final isPlan = ctrl.activeThread?.mode == 'plan';
    return buildQuickAskHeader(
      theme: theme,
      l10n: l10n,
      modelPill: buildQuickAskHeaderPill(
        targetKey: _modelPillKey,
        overlayController: _modelPopoverCtrl,
        link: _modelPillLink,
        theme: theme,
        label: ctrl.activeProviderModelDisplay.isNotEmpty
            ? ctrl.activeProviderModelDisplay
            : l10n.t(L10nKey.quickAskTitle),
        overlayBuilder: (_) => ModelPickerPopover(
          controller: ctrl,
          link: _modelPillLink,
          anchorKey: _modelPillKey,
          onDismiss: _modelPopoverCtrl.hide,
        ),
      ),
      contextPill: buildQuickAskHeaderPill(
        buttonKey: const ValueKey('quick_ask_context_pill'),
        targetKey: _contextPillKey,
        overlayController: _contextPopoverCtrl,
        link: _contextPillLink,
        theme: theme,
        label:
            '$projName · ${l10n.t(isPlan ? L10nKey.modePlan : L10nKey.modeAct)}',
        accented: isPlan || _selectedProjectId != null,
        overlayBuilder: (_) => QuickAskContextPopover(
          controller: ctrl,
          link: _contextPillLink,
          anchorKey: _contextPillKey,
          selectedProjectId: _selectedProjectId,
          onDismiss: _contextPopoverCtrl.hide,
          onSelectProject: (id) => setState(() => _selectedProjectId = id),
        ),
      ),
      pinned: _pinned,
      onNewChat: () => unawaited(_startNewChat()),
      onTogglePin: () => unawaited(_togglePin()),
      onSendToMain: () => unawaited(_sendToActiveMainChat()),
      onOpenInMain: () => unawaited(_openInMain()),
    );
  }

  Widget _buildBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming
      ? BistreSpacing.sym(24)
            .pad(
              Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  InkText.title(
                    l10n.t(L10nKey.quickAskTitle),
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
      : FolioMessageFeed(
          controller: ctrl,
          onReplyToPassage: _insertQuote,
          onFocusComposer: _composerFocus.requestFocus,
        );

  Widget _buildComposer(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final attachments = ctrl.attachments;
    final hasContent = _hasText || attachments.isNotEmpty;
    return BistreSpacing.steb(10, 4, 10, 8).pad(
      DecoratedBox(
        key: const ValueKey('quick_ask_composer_sheet'),
        decoration: BoxDecoration(
          color: theme.bgElevated,
          borderRadius: BistreRadius.sheet,
          border: Border.all(
            color: _focused ? theme.accentBrass : theme.borderControl,
            width: _focused ? 1.5 : 1,
          ),
          boxShadow: theme.floatingShadow,
        ),
        child: bistreColumn([
          if (ctrl.pendingSteering.isNotEmpty)
            BistreSpacing.steb(
              10,
              8,
              10,
              0,
            ).pad(buildQuickAskQueuedStrip(theme, l10n, ctrl)),
          if (attachments.isNotEmpty)
            BistreSpacing.steb(10, 8, 10, 0).pad(
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: bistreRow([
                  for (final att in attachments)
                    buildComposerAttachmentChip(theme, l10n, ctrl, att),
                ], spacing: 6),
              ),
            ),
          BistreSpacing.steb(14, 8, 14, 14).pad(
            QuillInput(
              controller: _textController,
              focusNode: _composerFocus,
              placeholder: l10n.t(L10nKey.quickAskPlaceholder),
              semanticsLabel: l10n.t(L10nKey.quickAskTitle),
              maxLines: 4,
              compact: true,
              frameless: true,
              showFocusBorder: false,
              submitOnEnter: ctrl.sendOnEnter,
              onSubmitted: () => unawaited(_submit()),
            ),
          ),
          _buildComposerActions(l10n, ctrl, hasContent),
        ]),
      ),
    );
  }

  Widget _buildComposerActions(
    BistreLocalizationController l10n,
    FolioController ctrl,
    bool hasContent,
  ) {
    final streaming = ctrl.isStreaming;
    final attachLabel = l10n.t(L10nKey.composerAttachFile);
    return BistreSpacing.steb(8, 0, 8, 6).pad(
      bistreRow(
        [
          for (final (icon, key, fn) in [
            (
              BistreUiIcon.paperclip,
              L10nKey.composerAttachFile,
              () => _pickLocalFile(attachLabel),
            ),
            (
              BistreUiIcon.copy,
              L10nKey.quickAskAttachClipboard,
              _attachFromClipboard,
            ),
            (
              BistreUiIcon.eye,
              L10nKey.quickAskTakeScreenshot,
              _captureScreenshot,
            ),
          ])
            quickAskIconButton(
              icon,
              l10n.t(key),
              _busyAttachment ? null : () => unawaited(fn()),
            ),
          const Spacer(),
          if (streaming)
            ComposerCircleAction(
              key: const ValueKey('quick_ask_stop_button'),
              icon: BistreUiIcon.stop,
              semanticsLabel: l10n.t(L10nKey.chatActionStop),
              danger: true,
              size: 32,
              iconSize: 14,
              onPressed: () => unawaited(ctrl.cancelStreaming()),
            ),
          ComposerCircleAction(
            key: const ValueKey('quick_ask_send_button'),
            icon: BistreUiIcon.send,
            semanticsLabel: l10n.t(
              streaming
                  ? L10nKey.quickAskQueueMessage
                  : L10nKey.shellComposerSend,
            ),
            primary: !streaming && hasContent,
            muted: !hasContent,
            size: 32,
            iconSize: 15,
            onPressed: () => unawaited(_submit()),
          ),
        ],
        spacing: 6,
        max: true,
      ),
    );
  }
}
