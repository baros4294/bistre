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
import 'composer_add_control.dart';
import 'composer_asides.dart';
import 'composer_model_pill.dart';
import 'composer_notice.dart';
import 'composer_phone_controls.dart';
import 'composer_popover_anchor.dart';
import 'composer_slash_commands.dart' show canApplyAsyncComposerInsert;
import 'composer_toolbar_layout.dart'
    show ComposerToolbarLayout, ComposerTrayWrap;
import 'composer_trigger_menu.dart';
import 'draft_breakdown_debouncer.dart';
import 'folio_composer_parts.dart';
import 'shared_todo_ledger_bar.dart';
import 'thinking_control.dart' show isExplicitThinkingValue;

part 'composer_compact_bar.dart';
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
  bool _trayOpen = false;
  final _compactFieldKey = GlobalKey();
  final _sheetKey = GlobalKey(debugLabel: 'composer_sheet');
  late final ComposerInputSession _session = ComposerInputSession(
    controller: widget.controller,
    focusNode: widget.focusNode,
    isMounted: () => mounted,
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
        widget.controller.lastDiagnosticKey == 'diag.provider.context_overflow',
    draftText: () => _session.textController.text,
  );

  Widget _buildTriggerMenu(BistreLocalizationController l10n) =>
      ValueListenableBuilder<ComposerTriggerState>(
        valueListenable: _session.triggerState,
        builder: (context, trigger, _) {
          if (trigger.prefix.isEmpty) return const SizedBox.shrink();
          return BistreSpacing.only(b: 8).pad(
            ListenableBuilder(
              listenable: Listenable.merge([
                widget.controller.catalog,
                widget.controller.threadStore,
              ]),
              builder: (context, _) {
                final result = _session.buildTriggerResult(l10n);
                final items = result.items;
                if (items.isEmpty) return const SizedBox.shrink();
                return ComposerTriggerMenu(
                  title: l10n.t(
                    trigger.prefix == '/'
                        ? L10nKey.composerSlashTitle
                        : L10nKey.composerMentionTitle,
                  ),
                  items: items,
                  totalCount: result.totalCount,
                  query: trigger.query,
                  selectedIndex: trigger.selected.clamp(0, items.length - 1),
                  reduceMotionOverride: widget.controller.reduceMotionOverride,
                  onHoverIndex: _session.setTriggerSelectedIndex,
                  onSelect: (item) =>
                      _session.applyTriggerOption(item.token, l10n),
                );
              },
            ),
          );
        },
      );

  String _resolvePlaceholder(BistreLocalizationController l10n) {
    final ctrl = widget.controller;
    final assistant = ctrl.activeAssistant;
    final raw = ctrl.isStreaming
        ? l10n.t(L10nKey.composerSteerPlaceholder)
        : assistant != null &&
              !(assistant.isBuiltin &&
                  assistant.name.trim().toLowerCase() == 'default')
        ? l10n.t(L10nKey.composerPlaceholderAssistant, {
            'name': l10n.isolate(assistant.name),
          })
        : l10n.t(L10nKey.shellComposerMessageBistre);
    return l10n.textDirection == TextDirection.rtl && !raw.contains('\u2066')
        ? raw.replaceAll('Bistre', bidiIsolateLtr('Bistre'))
        : raw;
  }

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
          placeholderMaxLines: 1,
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

  void _toggleTray() => setState(() => _trayOpen = !_trayOpen);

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
      compact: compact,
      scale: scale,
    );
    final hPad = shortCompact ? 10.0 : (compact ? 14.0 : 20.0);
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
        _bannerSlide(buildComposerAttachments(context, ctrl)),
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
        _buildCompactTray(context, info)
      else
        _buildActionBar(l10n, info, compact: compact, scale: scale),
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
    final reduceMotion = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: ctrl.reduceMotionOverride,
    );
    final sheet = RepaintBoundary(
      child: ComposerPopoverAnchorScope(
        sheetKey: _sheetKey,
        child: ListenableBuilder(
          listenable: widget.focusNode,
          builder: (_, child) => bistreComposerSheetHalo(
            theme,
            sheetKey: _sheetKey,
            focused: widget.focusNode.hasFocus,
            reduceMotion: reduceMotion,
            child: child!,
          ),
          child: _buildSheetBody(
            theme,
            l10n,
            ctrl.activeModelInfo,
            compact: compact,
            shortCompact: compact && short,
            scale: scale,
          ),
        ),
      ),
    );
    final outerH = compact ? 12.0 : 24.0;
    final bottomMargin = (compact && (keyboardOpen || short)) ? 8.0 : 12.0;
    return BistreSpacing.steb(
      outerH,
      short ? 6 : (scale >= kHeaderStackTextScale ? 8 : 6),
      outerH,
      bottomMargin,
    ).pad(
      bistreColumn([
        _bannerMotion(
          ctrl.backoffRetryAt != null,
          ctrl.backoffRetryAt == null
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
        _bannerMotion(
          ComposerNotice.shows(ctrl),
          ComposerNotice.shows(ctrl)
              ? ComposerNotice(controller: ctrl, animate: false)
              : null,
          beginOffset: const Offset(0, 0.10),
        ),
        if (ctrl.activeTodos.isNotEmpty)
          BistreSpacing.only(b: 8).pad(
            SharedTodoLedgerBar(
              todos: ctrl.activeTodos,
              reduceMotionOverride: ctrl.reduceMotionOverride,
            ),
          ),
        _buildTriggerMenu(l10n),
        sheet,
      ]).constrain(maxWidth: 720.0).centered,
    );
  }
}
