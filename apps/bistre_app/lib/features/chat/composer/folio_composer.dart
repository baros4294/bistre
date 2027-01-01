import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart'
    show ActionTriggerKind, ActionTriggerRoute;
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_haptics.dart';
import '../../../design/controls/bistre_keyboard_listbox.dart'
    show BistreListboxStep;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/folio_controller.dart';
import '../overlays/turn_rewind_overlay.dart' show EmptyComposerEscapeTracker;
import 'composer_add_control.dart';
import 'composer_asides.dart';
import 'composer_attachments_tray.dart';
import 'composer_model_pill.dart';
import 'composer_notice.dart';
import 'composer_phone_controls.dart';
import 'composer_slash_commands.dart' show canApplyAsyncComposerInsert;
import 'composer_toolbar_layout.dart' show ComposerToolbarLayout;
import 'composer_trigger_menu.dart';
import 'folio_composer_parts.dart';
import 'shared_todo_ledger_bar.dart';
import 'thinking_control.dart' show isExplicitThinkingValue;

part 'composer_compact_bar.dart';
part 'composer_dictation_span.dart';
part 'composer_input_session.dart';

/// Unified floating composer sheet respecting the user reading width:
/// quoted-reply bar, IME-safe `QuillInput`, inline diagnostic banner,
/// searchable model switcher, and Send/Stop CTA.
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
  final _sheetKey = GlobalKey(debugLabel: 'composer_sheet');
  late final ComposerInputSession _session = ComposerInputSession(
    controller: widget.controller,
    focusNode: widget.focusNode,
    isMounted: () => mounted,
  );
  late final Listenable _triggerStoresListenable = Listenable.merge(
    <Listenable>[
      widget.controller.catalog,
      widget.controller.threadStore,
      widget.controller.prefs,
    ],
  );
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

  @override
  void initState() {
    super.initState();
    _session.attach();
  }

  @override
  void dispose() {
    _session.dispose();
    super.dispose();
  }

  Widget _bannerSlide(Widget child) => FolioFadeSlide(
    beginOffset: const Offset(0, 0.08),
    fade: true,
    duration: BistreMotion.micro,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    child: child,
  );

  Widget _gauge(bool compact) => buildComposerContextGauge(
    widget.controller,
    compact: compact,
    overLimit:
        widget.controller.session.lastDiagnosticKey ==
        'diag.provider.context_overflow',
    draftText: () => _session.textController.text,
  );

  Widget _buildTriggerMenu(BistreLocalizationController l10n) =>
      ValueListenableBuilder<ComposerTriggerState>(
        valueListenable: _session.triggerState,
        builder: (context, trigger, _) {
          if (trigger.prefix.isEmpty) return _bannerMotion(false, null);
          return ListenableBuilder(
            listenable: _triggerStoresListenable,
            builder: (context, _) {
              final result = _session.buildTriggerResult(l10n);
              final items = result.items;
              if (items.isEmpty) return _bannerMotion(false, null);
              final title = l10n.t(
                trigger.prefix == '/'
                    ? L10nKey.composerSlashTitle
                    : L10nKey.composerMentionTitle,
              );
              return _bannerMotion(
                true,
                ValueListenableBuilder<int>(
                  valueListenable: _session.triggerSelectedIndex,
                  builder: (context, selectedIndex, _) => ComposerTriggerMenu(
                    title: title,
                    items: items,
                    totalCount: result.totalCount,
                    query: trigger.query,
                    selectedIndex: selectedIndex.clamp(0, items.length - 1),
                    reduceMotionOverride:
                        widget.controller.reduceMotionOverride,
                    onHoverIndex: _session.setTriggerSelectedIndex,
                    onSelect: (item) => _session.applyTriggerOption(
                      item.token,
                      l10n,
                      cursorOffset: item.cursorOffset,
                    ),
                  ),
                ),
              );
            },
          );
        },
      );

  String _resolvePlaceholder(BistreLocalizationController l10n) =>
      widget.controller.isStreaming
      ? l10n.t(L10nKey.composerSteerPlaceholder)
      : l10n.t(L10nKey.shellComposerMessageBistre);

  Widget _buildInputField(
    BistreThemeData theme,
    BistreLocalizationController l10n, {
    required bool compact,
    required double scale,
  }) {
    final ctrl = widget.controller;
    final placeholder = _resolvePlaceholder(l10n);
    return Focus(
      onKeyEvent: (_, event) => _session.handleKeyEvent(event, l10n),
      child: Actions(
        actions: <Type, Action<Intent>>{
          PasteTextIntent: CallbackAction<PasteTextIntent>(
            onInvoke: (_) => unawaited(
              pasteIntoComposer(
                ctrl,
                l10n,
                _session.textController,
                () => mounted,
                _session.handleTextChanged,
              ),
            ),
          ),
        },
        child: QuillInput(
          key: const Key('composer_input'),
          controller: _session.textController,
          focusNode: widget.focusNode,
          placeholder: placeholder,
          semanticsLabel: placeholder,
          placeholderMaxLines: scale >= 1.5 ? 2 : 1,
          maxLines: compact && scale >= kHeaderStackTextScale
              ? 2
              : (compact ? 5 : 8),
          submitOnEnter: ctrl.sendOnEnter,
          frameless: true,
          showFocusBorder: false,
          scrollEdgeFade: true,
          scrollEdgeFadeColor: theme.bgElevated,
          contentInsertionConfiguration: _contentInsertion,
          onSubmitted: () => unawaited(_session.submit(l10n)),
          onChanged: _session.handleTextChanged,
        ),
      ),
    );
  }

  Widget _buildSheetBody(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineModelCatalogInfo? info, {
    required bool compact,
    required bool shortCompact,
    required double scale,
  }) {
    final ctrl = widget.controller;
    final quote = ctrl.quotedExcerpt;
    final composerField = _buildInputField(
      theme,
      l10n,
      compact: compact || shortCompact,
      scale: scale,
    );
    final hPad = shortCompact ? 12.0 : (compact ? 14.0 : 20.0);
    return bistreColumn([
      ValueListenableBuilder<bool>(
        valueListenable: _session.restoredDraftBannerVisible,
        builder: (context, visible, _) => bistreColumn([
          if (visible)
            _bannerSlide(
              buildComposerDraftRecoveryBanner(
                context,
                onDiscard: _session.discardRestoredDraft,
              ),
            ),
          if (ctrl.pendingSteering.isNotEmpty)
            _bannerSlide(
              buildComposerSteeringBanner(
                context,
                ctrl,
                (id) =>
                    unawaited(_session.pullQueuedToComposer(steeringId: id)),
              ),
            ),
          if (quote != null)
            _bannerSlide(
              buildComposerQuoteBanner(
                context,
                quote: quote,
                onClear: ctrl.composerDraftController.clearQuote,
                topRounded: !visible && ctrl.pendingSteering.isEmpty,
              ),
            ),
        ]),
      ),
      if (ctrl.attachments.isNotEmpty)
        _bannerSlide(ComposerAttachmentsTray(controller: ctrl)),
      if (compact && !shortCompact && scale < 1.5 && !theme.reducedEffects)
        BistreSpacing.steb(10, 10, 10, 4).pad(
          FolioCarvedWell(
            radius: BistreRadius.control,
            fill: folioRecessedFill(theme, host: theme.bgElevated),
            borderColor: folioBorderColor(theme),
            depth: 0.9,
            child: BistreSpacing.xy(12, 8).pad(composerField),
          ),
        )
      else
        BistreSpacing.steb(
          hPad,
          shortCompact ? 6 : (compact ? 12 : 14),
          hPad,
          shortCompact ? 2 : (compact ? 6 : 8),
        ).pad(composerField),
      _buildActionBar(
        l10n,
        info,
        compact: compact,
        short: shortCompact,
        scale: scale,
      ),
    ]);
  }

  Widget _bannerMotion(
    bool visible,
    Widget? child, {
    Offset beginOffset = const Offset(0, 0.08),
  }) => FolioBannerMotion(
    visible: visible,
    beginOffset: beginOffset,
    bottomSpacing: 8,
    duration: BistreMotion.arriving,
    reduceMotionOverride: widget.controller.reduceMotionOverride,
    child: child,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final scale = textScaleOf(context);
    final compact = isCompactViewport(context);
    final short = isCompactHeight(context);
    final keyboardOpen =
        ViewportLayoutScope.keyboardOpenOf(context) ||
        MediaQuery.viewInsetsOf(context).bottom > 0;
    final sheet = RepaintBoundary(
      child: ComposerPopoverAnchorScope(
        sheetKey: _sheetKey,
        child: ListenableBuilder(
          listenable: widget.focusNode,
          builder: (ctx, child) => bistreComposerSheet(
            theme,
            key: _sheetKey,
            focused: widget.focusNode.hasFocus,
            reduceMotionOverride: BistreMotion.shouldReduceMotion(
              ctx,
              reduceMotionOverride: ctrl.reduceMotionOverride,
            ),
            child: child!,
          ),
          child: _buildSheetBody(
            theme,
            l10n,
            ctrl.diagnosticsController.activeModelInfo,
            compact: compact,
            shortCompact: short,
            scale: scale,
          ),
        ),
      ),
    );
    final outerH = compact ? 12.0 : 24.0;
    final bottomMargin = short ? 2.0 : ((compact && keyboardOpen) ? 8.0 : 12.0);
    return BistreSpacing.steb(
      outerH,
      short ? 0 : (scale >= kHeaderStackTextScale ? 8 : 6),
      outerH,
      bottomMargin,
    ).pad(
      bistreColumn([
            _bannerMotion(
              ctrl.session.backoffRetryAt != null,
              ctrl.session.backoffRetryAt == null
                  ? null
                  : ComposerBackoffNotice(
                      retryAt: ctrl.session.backoffRetryAt!,
                      attempt: ctrl.sessionOpsController.backoffAttempt,
                      reasonDetail: ctrl.sessionOpsController.retryReasonDetail,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onRetryNow: () =>
                          unawaited(ctrl.diagnosticsController.retryNow()),
                    ),
            ),
            _bannerMotion(
              ComposerAsides.shows(ctrl),
              ComposerAsides.shows(ctrl)
                  ? ComposerAsides(controller: ctrl)
                  : null,
            ),
            _bannerMotion(
              ComposerNotice.shows(ctrl),
              ComposerNotice.shows(ctrl)
                  ? ComposerNotice(controller: ctrl, animate: false)
                  : null,
              beginOffset: const Offset(0, 0.10),
            ),
            _bannerMotion(
              ctrl.threadStore.activeTodos.isNotEmpty,
              ctrl.threadStore.activeTodos.isNotEmpty
                  ? SharedTodoLedgerBar(
                      todos: ctrl.threadStore.activeTodos,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      onCreateTodo: (title) => unawaited(
                        ctrl.threadBranchController.createTodo(title),
                      ),
                      onToggleTodo: (todo) => unawaited(
                        ctrl.threadBranchController.toggleTodoStatus(todo.id),
                      ),
                      onUpdateTodoTitle: (todo, newTitle) => unawaited(
                        ctrl.threadBranchController.updateTodo(
                          todo.id,
                          title: newTitle,
                        ),
                      ),
                      onDeleteTodo: (todo) => unawaited(
                        ctrl.threadBranchController.deleteTodo(todo.id),
                      ),
                      onOpenProofLink: (todo, link) => unawaited(
                        dispatchTodoProofLink(
                          todo,
                          link,
                          onRevealNode: (tid, nid) =>
                              ctrl.threadBranchController.revealNode(
                                tid.isNotEmpty
                                    ? tid
                                    : (ctrl.activeThread?.id ?? ''),
                                nid,
                              ),
                          onOpenWebLink: BistreHostBridge.openWebLink,
                          onOpenFile: BistreHostBridge.openFile,
                          onCopyText: (text) =>
                              Clipboard.setData(ClipboardData(text: text)),
                          onCopied: () => ctrl.showToast(L10nKey.toastCopied),
                        ),
                      ),
                    )
                  : null,
            ),
            _buildTriggerMenu(l10n),
            sheet,
          ])
          .constrain(
            maxWidth: theme.typography.readingWidthPx.clamp(
              BistreSpacing.readingWidthMin,
              BistreSpacing.readingWidthMax,
            ),
          )
          .centered,
    );
  }
}

/// Debounces live composer draft text changes by 250 ms before asking core for
/// an updated context breakdown, dropping out-of-order and stale-thread replies.
class DraftBreakdownDebouncer {
  DraftBreakdownDebouncer(this._controller);

  final FolioController _controller;
  Timer? _timer;
  int _seq = 0;
  bool _disposed = false;

  void schedule(String text, {required bool Function() isMounted}) {
    if (_disposed) return;
    _timer?.cancel();
    final seq = ++_seq;
    final threadId = _controller.activeThread?.id;
    _timer = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(
        _controller.nonFatalVoid('draft_context_breakdown', () async {
          final breakdown = await _controller.threadBranchController
              .contextBreakdownWithDraft(text);
          if (_disposed ||
              !isMounted() ||
              seq != _seq ||
              _controller.activeThread?.id != threadId) {
            return;
          }
          _controller.contextBreakdown.value = breakdown;
        }),
      ),
    );
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _seq++;
  }
}
