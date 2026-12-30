part of 'folio_composer.dart';

/// Immutable snapshot of the active `/` or `@` composer trigger menu state.
typedef ComposerTriggerState = ({String prefix, String query, int selected});

const kEmptyComposerTrigger = (prefix: '', query: '', selected: 0);

/// Text controller that renders an active unfinalized dictation partial span
/// with subtle soot-and-sepia composing styling without touching OS IME ranges.
class ComposerTextEditingController extends TextEditingController {
  TextRange _dictationPartialRange = TextRange.empty;

  /// Character range of the currently live unfinalized dictation partial span.
  TextRange get dictationPartialRange => _dictationPartialRange;

  void setDictationPartialRange(TextRange range) {
    if (_dictationPartialRange == range) return;
    _dictationPartialRange = range;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final range = _dictationPartialRange;
    final raw = text;
    if (!range.isValid ||
        range.isCollapsed ||
        isImeComposing(value) ||
        range.start < 0 ||
        range.end > raw.length) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    final theme = BistreTheme.of(context);
    final partialStyle = (style ?? const TextStyle()).copyWith(
      color: theme.reducedEffects ? theme.inkSecondary : theme.inkMuted,
      fontStyle: FontStyle.italic,
      decoration: TextDecoration.underline,
      decorationStyle: TextDecorationStyle.dotted,
      decorationColor: theme.reducedEffects
          ? theme.borderControl
          : theme.accentBrass.withValues(alpha: theme.isDark ? 0.65 : 0.55),
    );
    return TextSpan(
      style: style,
      children: <InlineSpan>[
        if (range.start > 0) TextSpan(text: raw.substring(0, range.start)),
        TextSpan(
          text: raw.substring(range.start, range.end),
          style: partialStyle,
        ),
        if (range.end < raw.length) TextSpan(text: raw.substring(range.end)),
      ],
    );
  }
}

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

  final textController = ComposerTextEditingController();
  final hasNonEmptyText = ValueNotifier(false);
  final triggerState = ValueNotifier(kEmptyComposerTrigger);
  final restoredDraftBannerVisible = ValueNotifier(false);

  final DraftBreakdownDebouncer _draftBreakdown;
  final ImeSubmitGuard _imeGuard = ImeSubmitGuard();
  final EmptyComposerEscapeTracker _escTracker = EmptyComposerEscapeTracker();

  String _lastDraftText = '';
  String? _sentWhileComposing;
  int _syncedDraftEpoch = -1;
  int _syncedInsertEpoch;
  int _dictationSessionId = 0;
  int _dictationSpanStart = -1;
  int _dictationSpanLength = 0;
  String _dictationLeadingSep = '';
  String _dictationTrailingSep = '';
  bool _applyingDictationUpdate = false;

  void attach() {
    controller.threadStore.addListener(syncDraftIfEpochChanged);
    syncDraftIfEpochChanged();
    textController.addListener(_onComposerTextChanged);
  }

  void dispose() {
    _draftBreakdown.dispose();
    _imeGuard.reset();
    controller.threadStore.removeListener(syncDraftIfEpochChanged);
    textController.removeListener(_onComposerTextChanged);
    unawaited(controller.flushPendingDraft());
    textController.dispose();
    hasNonEmptyText.dispose();
    triggerState.dispose();
    restoredDraftBannerVisible.dispose();
  }

  void _setTrigger(String prefix, String query, int selected) {
    if (!isMounted()) return;
    triggerState.value = (prefix: prefix, query: query, selected: selected);
  }

  void setTriggerSelectedIndex(int index) =>
      _setTrigger(triggerState.value.prefix, triggerState.value.query, index);

  void clearTriggerMenu() => _setTrigger('', '', 0);

  void _onComposerTextChanged() {
    _escTracker.reset();
    final val = textController.value;
    final composing = isImeComposing(val);
    _imeGuard.observeComposing(composing);
    if (_imeGuard.consumeStaleClearedText(val.text)) {
      textController.value = TextEditingValue.empty;
      _lastDraftText = '';
      hasNonEmptyText.value = false;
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
    hasNonEmptyText.value = text.trim().isNotEmpty;
    if (text.isEmpty && isMounted()) restoredDraftBannerVisible.value = false;
    if (_applyingDictationUpdate) return;
    if (_hasDictationPartialSpan) _clearDictationPartialTracking();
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

  void _setAndNotify(String next, {bool focus = true}) {
    textController.setTextCollapsed(next);
    handleTextChanged(next);
    if (focus) focusNode.requestFocus();
  }

  void insertTrigger(String prefix) {
    if (!isMounted()) return;
    final cur = textController.text;
    if (prefix != '/') {
      final sep = cur.isNotEmpty && !cur.endsWith(' ') && !cur.endsWith('\n')
          ? ' '
          : '';
      return _setAndNotify('$cur$sep$prefix');
    }
    if (cur.trim().isEmpty) {
      _setAndNotify('/', focus: false);
    } else if (cur.startsWith('/')) {
      handleTextChanged(cur);
    } else {
      unawaited(controller.memoryCronController.refreshDiscoveredSkills());
      triggerState.value = (prefix: '/', query: '', selected: 0);
    }
    focusNode.requestFocus();
  }

  void applyTriggerOption(String token, BistreLocalizationController l10n) {
    clearTriggerMenu();
    if (token == '@mount') {
      textController.setTextCollapsed(
        replaceComposerMentionToken(textController.text, ''),
      );
      unawaited(chooseChatFolder(controller, token));
    } else if (token.startsWith('/')) {
      runComposerSlashCommand(
        token: token,
        ctrl: controller,
        textController: textController,
        focusNode: focusNode,
        l10n: l10n,
        isMounted: isMounted,
      );
    } else {
      _setAndNotify(replaceComposerMentionToken(textController.text, token));
    }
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
    _clearDictationPartialTracking();
    final restored = _lastDraftText = controller.restoredDraft;
    restoredDraftBannerVisible.value = hasNonEmptyText.value = restored
        .trim()
        .isNotEmpty;
    if (textController.text != restored) {
      textController.setTextCollapsed(restored);
    }
  }

  void discardRestoredDraft() {
    clearTriggerMenu();
    _clearDictationPartialTracking();
    _sentWhileComposing = null;
    _lastDraftText = '';
    textController.value = TextEditingValue.empty;
    hasNonEmptyText.value = false;
    controller.composerDraftController.scheduleDraftSave('');
    if (isMounted()) restoredDraftBannerVisible.value = false;
    focusNode.requestFocus();
  }

  void clearSentText(String sent, {bool armStaleGuard = false}) {
    clearTriggerMenu();
    _clearDictationPartialTracking();
    if (isMounted()) restoredDraftBannerVisible.value = false;
    final value = textController.value;
    if (!armStaleGuard && isImeComposing(value)) {
      _sentWhileComposing = sent;
      return;
    }
    if (armStaleGuard) _imeGuard.armStaleClear(sent);
    final cur = value.text;
    if (cur == sent) {
      textController.value = TextEditingValue.empty;
    } else if (cur.startsWith(sent)) {
      textController.setTextCollapsed(cur.substring(sent.length).trimLeft());
    }
  }

  void appendDraft(String? text, String sep, {bool focus = false}) {
    if (text == null || !isMounted() || isImeComposing(textController.value)) {
      return;
    }
    final cur = textController.text.trimRight();
    _setAndNotify(cur.isEmpty ? text : '$cur$sep$text', focus: focus);
  }

  bool get _hasDictationPartialSpan => _dictationSpanStart >= 0;

  void _clearDictationPartialTracking() {
    _dictationSpanStart = -1;
    _dictationSpanLength = 0;
    _dictationLeadingSep = '';
    _dictationTrailingSep = '';
    textController.setDictationPartialRange(TextRange.empty);
  }

  static bool _isBoundarySpace(String s, int index) {
    final code = s.codeUnitAt(index);
    return code == 0x20 || code == 0x0A || code == 0x0D || code == 0x09;
  }

  void _applyDictationPartial(String rawPartial) {
    final partial = rawPartial.trim();
    if (partial.isEmpty ||
        !isMounted() ||
        isImeComposing(textController.value)) {
      return;
    }
    final cur = textController.text;
    var start = _dictationSpanStart;
    var end = start + _dictationSpanLength;
    if (start < 0 || end > cur.length) {
      final sel = textController.selection;
      start = sel.isValid ? sel.end.clamp(0, cur.length) : cur.length;
      end = start;
      _dictationLeadingSep = start > 0 && !_isBoundarySpace(cur, start - 1)
          ? ' '
          : '';
      _dictationTrailingSep = end < cur.length && !_isBoundarySpace(cur, end)
          ? ' '
          : '';
    }
    final inserted = '$_dictationLeadingSep$partial$_dictationTrailingSep';
    final next = cur.replaceRange(start, end, inserted);
    final wordStart = start + _dictationLeadingSep.length;
    final wordEnd = wordStart + partial.length;
    _dictationSpanStart = start;
    _dictationSpanLength = inserted.length;
    _applyingDictationUpdate = true;
    try {
      textController
        ..setDictationPartialRange(TextRange(start: wordStart, end: wordEnd))
        ..value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: wordEnd),
        );
    } finally {
      _applyingDictationUpdate = false;
    }
  }

  void _commitDictationText(String rawText) {
    final clean = rawText.trim();
    if (clean.isEmpty || !isMounted() || isImeComposing(textController.value)) {
      _revertDictationPartial();
      return;
    }
    if (!_hasDictationPartialSpan) {
      appendDraft(clean, ' ');
      return;
    }
    final cur = textController.text;
    final start = _dictationSpanStart;
    final end = start + _dictationSpanLength;
    final leading = _dictationLeadingSep;
    final trailing = _dictationTrailingSep;
    _dictationSpanStart = -1;
    _dictationSpanLength = 0;
    _dictationLeadingSep = '';
    _dictationTrailingSep = '';
    if (start < 0 || end > cur.length) {
      textController.setDictationPartialRange(TextRange.empty);
      appendDraft(clean, ' ');
      return;
    }
    final inserted = '$leading$clean$trailing';
    final next = cur.replaceRange(start, end, inserted);
    final caret = start + leading.length + clean.length;
    textController
      ..setDictationPartialRange(TextRange.empty)
      ..value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: caret),
      );
    handleTextChanged(next);
  }

  void _revertDictationPartial() {
    if (!_hasDictationPartialSpan) return;
    final cur = textController.text;
    final start = _dictationSpanStart;
    final end = start + _dictationSpanLength;
    _dictationSpanStart = -1;
    _dictationSpanLength = 0;
    _dictationLeadingSep = '';
    _dictationTrailingSep = '';
    if (!isMounted() || start < 0 || end > cur.length) {
      textController.setDictationPartialRange(TextRange.empty);
      return;
    }
    final restored = cur.replaceRange(start, end, '');
    _applyingDictationUpdate = true;
    try {
      textController
        ..setDictationPartialRange(TextRange.empty)
        ..value = TextEditingValue(
          text: restored,
          selection: TextSelection.collapsed(offset: start),
        );
    } finally {
      _applyingDictationUpdate = false;
    }
    hasNonEmptyText.value = restored.trim().isNotEmpty;
    handleTextChanged(restored);
  }

  Future<void> dictate() async {
    if (controller.voiceController.dictatingActive) {
      await controller.voiceController.stopDictation();
      return;
    }
    final threadId = controller.activeThread?.id;
    final epoch = controller.draftEpoch;
    final sessionId = ++_dictationSessionId;
    var insertedAny = false;
    bool canApply() =>
        sessionId == _dictationSessionId &&
        canApplyAsyncComposerInsert(
          controller,
          textController,
          isMounted,
          threadId,
          epoch,
          requireEmpty: false,
        );
    final text = await controller.voiceController.dictateVoiceOnce(
      onPartial: (partial) {
        if (!canApply()) return;
        _applyDictationPartial(partial);
      },
      onCommitChunk: (delta) {
        if (!canApply()) {
          if (sessionId == _dictationSessionId) _revertDictationPartial();
          return;
        }
        insertedAny = true;
        _commitDictationText(delta);
      },
      onCancel: () {
        if (sessionId == _dictationSessionId) _revertDictationPartial();
      },
    );
    if (!insertedAny && text != null && canApply()) {
      insertedAny = true;
      _commitDictationText(text);
    }
    if (!insertedAny && sessionId == _dictationSessionId) {
      _revertDictationPartial();
    }
  }

  Future<void> pullQueuedToComposer({String? steeringId}) async {
    final msg = await controller.sessionOpsController
        .pullSteeringMessageToComposer(steeringId: steeringId);
    if (msg == null || !isMounted()) return;
    final hasAtt = msg.attachments.isNotEmpty;
    if (hasAtt) controller.restoreSteeringAttachments(msg.attachments);
    if (msg.content.isNotEmpty) {
      appendDraft(msg.content, '\n\n', focus: true);
    } else if (hasAtt) {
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
          _imeGuard.recentlyEndedComposing() ||
          _applyHighlightedTrigger(l10n)) {
        return;
      }
    }
    final text = textController.text;
    final handled = await runComposerArgumentCommand(
      text: text,
      ctrl: controller,
      textController: textController,
      l10n: l10n,
      clearSentText: (s) => clearSentText(s, armStaleGuard: flushed),
      isMounted: isMounted,
    );
    if (!handled &&
        await controller.submitPassage(text, lane: lane) &&
        isMounted()) {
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
    final key = event.logicalKey;
    final cur = triggerState.value;
    final empty = cur.prefix.isEmpty && textController.text.isEmpty;
    if (isDown && _escTracker.onKeyDown(key, empty, controller)) {
      return KeyEventResult.handled;
    }
    if (cur.prefix.isEmpty) {
      return isDown ? _handleIdleKeyDown(key, l10n) : KeyEventResult.ignored;
    }
    final items = buildTriggerResult(l10n).items;
    if (items.isEmpty) return KeyEventResult.ignored;
    if (isDown && key == LogicalKeyboardKey.escape) {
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
        (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.enter)) {
      if (key != LogicalKeyboardKey.enter ||
          !_imeGuard.recentlyEndedComposing()) {
        _applyHighlightedTrigger(l10n);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleIdleKeyDown(
    LogicalKeyboardKey key,
    BistreLocalizationController l10n,
  ) {
    final k = HardwareKeyboard.instance;
    if (k.isControlPressed || k.isMetaPressed || k.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.enter &&
        k.isAltPressed &&
        controller.isStreaming) {
      if (!_imeGuard.recentlyEndedComposing()) {
        unawaited(submit(l10n, steeringLane: 'follow_up'));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp &&
        controller.pendingSteering.isNotEmpty &&
        (k.isAltPressed || textController.text.isEmpty)) {
      unawaited(pullQueuedToComposer());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}
