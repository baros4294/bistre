import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart'
    show BistreListboxStep;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import '../overlays/turn_rewind_overlay.dart' show EmptyComposerEscapeTracker;
import 'composer_asides.dart';
import 'composer_folder_button.dart';
import 'composer_model_pill.dart';
import 'composer_notice.dart';
import 'composer_phone_controls.dart';
import 'composer_plus_control.dart';
import 'composer_popover_anchor.dart';
import 'composer_slash_commands.dart' show canApplyAsyncComposerInsert;
import 'composer_toolbar_layout.dart'
    show ComposerToolbarLayout, ComposerTrayWrap;
import 'composer_tools_control.dart';
import 'composer_trigger_menu.dart';
import 'draft_breakdown_debouncer.dart';
import 'folio_composer_parts.dart';
import 'shared_todo_ledger_bar.dart';
import 'thinking_control.dart' show isExplicitThinkingValue;

/// Unified floating composer sheet respecting user reading width:
/// - Quoted-reply bar
/// - IME-safe `QuillInput`
/// - Inline diagnostic alert banner
/// - Quick Assistant switcher (zero hardcoded mode badges) & crisp Send/Stop CTA
class FolioComposer extends StatefulWidget {
  const FolioComposer({
    super.key,
    required this.controller,
    required this.focusNode,
  });

  final FolioController controller;
  final FocusNode focusNode;

  @override
  State<FolioComposer> createState() => _FolioComposerState();
}

class _FolioComposerState extends State<FolioComposer> {
  /// Phone: the tray of occasional controls under the field is open.
  bool _trayOpen = false;

  final _textController = TextEditingController();
  final _compactFieldKey = GlobalKey();
  final _sheetKey = GlobalKey(debugLabel: 'composer_sheet');
  late final _contentInsertion = ContentInsertionConfiguration(
    allowedMimeTypes: kComposerInsertedImageMimeTypes,
    onContentInserted: (c) {
      if (!mounted) return;
      unawaited(
        handleKeyboardImageInsertion(
          widget.controller,
          c,
          BistreLocalizations.of(context).t(L10nKey.composerPastedImageName),
          () => mounted,
        ),
      );
    },
  );

  /// The text last handed to the draft save, so selection-only changes save nothing.
  String _lastDraftText = '', _triggerPrefix = '', _triggerQuery = '';
  late final _draftBreakdown = DraftBreakdownDebouncer(widget.controller);

  /// Text that was sent while the IME was still composing; removed once it commits.
  String? _sentWhileComposing;
  final ImeSubmitGuard _imeGuard = ImeSubmitGuard();
  int _syncedDraftEpoch = -1, _triggerSelectedIndex = 0;
  bool _restoredDraftBannerVisible = false;
  late int _syncedInsertEpoch =
      widget.controller.composerDraftController.draftInsert?.epoch ?? 0;
  final EmptyComposerEscapeTracker _escTracker = EmptyComposerEscapeTracker();

  /// Every change to the text, typed or programmatic (a clear after sending, a slash command,
  /// an inserted skill), updates the saved draft. A restored draft is not saved back.
  void _onComposerTextChanged() {
    _escTracker.reset();
    final val = _textController.value;
    final composing = isImeComposing(val);
    _imeGuard.observeComposing(composing);
    if (_imeGuard.consumeStaleClearedText(val.text)) {
      _textController.value = TextEditingValue.empty;
      _lastDraftText = '';
      return;
    }
    // Edits skipped during an IME composition run as soon as it ends.
    if (!composing) {
      final sent = _sentWhileComposing;
      if (sent != null) {
        _sentWhileComposing = null;
        _clearSentText(sent);
        return;
      }
      _syncDraftIfEpochChanged();
    }
    final text = _textController.text;
    if (text.isEmpty && _restoredDraftBannerVisible) {
      setState(() => _restoredDraftBannerVisible = false);
    }
    if (text == _lastDraftText) return;
    _lastDraftText = text;
    widget.controller.composerDraftController.scheduleDraftSave(text);
    _draftBreakdown.schedule(text, isMounted: () => mounted);
  }

  void _handleTextChanged(String text) {
    final (nextTrigger, nextQuery) = parseComposerTrigger(text);
    if (nextTrigger == '@' && _triggerPrefix != '@') {
      unawaited(
        widget.controller.threadWorkspaceController.loadWorkspaceEntries(),
      );
    } else if (nextTrigger == '/' && _triggerPrefix != '/') {
      unawaited(
        widget.controller.memoryCronController.refreshDiscoveredSkills(),
      );
    }
    if (nextTrigger == _triggerPrefix && nextQuery == _triggerQuery) return;
    setState(() {
      _triggerPrefix = nextTrigger;
      _triggerQuery = nextQuery;
      _triggerSelectedIndex = 0;
    });
  }

  void _applyTriggerOption(String token) {
    final ctrl = widget.controller;
    _clearTriggerMenu();
    if (token == '@mount') {
      _textController.setTextCollapsed(
        replaceComposerMentionToken(_textController.text, ''),
      );
      unawaited(chooseChatFolder(ctrl, token));
      return;
    }
    if (token.startsWith('/')) {
      runComposerSlashCommand(
        token: token,
        ctrl: ctrl,
        textController: _textController,
        focusNode: widget.focusNode,
        l10n: BistreLocalizations.of(context),
        isMounted: () => mounted,
      );
      return;
    }
    final next = replaceComposerMentionToken(_textController.text, token);
    _textController.setTextCollapsed(next);
    _handleTextChanged(next);
    widget.focusNode.requestFocus();
  }

  @override
  void initState() {
    super.initState();
    widget.controller.threadStore.addListener(_syncDraftIfEpochChanged);
    _syncDraftIfEpochChanged();
    _textController.addListener(_onComposerTextChanged);
  }

  @override
  void dispose() {
    _draftBreakdown.dispose();
    _imeGuard.reset();
    widget.controller.threadStore.removeListener(_syncDraftIfEpochChanged);
    _textController.removeListener(_onComposerTextChanged);
    unawaited(widget.controller.flushPendingDraft());
    _textController.dispose();
    super.dispose();
  }

  void _syncDraftIfEpochChanged() {
    if (isImeComposing(_textController.value)) return;
    final insert = widget.controller.composerDraftController.draftInsert;
    if (insert != null && insert.epoch != _syncedInsertEpoch) {
      _syncedInsertEpoch = insert.epoch;
      _appendDraft(insert.text, '\n\n', focus: true);
    }
    final epoch = widget.controller.draftEpoch;
    if (epoch == _syncedDraftEpoch) return;
    _syncedDraftEpoch = epoch;
    _syncedInsertEpoch = insert?.epoch ?? 0;
    final restored = _lastDraftText = widget.controller.restoredDraft;
    final showBanner = restored.trim().isNotEmpty;
    if (showBanner != _restoredDraftBannerVisible) {
      if (mounted) {
        setState(() => _restoredDraftBannerVisible = showBanner);
      } else {
        _restoredDraftBannerVisible = showBanner;
      }
    }
    if (_textController.text != restored) {
      _textController.setTextCollapsed(restored);
    }
  }

  void _discardRestoredDraft() {
    _clearTriggerMenu();
    _lastDraftText = '';
    _textController.value = TextEditingValue.empty;
    widget.controller.composerDraftController.scheduleDraftSave('');
    if (_restoredDraftBannerVisible && mounted) {
      setState(() => _restoredDraftBannerVisible = false);
    }
    widget.focusNode.requestFocus();
  }

  /// Removes exactly the text that was sent. Anything typed while the message was being sent
  /// stays, and the field is never edited during IME composition unless [armStaleGuard] flushes.
  void _clearSentText(String sent, {bool armStaleGuard = false}) {
    _clearTriggerMenu();
    if (_restoredDraftBannerVisible && mounted) {
      setState(() => _restoredDraftBannerVisible = false);
    }
    final value = _textController.value;
    if (!armStaleGuard && isImeComposing(value)) {
      _sentWhileComposing = sent;
      return;
    }
    if (armStaleGuard) _imeGuard.armStaleClear(sent);
    final current = value.text;
    if (current == sent) {
      _textController.value = TextEditingValue.empty;
    } else if (current.startsWith(sent)) {
      _textController.setTextCollapsed(
        current.substring(sent.length).trimLeft(),
      );
    }
  }

  void _appendDraft(String? text, String sep, {bool focus = false}) {
    if (text == null || !mounted || isImeComposing(_textController.value)) {
      return;
    }
    final cur = _textController.text.trimRight();
    final next = cur.isEmpty ? text : '$cur$sep$text';
    _textController.setTextCollapsed(next);
    _handleTextChanged(next);
    if (focus) widget.focusNode.requestFocus();
  }

  /// Speech to text once; the words join the draft (never while an IME composes).
  Future<void> _dictate() async {
    final ctrl = widget.controller;
    final targetThreadId = ctrl.activeThread?.id;
    final targetEpoch = ctrl.draftEpoch;
    final text = await ctrl.voiceController.dictateVoiceOnce();
    if (text == null ||
        !canApplyAsyncComposerInsert(
          ctrl,
          _textController,
          () => mounted,
          targetThreadId,
          targetEpoch,
          requireEmpty: false,
        )) {
      return;
    }
    _appendDraft(text, ' ');
  }

  Future<void> _pullQueuedToComposer({String? steeringId}) async {
    final msg = await widget.controller.sessionOpsController
        .pullSteeringMessageToComposer(steeringId: steeringId);
    if (msg == null || !mounted) return;
    if (msg.attachments.isNotEmpty) {
      widget.controller.restoreSteeringAttachments(msg.attachments);
    }
    if (msg.content.isNotEmpty) {
      _appendDraft(msg.content, '\n\n', focus: true);
    } else if (msg.attachments.isNotEmpty) {
      widget.focusNode.requestFocus();
    }
  }

  ({List<ComposerTriggerItem> items, int totalCount}) _buildTriggerResult(
    BistreLocalizationController l10n,
  ) => buildComposerTriggerResult(
    _triggerPrefix,
    _triggerQuery,
    l10n,
    widget.controller,
  );

  List<ComposerTriggerItem> _buildTriggerItems(
    BistreLocalizationController l10n,
  ) => _buildTriggerResult(l10n).items;

  void _clearTriggerMenu() {
    if (!mounted || (_triggerPrefix.isEmpty && _triggerQuery.isEmpty)) return;
    setState(() => _triggerPrefix = _triggerQuery = '');
    _triggerSelectedIndex = 0;
  }

  void _openSlashMenu() {
    if (!mounted) return;
    final cur = _textController.text;
    final trimmed = cur.trimLeft();
    if (trimmed.isEmpty) {
      _textController.setTextCollapsed('/');
      _handleTextChanged('/');
    } else if (trimmed.startsWith('/') && !trimmed.contains(RegExp(r'\s'))) {
      _handleTextChanged(cur);
    } else {
      unawaited(
        widget.controller.memoryCronController.refreshDiscoveredSkills(),
      );
      setState(() {
        _triggerPrefix = '/';
        _triggerQuery = '';
        _triggerSelectedIndex = 0;
      });
    }
    widget.focusNode.requestFocus();
  }

  void _openMentionMenu() {
    if (!mounted) return;
    final cur = _textController.text;
    final next = cur.isEmpty
        ? '@'
        : RegExp(r'(?:^|\s)@$').hasMatch(cur)
        ? cur
        : RegExp(r'\s$').hasMatch(cur)
        ? '$cur@'
        : '$cur @';
    if (next != cur) {
      _textController.setTextCollapsed(next);
    }
    _handleTextChanged(next);
    widget.focusNode.requestFocus();
  }

  bool _applyHighlightedTrigger(BistreLocalizationController l10n) {
    final items = _buildTriggerItems(l10n);
    if (items.isEmpty) return false;
    _applyTriggerOption(
      items[_triggerSelectedIndex.clamp(0, items.length - 1)].token,
    );
    return true;
  }

  Future<void> _submit({
    bool fromSendButton = false,
    String? steeringLane,
  }) async {
    final lane =
        steeringLane ??
        (fromSendButton && widget.controller.isStreaming
            ? 'follow_up'
            : 'steer');
    final flushed = fromSendButton && flushImeComposition(_textController);
    final l10n = BistreLocalizations.of(context);
    // The text field takes Enter before the menu's key handler sees it: while the `/` or `@`
    // menu is open, Enter picks the highlighted entry and never sends the typed command.
    if (_triggerPrefix.isNotEmpty && !fromSendButton) {
      if (isImeComposing(_textController.value) ||
          _imeGuard.recentlyEndedComposing()) {
        return;
      }
      if (_applyHighlightedTrigger(l10n)) return;
    }
    final text = _textController.text;
    if (await runComposerArgumentCommand(
      text: text,
      ctrl: widget.controller,
      textController: _textController,
      l10n: l10n,
      clearSentText: (s) => _clearSentText(s, armStaleGuard: flushed),
      isMounted: () => mounted,
    )) {
      return;
    }
    if (await widget.controller.submitPassage(text, lane: lane) && mounted) {
      BistreHaptics.confirm();
      _clearSentText(text, armStaleGuard: flushed);
    }
  }

  KeyEventResult _onComposerKeyEvent(
    KeyEvent event,
    BistreLocalizationController l10n,
  ) {
    final ctrl = widget.controller;
    if ((event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        isImeComposing(_textController.value)) {
      return KeyEventResult.ignored;
    }
    final isDown = event is KeyDownEvent;
    final empty = _triggerPrefix.isEmpty && _textController.text.isEmpty;
    if (isDown && _escTracker.onKeyDown(event.logicalKey, empty, ctrl)) {
      return KeyEventResult.handled;
    }
    if (_triggerPrefix.isEmpty) {
      if (!isDown) return KeyEventResult.ignored;
      final keys = HardwareKeyboard.instance;
      if (keys.isControlPressed || keys.isMetaPressed || keys.isShiftPressed) {
        return KeyEventResult.ignored;
      }
      if (event.logicalKey == LogicalKeyboardKey.enter &&
          keys.isAltPressed &&
          ctrl.isStreaming) {
        if (!_imeGuard.recentlyEndedComposing()) {
          unawaited(_submit(steeringLane: 'follow_up'));
        }
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
          ctrl.pendingSteering.isNotEmpty &&
          (keys.isAltPressed || _textController.text.isEmpty)) {
        unawaited(_pullQueuedToComposer());
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final items = _buildTriggerItems(l10n);
    if (items.isEmpty) return KeyEventResult.ignored;
    if (isDown && event.logicalKey == LogicalKeyboardKey.escape) {
      _clearTriggerMenu();
      return KeyEventResult.handled;
    }
    final stepped = BistreListboxStep.nextIndex(
      event,
      currentIndex: _triggerSelectedIndex,
      itemCount: items.length,
      allowHomeEnd: true,
      allowRepeat: true,
      composingValue: _textController.value,
    );
    if (stepped != null) {
      setState(() => _triggerSelectedIndex = stepped);
      return KeyEventResult.handled;
    }
    if (isDown &&
        (event.logicalKey == LogicalKeyboardKey.tab ||
            event.logicalKey == LogicalKeyboardKey.enter)) {
      if (event.logicalKey == LogicalKeyboardKey.enter &&
          _imeGuard.recentlyEndedComposing()) {
        return KeyEventResult.handled;
      }
      _applyHighlightedTrigger(l10n);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _buildTriggerMenu(BistreLocalizationController l10n) =>
      ListenableBuilder(
        listenable: Listenable.merge([
          widget.controller.catalog,
          widget.controller.threadStore,
        ]),
        builder: (context, _) {
          final result = _buildTriggerResult(l10n);
          final items = result.items;
          if (items.isEmpty) return const SizedBox.shrink();
          return ComposerTriggerMenu(
            title: l10n.t(
              _triggerPrefix == '/'
                  ? L10nKey.composerSlashTitle
                  : L10nKey.composerMentionTitle,
            ),
            items: items,
            totalCount: result.totalCount,
            query: _triggerQuery,
            selectedIndex: _triggerSelectedIndex.clamp(0, items.length - 1),
            reduceMotionOverride: widget.controller.reduceMotionOverride,
            onHoverIndex: (i) => setState(() => _triggerSelectedIndex = i),
            onSelect: (item) => _applyTriggerOption(item.token),
          );
        },
      );

  Widget _gauge(bool compact) => buildComposerContextGauge(
    widget.controller,
    compact: compact,
    overLimit:
        widget.controller.lastDiagnosticKey == 'diag.provider.context_overflow',
    draftText: () => _textController.text,
  );

  List<Widget> _baseLeadingButtons(BistreLocalizationController l10n) {
    final ctrl = widget.controller, attach = l10n.t(L10nKey.composerAttachFile);
    return <Widget>[
      BistreIconButton(
        icon: BistreUiIcon.paperclip,
        size: 15,
        dimension: 30,
        semanticsLabel: attach,
        onPressed: () => unawaited(
          ctrl.attachmentController.pickComposerAttachment(
            title: attach,
            filterLabel: attach,
          ),
        ),
      ),
      ComposerFolderButton(controller: ctrl),
    ];
  }

  Widget _buildCompactRow(
    BuildContext context,
    EngineModelCatalogInfo? info,
    Widget composerField,
  ) {
    final ctrl = widget.controller, bd = ctrl.contextBreakdown.value;
    final limit = bd.limitTokens ?? ctrl.activeContextLimitOrFetch;
    final showGauge =
        limit != null &&
        (limit > 0 ? bd.totalSent >= limit * 0.75 : bd.totalSent > limit);
    final rowH = 36 * iconScaleOf(context);
    final trayToggle = ComposerTrayToggle(
      open: _trayOpen,
      marked:
          ctrl.activeThreadMode == 'plan' ||
          isExplicitThinkingValue(ctrl.settings.reasoningEffort) ||
          !ctrl.isPersistentMode ||
          (info != null && ctrl.mediaOptions.hasActiveFor(info)),
      onToggle: () => setState(() => _trayOpen = !_trayOpen),
    );
    final keyedField = KeyedSubtree(
      key: _compactFieldKey,
      child: composerField,
    ).align(AlignmentDirectional.centerStart).constrain(minHeight: rowH);
    return ListenableBuilder(
      listenable: Listenable.merge([_textController, ctrl.voiceControlsState]),
      builder: (context, _) {
        final hasText =
            _textController.text.trim().isNotEmpty ||
            ctrl.attachments.isNotEmpty;
        final actions = buildComposerSendActions(
          context,
          ctrl,
          hasText: hasText,
          onSend: () => unawaited(_submit(fromSendButton: true)),
          onSteerNow: () =>
              unawaited(_submit(fromSendButton: true, steeringLane: 'steer')),
          onDictate: () => unawaited(_dictate()),
        );
        final stacked =
            ctrl.isStreaming &&
            (hasText || textScaleOf(context) > kHeaderStackTextScale);
        if (stacked) {
          return bistreColumn([
            keyedField,
            SizedBox(
              width: double.infinity,
              child: bistreWrap(
                [
                  bistreRow([
                    trayToggle,
                    if (showGauge)
                      SizedBox(height: rowH, child: _gauge(true).centered),
                  ], spacing: 8),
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
          if (showGauge)
            BistreSpacing.only(s: 8)
                .pad(SizedBox(height: rowH, child: _gauge(true).centered)),
          BistreSpacing.only(s: 8, e: 4).pad(keyedField).exp,
          actions,
        ], max: true);
      },
    );
  }

  Widget _buildCompactTray(
    BuildContext context,
    BistreLocalizationController l10n,
    EngineModelCatalogInfo? info,
  ) {
    final theme = BistreTheme.of(context), ctrl = widget.controller;
    final leadingIcons = <Widget>[
      ..._baseLeadingButtons(l10n),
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
      child: bistrePanel(
        theme.bgSurface.withValues(alpha: theme.isDark ? 0.45 : 0.50),
        radius: const BorderRadius.vertical(bottom: Radius.circular(15)),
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
                  ComposerToolsControl(controller: ctrl, compact: true),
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller, quote = ctrl.quotedExcerpt;
    final assistant = ctrl.activeAssistant, info = ctrl.activeModelInfo;
    final readingWidth = theme.typography.readingWidthPx.clamp(
      BistreSpacing.readingWidthMin,
      BistreSpacing.readingWidthMax,
    );
    final scale = textScaleOf(context),
        compact = isCompactViewport(context),
        short = isCompactHeight(context),
        shortCompact = compact && short;
    List<Widget> leadingFor(bool c) => <Widget>[
      ComposerPlusControl(
        controller: ctrl,
        compact: c,
        onTriggerSlash: _openSlashMenu,
        onTriggerMention: _openMentionMenu,
      ),
      if (ctrl.hasConfiguredProvider && ctrl.activeProvider != null) ...[
        const SizedBox(width: 2),
        ComposerModelPill(controller: ctrl, compact: c),
      ],
      const SizedBox(width: 2),
      ComposerToolsControl(controller: ctrl, compact: c),
      const SizedBox(width: 2),
      ...buildComposerModelControls(ctrl, info, compact: c),
    ];

    List<Widget> trailingFor(bool compact) => <Widget>[
      ValueListenableBuilder<int>(
        valueListenable: ctrl.voiceControlsState,
        builder: (context, _, _) => ComposerDesktopTrailingActions(
          textController: _textController,
          hasAttachments: ctrl.attachments.isNotEmpty,
          streaming: ctrl.isStreaming,
          dictating: ctrl.voiceController.dictatingActive,
          canDictate: BistreHostBridge.canDictateOrCaptureMic,
          canCaptureMic: BistreHostBridge.canCaptureMic,
          liveVoiceActive: ctrl.voiceController.liveVoiceActive,
          compact: compact,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          onSend: () => unawaited(_submit(fromSendButton: true)),
          onSteerNow: () =>
              unawaited(_submit(fromSendButton: true, steeringLane: 'steer')),
          onStop: () =>
              unawaited(ctrl.composerDraftController.cancelStreaming()),
          onDictate: () => unawaited(_dictate()),
          onToggleLive: () =>
              unawaited(ctrl.voiceController.toggleLiveVoiceSession()),
        ),
      ),
    ];
    final rawPlaceholder = ctrl.isStreaming
        ? l10n.t(L10nKey.composerSteerPlaceholder)
        : assistant != null &&
              !(assistant.isBuiltin &&
                  assistant.name.trim().toLowerCase() == 'default')
        ? l10n.t(L10nKey.composerPlaceholderAssistant, {
            'name': l10n.isolate(assistant.name),
          })
        : l10n.t(L10nKey.shellComposerMessageBistre);
    final placeholder =
        l10n.textDirection == TextDirection.rtl &&
            !rawPlaceholder.contains('\u2066')
        ? rawPlaceholder.replaceAll('Bistre', bidiIsolateLtr('Bistre'))
        : rawPlaceholder;

    final Widget composerField = Focus(
      onKeyEvent: (_, event) => _onComposerKeyEvent(event, l10n),
      // Ctrl+V and the touch toolbar's Paste: copied files, a picture, or long text join
      // the message as files.
      child: Actions(
        actions: <Type, Action<Intent>>{
          PasteTextIntent: CallbackAction<PasteTextIntent>(
            onInvoke: (_) => unawaited(
              pasteIntoComposer(
                ctrl,
                l10n,
                _textController,
                () => mounted,
                _handleTextChanged,
              ),
            ),
          ),
        },
        child: QuillInput(
          key: const Key('composer_input'),
          controller: _textController,
          focusNode: widget.focusNode,
          placeholder: placeholder,
          semanticsLabel: placeholder,
          placeholderMaxLines: 1,
          maxLines: compact && scale >= kHeaderStackTextScale
              ? 2
              : (compact ? 4 : 6),
          submitOnEnter: ctrl.sendOnEnter,
          frameless: true,
          showFocusBorder: false,
          scrollEdgeFade: true,
          scrollEdgeFadeColor: theme.bgElevated,
          contentInsertionConfiguration: _contentInsertion,
          onSubmitted: () => unawaited(_submit()),
          onChanged: _handleTextChanged,
        ),
      ),
    );

    final hPad = shortCompact ? 10.0 : (compact ? 14.0 : 20.0);
    final thinkingCompact = buildComposerThinkingControl(
      ctrl,
      info,
      compact: true,
    );
    final mediaCompact = buildComposerMediaControl(ctrl, info, compact: true);
    final sheetBody = bistreColumn([
      if (_restoredDraftBannerVisible)
        FolioFadeSlide(
          beginOffset: const Offset(0, 0.08),
          fade: true,
          duration: BistreMotion.micro,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          child: buildComposerDraftRecoveryBanner(
            context,
            onDiscard: _discardRestoredDraft,
          ),
        ),
      if (ctrl.pendingSteering.isNotEmpty)
        FolioFadeSlide(
          beginOffset: const Offset(0, 0.08),
          fade: true,
          duration: BistreMotion.micro,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          child: buildComposerSteeringBanner(
            context,
            ctrl,
            (id) => unawaited(_pullQueuedToComposer(steeringId: id)),
          ),
        ),
      if (quote != null)
        FolioFadeSlide(
          beginOffset: const Offset(0, 0.08),
          fade: true,
          duration: BistreMotion.micro,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          child: buildComposerQuoteBanner(
            context,
            quote: quote,
            onClear: ctrl.composerDraftController.clearQuote,
            topRounded:
                !_restoredDraftBannerVisible && ctrl.pendingSteering.isEmpty,
          ),
        ),
      if (ctrl.attachments.isNotEmpty)
        FolioFadeSlide(
          beginOffset: const Offset(0, 0.08),
          fade: true,
          duration: BistreMotion.micro,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          child: buildComposerAttachments(context, ctrl),
        ),
      BistreSpacing.steb(
        hPad,
        shortCompact ? 9 : (compact ? 10 : 13),
        hPad,
        shortCompact ? 7 : (compact ? 2 : 6),
      ).pad(
        shortCompact
            ? _buildCompactRow(context, info, composerField)
            : composerField,
      ),
      if (shortCompact)
        _buildCompactTray(context, l10n, info)
      else if (compact)
        bistreColumn([
          BistreSpacing.steb(8, 0, 10, 0).pad(
            bistreRow(
              [
                bistreWrap(
                  [
                    if (ctrl.hasConfiguredProvider &&
                        ctrl.activeProvider != null)
                      ComposerModelPill(controller: ctrl, compact: true),
                    ?mediaCompact,
                  ],
                  spacing: 4,
                  runSpacing: 4,
                  center: true,
                ).exp,
                SizedBox(width: 34, child: _gauge(true).centered),
              ],
              spacing: 4,
              max: true,
            ),
          ),
          BistreSpacing.steb(10, 2, 10, 8).pad(
            FocusTraversalGroup(
              child: ComposerToolbarLayout(
                gap: 0,
                trailingGap: 4,
                rowGap: 4,
                leading: bistreWrap(
                  [
                    ComposerPlusControl(
                      controller: ctrl,
                      compact: true,
                      onTriggerSlash: _openSlashMenu,
                      onTriggerMention: _openMentionMenu,
                    ),
                    ComposerToolsControl(controller: ctrl, compact: true),
                    ?thinkingCompact,
                  ],
                  spacing: 2,
                  runSpacing: 4,
                  center: true,
                ),
                gauge: const SizedBox.shrink(),
                trailing: bistreWrap(
                  trailingFor(true),
                  runSpacing: 4,
                  alignment: WrapAlignment.end,
                  center: true,
                ),
              ),
            ),
          ),
        ])
      else
        BistreSpacing.steb(12, 2, 12, 10).pad(
          ComposerToolbar(
            // The model decides which chips show (Model pill, Thinking, Format). Streaming
            // stays out of the key so starting a reply never bounces the toolbar
            // back through form 0 -> 1 -> 2 across the first streaming frames.
            measureKey: (
              scale,
              l10n.activeLocale,
              ctrl.activeProviderModelDisplay,
              ctrl.activeThreadMode == 'plan',
              info?.writesText,
              info?.reasoning,
              info?.hasMediaChoices,
            ),
            gauge: (c) => _gauge(c || scale >= kHeaderStackTextScale),
            leading: leadingFor,
            trailing: trailingFor,
          ),
        ),
    ]);
    final sheet = ComposerPopoverAnchorScope(
      sheetKey: _sheetKey,
      child: ListenableBuilder(
        listenable: widget.focusNode,
        builder: (_, child) => bistreComposerSheet(
          theme,
          key: _sheetKey,
          focused: widget.focusNode.hasFocus,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          child: child!,
        ),
        child: sheetBody,
      ),
    );
    final outerH = compact ? 12.0 : 24.0;
    return BistreSpacing.steb(
          outerH,
          short ? 6 : (scale >= kHeaderStackTextScale ? 8 : 6),
          outerH,
          short ? 8 : 12,
        )
        .pad(
          bistreColumn([
            FolioBannerMotion(
              visible: ctrl.backoffRetryAt != null,
              bottomSpacing: 8,
              duration: BistreMotion.arriving,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              child: ctrl.backoffRetryAt == null
                  ? null
                  : ComposerBackoffNotice(
                      retryAt: ctrl.backoffRetryAt!,
                      attempt: ctrl.sessionOpsController.backoffAttempt,
                      reasonDetail: ctrl.sessionOpsController.retryReasonDetail,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onRetryNow: () => unawaited(ctrl.retryNow()),
                    ),
            ),
            if (ComposerAsides.shows(ctrl))
              BistreSpacing.only(b: 8).pad(ComposerAsides(controller: ctrl)),
            FolioBannerMotion(
              visible: ComposerNotice.shows(ctrl),
              beginOffset: const Offset(0, 0.10),
              bottomSpacing: 8,
              duration: BistreMotion.arriving,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              child: ComposerNotice.shows(ctrl)
                  ? ComposerNotice(controller: ctrl, animate: false)
                  : null,
            ),
            if (ctrl.activeTodos.isNotEmpty)
              BistreSpacing.only(b: 8).pad(
                SharedTodoLedgerBar(
                  todos: ctrl.activeTodos,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                ),
              ),
            if (_triggerPrefix.isNotEmpty)
              BistreSpacing.only(b: 8).pad(_buildTriggerMenu(l10n)),
            sheet,
          ]),
        )
        .constrain(maxWidth: readingWidth)
        .centered;
  }
}
