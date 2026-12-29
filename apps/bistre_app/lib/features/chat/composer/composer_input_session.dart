part of 'folio_composer.dart';

/// Immutable snapshot of the active `/` or `@` composer trigger menu state.
typedef ComposerTriggerState = ({String prefix, String query, int selected});

const ComposerTriggerState kEmptyComposerTrigger = (
  prefix: '',
  query: '',
  selected: 0,
);

/// Owns composer text editing, draft epoch synchronization, IME-safe clearing,
/// `/` and `@` trigger navigation, dictation, steering pull, and submission.
class ComposerInputSession {
  ComposerInputSession({
    required this.controller,
    required this.focusNode,
    required this.isMounted,
  }) : _draftBreakdown = DraftBreakdownDebouncer(controller),
       _syncedInsertEpoch =
           controller.composerDraftController.draftInsert?.epoch ?? 0;

  final FolioController controller;
  final FocusNode focusNode;
  final bool Function() isMounted;

  final TextEditingController textController = TextEditingController();
  final ValueNotifier<bool> hasNonEmptyText = ValueNotifier<bool>(false);
  final ValueNotifier<ComposerTriggerState> triggerState =
      ValueNotifier<ComposerTriggerState>(kEmptyComposerTrigger);
  final ValueNotifier<bool> restoredDraftBannerVisible = ValueNotifier<bool>(
    false,
  );

  final DraftBreakdownDebouncer _draftBreakdown;
  final ImeSubmitGuard _imeGuard = ImeSubmitGuard();
  final EmptyComposerEscapeTracker _escTracker = EmptyComposerEscapeTracker();

  String _lastDraftText = '';
  String? _sentWhileComposing;
  int _syncedDraftEpoch = -1;
  int _syncedInsertEpoch;

  void attach() {
    controller.threadStore.addListener(syncDraftIfEpochChanged);
    syncDraftIfEpochChanged();
    textController.addListener(_onComposerTextChanged);
  }

  void dispose() {
    _draftBreakdown.dispose();
    _imeGuard.reset();
    _sentWhileComposing = null;
    _lastDraftText = '';
    controller.threadStore.removeListener(syncDraftIfEpochChanged);
    textController.removeListener(_onComposerTextChanged);
    unawaited(controller.flushPendingDraft());
    textController.dispose();
    hasNonEmptyText.dispose();
    triggerState.dispose();
    restoredDraftBannerVisible.dispose();
  }

  void _syncHasNonEmptyText(String text) {
    final nonEmpty = text.trim().isNotEmpty;
    if (hasNonEmptyText.value != nonEmpty) hasNonEmptyText.value = nonEmpty;
  }

  void _setTrigger(String prefix, String query, int selected) {
    if (isMounted()) {
      triggerState.value = (prefix: prefix, query: query, selected: selected);
    }
  }

  void setTriggerSelectedIndex(int index) {
    final cur = triggerState.value;
    if (cur.selected != index) _setTrigger(cur.prefix, cur.query, index);
  }

  void clearTriggerMenu() {
    if (triggerState.value.prefix.isNotEmpty ||
        triggerState.value.query.isNotEmpty) {
      _setTrigger('', '', 0);
    }
  }

  void _onComposerTextChanged() {
    _escTracker.reset();
    final val = textController.value;
    final composing = isImeComposing(val);
    _imeGuard.observeComposing(composing);
    if (_imeGuard.consumeStaleClearedText(val.text)) {
      textController.value = TextEditingValue.empty;
      _lastDraftText = '';
      _syncHasNonEmptyText('');
      return;
    }
    if (!composing) {
      if (_sentWhileComposing case final sent?) {
        _sentWhileComposing = null;
        clearSentText(sent);
        return;
      }
      syncDraftIfEpochChanged();
    }
    final text = textController.text;
    _syncHasNonEmptyText(text);
    if (text.isEmpty && isMounted()) restoredDraftBannerVisible.value = false;
    if (text == _lastDraftText) return;
    _lastDraftText = text;
    controller.composerDraftController.scheduleDraftSave(text);
    _draftBreakdown.schedule(text, isMounted: isMounted);
  }

  void handleTextChanged(String text) {
    final (nextTrigger, nextQuery) = parseComposerTrigger(text);
    final cur = triggerState.value;
    if (nextTrigger == '@' && cur.prefix != '@') {
      unawaited(controller.threadWorkspaceController.loadWorkspaceEntries());
    } else if (nextTrigger == '/' && cur.prefix != '/') {
      unawaited(controller.memoryCronController.refreshDiscoveredSkills());
    }
    if (nextTrigger != cur.prefix || nextQuery != cur.query) {
      _setTrigger(nextTrigger, nextQuery, 0);
    }
  }

  void insertTrigger(String prefix) {
    if (!isMounted()) return;
    final cur = textController.text;
    if (prefix == '/') {
      if (cur.trim().isEmpty) {
        textController.setTextCollapsed('/');
        handleTextChanged('/');
      } else if (cur.startsWith('/')) {
        handleTextChanged(cur);
      } else {
        unawaited(controller.memoryCronController.refreshDiscoveredSkills());
        triggerState.value = (prefix: '/', query: '', selected: 0);
      }
      focusNode.requestFocus();
      return;
    }
    final needsSpace =
        cur.isNotEmpty && !cur.endsWith(' ') && !cur.endsWith('\n');
    final next = needsSpace ? '$cur $prefix' : '$cur$prefix';
    textController.setTextCollapsed(next);
    handleTextChanged(next);
    focusNode.requestFocus();
  }

  void applyTriggerOption(String token, BistreLocalizationController l10n) {
    clearTriggerMenu();
    if (token == '@mount') {
      textController.setTextCollapsed(
        replaceComposerMentionToken(textController.text, ''),
      );
      unawaited(chooseChatFolder(controller, token));
      return;
    }
    if (token.startsWith('/')) {
      runComposerSlashCommand(
        token: token,
        ctrl: controller,
        textController: textController,
        focusNode: focusNode,
        l10n: l10n,
        isMounted: isMounted,
      );
      return;
    }
    final next = replaceComposerMentionToken(textController.text, token);
    textController.setTextCollapsed(next);
    handleTextChanged(next);
    focusNode.requestFocus();
  }

  void syncDraftIfEpochChanged() {
    if (isImeComposing(textController.value)) return;
    final insert = controller.composerDraftController.draftInsert;
    if (insert != null && insert.epoch != _syncedInsertEpoch) {
      _syncedInsertEpoch = insert.epoch;
      appendDraft(insert.text, '\n\n', focus: true);
    }
    final epoch = controller.draftEpoch;
    if (epoch == _syncedDraftEpoch) return;
    _syncedDraftEpoch = epoch;
    _syncedInsertEpoch = insert?.epoch ?? 0;
    final restored = _lastDraftText = controller.restoredDraft;
    restoredDraftBannerVisible.value = restored.trim().isNotEmpty;
    _syncHasNonEmptyText(restored);
    if (textController.text != restored) {
      textController.setTextCollapsed(restored);
    }
  }

  void discardRestoredDraft() {
    clearTriggerMenu();
    _sentWhileComposing = null;
    _lastDraftText = '';
    textController.value = TextEditingValue.empty;
    _syncHasNonEmptyText('');
    controller.composerDraftController.scheduleDraftSave('');
    if (isMounted()) restoredDraftBannerVisible.value = false;
    focusNode.requestFocus();
  }

  void clearSentText(String sent, {bool armStaleGuard = false}) {
    clearTriggerMenu();
    if (isMounted()) restoredDraftBannerVisible.value = false;
    final value = textController.value;
    if (!armStaleGuard && isImeComposing(value)) {
      _sentWhileComposing = sent;
      return;
    }
    if (armStaleGuard) _imeGuard.armStaleClear(sent);
    final current = value.text;
    if (current == sent) {
      textController.value = TextEditingValue.empty;
    } else if (current.startsWith(sent)) {
      textController.setTextCollapsed(
        current.substring(sent.length).trimLeft(),
      );
    }
  }

  void appendDraft(String? text, String sep, {bool focus = false}) {
    if (text == null || !isMounted() || isImeComposing(textController.value)) {
      return;
    }
    final cur = textController.text.trimRight();
    final next = cur.isEmpty ? text : '$cur$sep$text';
    textController.setTextCollapsed(next);
    handleTextChanged(next);
    if (focus) focusNode.requestFocus();
  }

  Future<void> dictate() async {
    final targetThreadId = controller.activeThread?.id;
    final targetEpoch = controller.draftEpoch;
    final text = await controller.voiceController.dictateVoiceOnce();
    if (text == null ||
        !canApplyAsyncComposerInsert(
          controller,
          textController,
          isMounted,
          targetThreadId,
          targetEpoch,
          requireEmpty: false,
        )) {
      return;
    }
    appendDraft(text, ' ');
  }

  Future<void> pullQueuedToComposer({String? steeringId}) async {
    final msg = await controller.sessionOpsController
        .pullSteeringMessageToComposer(steeringId: steeringId);
    if (msg == null || !isMounted()) return;
    if (msg.attachments.isNotEmpty) {
      controller.restoreSteeringAttachments(msg.attachments);
    }
    if (msg.content.isNotEmpty) {
      appendDraft(msg.content, '\n\n', focus: true);
    } else if (msg.attachments.isNotEmpty) {
      focusNode.requestFocus();
    }
  }

  ({List<ComposerTriggerItem> items, int totalCount}) buildTriggerResult(
    BistreLocalizationController l10n,
  ) {
    final cur = triggerState.value;
    return buildComposerTriggerResult(cur.prefix, cur.query, l10n, controller);
  }

  bool _applyHighlightedTrigger(BistreLocalizationController l10n) {
    final items = buildTriggerResult(l10n).items;
    if (items.isEmpty) return false;
    final idx = triggerState.value.selected.clamp(0, items.length - 1);
    applyTriggerOption(items[idx].token, l10n);
    return true;
  }

  Future<void> submit(
    BistreLocalizationController l10n, {
    bool fromSendButton = false,
    String? steeringLane,
  }) async {
    final lane =
        steeringLane ??
        (fromSendButton && controller.isStreaming ? 'follow_up' : 'steer');
    final flushed = fromSendButton && flushImeComposition(textController);
    if (triggerState.value.prefix.isNotEmpty && !fromSendButton) {
      if (isImeComposing(textController.value) ||
          _imeGuard.recentlyEndedComposing()) {
        return;
      }
      if (_applyHighlightedTrigger(l10n)) return;
    }
    final text = textController.text;
    if (await runComposerArgumentCommand(
      text: text,
      ctrl: controller,
      textController: textController,
      l10n: l10n,
      clearSentText: (s) => clearSentText(s, armStaleGuard: flushed),
      isMounted: isMounted,
    )) {
      return;
    }
    if (await controller.submitPassage(text, lane: lane) && isMounted()) {
      BistreHaptics.confirm();
      clearSentText(text, armStaleGuard: flushed);
    }
  }

  KeyEventResult handleKeyEvent(
    KeyEvent event,
    BistreLocalizationController l10n,
  ) {
    if ((event is! KeyDownEvent && event is! KeyRepeatEvent) ||
        isImeComposing(textController.value)) {
      return KeyEventResult.ignored;
    }
    final isDown = event is KeyDownEvent;
    final cur = triggerState.value;
    final empty = cur.prefix.isEmpty && textController.text.isEmpty;
    if (isDown && _escTracker.onKeyDown(event.logicalKey, empty, controller)) {
      return KeyEventResult.handled;
    }
    if (cur.prefix.isEmpty) {
      return _handleIdleKeyDown(event, isDown, l10n);
    }
    final items = buildTriggerResult(l10n).items;
    if (items.isEmpty) return KeyEventResult.ignored;
    if (isDown && event.logicalKey == LogicalKeyboardKey.escape) {
      clearTriggerMenu();
      return KeyEventResult.handled;
    }
    final stepped = BistreListboxStep.nextIndex(
      event,
      currentIndex: cur.selected,
      itemCount: items.length,
      allowHomeEnd: true,
      allowRepeat: true,
      composingValue: textController.value,
    );
    if (stepped != null) {
      setTriggerSelectedIndex(stepped);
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

  KeyEventResult _handleIdleKeyDown(
    KeyEvent event,
    bool isDown,
    BistreLocalizationController l10n,
  ) {
    if (!isDown) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isMetaPressed || keys.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter &&
        keys.isAltPressed &&
        controller.isStreaming) {
      if (!_imeGuard.recentlyEndedComposing()) {
        unawaited(submit(l10n, steeringLane: 'follow_up'));
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
        controller.pendingSteering.isNotEmpty &&
        (keys.isAltPressed || textController.text.isEmpty)) {
      unawaited(pullQueuedToComposer());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}
