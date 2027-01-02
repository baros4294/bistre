part of 'folio_composer.dart';

/// Immutable snapshot of the active `/` or `@` composer trigger query and UTF-16 span.
typedef ComposerTriggerState = ({
  String prefix,
  String query,
  int replaceStart,
  int replaceEnd,
});

const kEmptyComposerTrigger = (
  prefix: '',
  query: '',
  replaceStart: 0,
  replaceEnd: 0,
);

typedef _TriggerCacheKey = ({
  String prefix,
  String query,
  String locale,
  BistreLocaleCatalog l10nCatalog,
  int catalogEpoch,
  int threadStoreEpoch,
  int prefsEpoch,
});

typedef _TriggerResult = ({List<ComposerTriggerItem> items, int totalCount});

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
  final triggerState = ValueNotifier<ComposerTriggerState>(
    kEmptyComposerTrigger,
  );
  final triggerSelectedIndex = ValueNotifier<int>(0);
  final restoredDraftBannerVisible = ValueNotifier(false);

  final DraftBreakdownDebouncer _draftBreakdown;
  final ImeSubmitGuard _imeGuard = ImeSubmitGuard();
  final EmptyComposerEscapeTracker _escTracker = EmptyComposerEscapeTracker();

  late final ComposerDictationSpan _dictationSpan = ComposerDictationSpan(
    controller: controller,
    textController: textController,
    isMounted: isMounted,
    onFallbackAppend: (clean) => appendDraft(clean, ' '),
    onTextChanged: handleTextChanged,
  );

  String _lastDraftText = '';
  String? _lastTriggerText;
  int? _lastTriggerCaret;
  String? _sentWhileComposing;
  int _syncedDraftEpoch = -1;
  int _syncedInsertEpoch;
  int _catalogEpoch = 0;
  int _threadStoreEpoch = 0;
  int _prefsEpoch = 0;
  _TriggerCacheKey? _cachedTriggerKey;
  _TriggerResult? _cachedTriggerResult;

  void _bumpCatalogEpoch() => _catalogEpoch++;
  void _bumpPrefsEpoch() => _prefsEpoch++;
  void _onThreadStoreChanged() {
    _threadStoreEpoch++;
    syncDraftIfEpochChanged();
  }

  void attach() {
    controller.catalog.addListener(_bumpCatalogEpoch);
    controller.threadStore.addListener(_onThreadStoreChanged);
    controller.prefs.addListener(_bumpPrefsEpoch);
    syncDraftIfEpochChanged();
    textController.addListener(_onComposerTextChanged);
  }

  void dispose() {
    _draftBreakdown.dispose();
    _imeGuard.reset();
    controller.catalog.removeListener(_bumpCatalogEpoch);
    controller.threadStore.removeListener(_onThreadStoreChanged);
    controller.prefs.removeListener(_bumpPrefsEpoch);
    textController.removeListener(_onComposerTextChanged);
    unawaited(controller.flushPendingDraft());
    textController.dispose();
    hasNonEmptyText.dispose();
    triggerState.dispose();
    triggerSelectedIndex.dispose();
    restoredDraftBannerVisible.dispose();
  }

  void _setTrigger(
    String prefix,
    String query, {
    int replaceStart = 0,
    int replaceEnd = 0,
  }) {
    if (!isMounted()) return;
    triggerState.value = (
      prefix: prefix,
      query: query,
      replaceStart: replaceStart,
      replaceEnd: replaceEnd,
    );
    triggerSelectedIndex.value = 0;
  }

  void setTriggerSelectedIndex(int index) {
    if (!isMounted()) return;
    triggerSelectedIndex.value = index;
  }

  void clearTriggerMenu() => _setTrigger('', '');

  int? _caretOffset(TextEditingValue val) =>
      val.selection.isValid ? val.selection.extentOffset : null;

  void _syncTriggerFromValue(TextEditingValue val, {bool force = false}) {
    final text = val.text;
    final caret = _caretOffset(val);
    if (!force && text == _lastTriggerText && caret == _lastTriggerCaret) {
      return;
    }
    _lastTriggerText = text;
    _lastTriggerCaret = caret;
    final route = parseComposerTrigger(text, cursorUtf16: caret);
    final cur = triggerState.value;
    if (route.prefix == '@' && cur.prefix != '@') {
      unawaited(controller.threadWorkspaceController.loadWorkspaceEntries());
    } else if (route.prefix == '/' && cur.prefix != '/') {
      unawaited(controller.memoryCronController.refreshDiscoveredSkills());
      if (controller.settingsController.settingsProjection.sections.isEmpty) {
        unawaited(controller.settingsController.refreshSettingsProjection());
      }
    }
    if (route.prefix != cur.prefix ||
        route.query != cur.query ||
        route.replaceStart != cur.replaceStart ||
        route.replaceEnd != cur.replaceEnd) {
      _setTrigger(
        route.prefix,
        route.query,
        replaceStart: route.replaceStart,
        replaceEnd: route.replaceEnd,
      );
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
      hasNonEmptyText.value = false;
      _syncTriggerFromValue(TextEditingValue.empty);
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
    final currentVal = textController.value;
    final text = currentVal.text;
    hasNonEmptyText.value = text.trim().isNotEmpty;
    if (text.isEmpty && isMounted()) restoredDraftBannerVisible.value = false;
    if (_dictationSpan.isApplying) return;
    if (_dictationSpan.hasSpan) _dictationSpan.clear();
    _syncTriggerFromValue(currentVal);
    if (text == _lastDraftText) return;
    _lastDraftText = text;
    controller.composerDraftController.scheduleDraftSave(text);
    _draftBreakdown.schedule(text, isMounted: isMounted);
  }

  void handleTextChanged(String text) {
    final val = textController.value;
    if (val.text == text) {
      _syncTriggerFromValue(val);
    } else {
      _syncTriggerFromValue(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        ),
      );
    }
  }

  void _setTextAtCaret(String next, int caretOffset, {bool focus = true}) {
    final safeOffset = caretOffset.clamp(0, next.length);
    textController.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: safeOffset),
    );
    _syncTriggerFromValue(textController.value);
    if (focus) focusNode.requestFocus();
  }

  void _setSessionText(String next, {bool focus = true}) {
    textController.setTextCollapsed(next);
    _syncTriggerFromValue(textController.value);
    if (focus) focusNode.requestFocus();
  }

  void insertTrigger(String prefix) {
    if (!isMounted()) return;
    final cur = textController.text;
    if (prefix != '/') {
      final sep = cur.isNotEmpty && !cur.endsWith(' ') && !cur.endsWith('\n')
          ? ' '
          : '';
      return _setSessionText('$cur$sep$prefix');
    }
    if (cur.trim().isEmpty) {
      _setSessionText('/', focus: false);
    } else if (cur.startsWith('/')) {
      _syncTriggerFromValue(textController.value, force: true);
    } else {
      unawaited(controller.memoryCronController.refreshDiscoveredSkills());
      _setTrigger('/', '');
    }
    focusNode.requestFocus();
  }

  void applyTriggerOption(
    String token,
    BistreLocalizationController l10n, {
    int? cursorOffset,
  }) {
    final active = triggerState.value;
    final route = active.prefix == '@'
        ? ActionTriggerRoute(
            trigger: ActionTriggerKind.mention,
            prefix: active.prefix,
            query: active.query,
            replaceStart: active.replaceStart,
            replaceEnd: active.replaceEnd,
          )
        : null;
    clearTriggerMenu();
    if (token == '@mount') {
      final replaced = replaceComposerMentionToken(
        textController.text,
        '',
        cursorUtf16: _caretOffset(textController.value),
        route: route,
      );
      _setTextAtCaret(replaced.text, replaced.cursorOffset, focus: false);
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
      final replaced = replaceComposerMentionToken(
        textController.text,
        token,
        cursorUtf16: _caretOffset(textController.value),
        route: route,
        cursorOffsetInReplacement: cursorOffset,
      );
      _setTextAtCaret(replaced.text, replaced.cursorOffset);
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
    _dictationSpan.clear();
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
    _dictationSpan.clear();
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
    _dictationSpan.clear();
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
    _setSessionText(cur.isEmpty ? text : '$cur$sep$text', focus: focus);
  }

  Future<void> dictate() => _dictationSpan.dictate();

  Future<void> pullQueuedToComposer({String? steeringId}) async {
    final msg = await controller.sessionOpsController
        .pullSteeringMessageToComposer(steeringId: steeringId);
    if (msg == null || !isMounted()) return;
    final hasAtt = msg.attachments.isNotEmpty;
    if (hasAtt)
      controller.composerDraftController.restoreSteeringAttachments(
        msg.attachments,
      );
    if (msg.content.isNotEmpty) {
      appendDraft(msg.content, '\n\n', focus: true);
    } else if (hasAtt) {
      focusNode.requestFocus();
    }
  }

  _TriggerResult buildTriggerResult(BistreLocalizationController l10n) {
    final cur = triggerState.value;
    if (cur.prefix.isEmpty) {
      return const (items: <ComposerTriggerItem>[], totalCount: 0);
    }
    final key = (
      prefix: cur.prefix,
      query: cur.query,
      locale: l10n.activeLocale,
      l10nCatalog: l10n.currentCatalog,
      catalogEpoch: _catalogEpoch,
      threadStoreEpoch: _threadStoreEpoch,
      prefsEpoch: _prefsEpoch,
    );
    final cached = _cachedTriggerResult;
    if (cached != null && _cachedTriggerKey == key) return cached;
    final fresh = buildComposerTriggerResult(
      cur.prefix,
      cur.query,
      l10n,
      controller,
    );
    _cachedTriggerKey = key;
    _cachedTriggerResult = fresh;
    return fresh;
  }

  bool _applyHighlightedTrigger(
    BistreLocalizationController l10n, {
    List<ComposerTriggerItem>? items,
  }) {
    final resolved = items ?? buildTriggerResult(l10n).items;
    if (resolved.isEmpty) return false;
    final idx = triggerSelectedIndex.value.clamp(0, resolved.length - 1);
    final selected = resolved[idx];
    applyTriggerOption(
      selected.token,
      l10n,
      cursorOffset: selected.cursorOffset,
    );
    return true;
  }

  Future<void> submit(
    BistreLocalizationController l10n, {
    bool fromSendButton = false,
    String? steeringLane,
  }) async {
    if (controller.composerDraftController.isSubmitting) return;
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
    final handled =
        text.trimLeft().startsWith('/') &&
        await runComposerArgumentCommand(
          text: text,
          ctrl: controller,
          textController: textController,
          l10n: l10n,
          clearSentText: (s) => clearSentText(s, armStaleGuard: flushed),
          isMounted: isMounted,
        );
    if (!handled &&
        await controller.composerDraftController.submitPassage(
          text,
          lane: lane,
        ) &&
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
      currentIndex: triggerSelectedIndex.value,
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
        _applyHighlightedTrigger(l10n, items: items);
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
