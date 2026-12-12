import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/bistre_icons.dart';
import '../../design/bistre_theme.dart';
import '../../design/disclosure_reveal.dart';
import '../../design/ink_primitives.dart';
import '../../design/press_feedback.dart';
import '../../design/smooth_scroll.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import 'markdown_folio_view.dart';

/// Collapsible editorial thinking/reasoning hairline drawer (`Thinking · 3.8s`)
/// supporting Markdown/LaTeX rendering, live streaming auto-follow and elapsed timer,
/// 1-click copy, and quoting into the composer.
class ReasoningBlock extends StatefulWidget {
  const ReasoningBlock({
    super.key,
    required this.thinkingText,
    this.durationMs = 0,
    this.thinkingStartedAtMs,
    this.isStreaming = false,
    this.onQuoteIntoComposer,
    this.onCopyThinking,
    this.onCopyCode,
    this.autoCollapse = true,
    this.renderMath = true,
    this.foldCodeBlocks = false,
  });

  final String thinkingText;
  final int durationMs;
  final int? thinkingStartedAtMs;
  final bool isStreaming;
  final ValueChanged<String>? onQuoteIntoComposer;
  final ValueChanged<String>? onCopyThinking;
  final ValueChanged<String>? onCopyCode;

  /// Settings > Appearance: fold the thinking once the reply arrives (and keep finished
  /// thinking folded). Off keeps it open.
  final bool autoCollapse;
  final bool renderMath;
  final bool foldCodeBlocks;

  @override
  State<ReasoningBlock> createState() => _ReasoningBlockState();
}

class _ReasoningBlockState extends State<ReasoningBlock>
    with SingleTickerProviderStateMixin {
  bool _expanded = false;
  bool _hovered = false;
  bool _focused = false;
  bool _copied = false;
  bool _followTail = true;
  int _liveSeconds = 0;
  Timer? _copiedReset;
  Ticker? _ticker;
  final SmoothScrollController _scrollController = SmoothScrollController();

  @override
  void initState() {
    super.initState();
    _expanded = widget.isStreaming || !widget.autoCollapse;
    _syncTicker();
  }

  void _syncTicker() {
    final shouldTick = widget.isStreaming && widget.thinkingStartedAtMs != null;
    if (shouldTick) {
      _updateLiveSeconds();
      _ticker ??= createTicker((_) => _updateLiveSeconds());
      if (!_ticker!.isActive) unawaited(_ticker!.start());
    } else {
      _ticker?.stop();
    }
  }

  void _updateLiveSeconds() {
    final startedAt = widget.thinkingStartedAtMs;
    if (startedAt == null) return;
    final secs = ((DateTime.now().millisecondsSinceEpoch - startedAt) / 1000)
        .floor();
    final clamped = secs < 0 ? 0 : secs;
    if (clamped != _liveSeconds && mounted) {
      setState(() => _liveSeconds = clamped);
    }
  }

  @override
  void didUpdateWidget(covariant ReasoningBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.autoCollapse != widget.autoCollapse && !widget.isStreaming) {
      // The setting changed while this reply is on screen: apply it now.
      _expanded = !widget.autoCollapse;
    }
    if (oldWidget.isStreaming &&
        !widget.isStreaming &&
        _expanded &&
        widget.autoCollapse) {
      // Collapse gently once final prose arrives so reading canvas stays calm.
      _expanded = false;
    }
    if (oldWidget.isStreaming != widget.isStreaming ||
        oldWidget.thinkingStartedAtMs != widget.thinkingStartedAtMs) {
      _syncTicker();
    }
    if (widget.isStreaming &&
        _expanded &&
        _followTail &&
        widget.thinkingText.length > oldWidget.thinkingText.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients || !_followTail) return;
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
      });
    }
  }

  @override
  void dispose() {
    _copiedReset?.cancel();
    _ticker?.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _copyThinking() {
    final text = widget.thinkingText.trim();
    if (text.isEmpty) return;
    if (widget.onCopyThinking != null) {
      widget.onCopyThinking!(text);
    } else {
      unawaited(Clipboard.setData(ClipboardData(text: text)));
    }
    _copiedReset?.cancel();
    setState(() => _copied = true);
    _copiedReset = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  void _copyCode(String code) {
    if (widget.onCopyCode != null) {
      widget.onCopyCode!(code);
    } else {
      unawaited(Clipboard.setData(ClipboardData(text: code)));
    }
  }

  static String _formatSeconds(int ms) {
    final secs = ms / 1000.0;
    return secs >= 10 ? secs.toStringAsFixed(0) : secs.toStringAsFixed(1);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final headerLabel = widget.durationMs > 0
        ? l10n.t(L10nKey.chatThinkingSeconds, <String, Object?>{
            'seconds': _formatSeconds(widget.durationMs),
          })
        : (widget.isStreaming && _liveSeconds > 0
              ? l10n.t(L10nKey.chatThinkingSeconds, <String, Object?>{
                  'seconds': '$_liveSeconds',
                })
              : l10n.t(L10nKey.chatThinkingLabel));

    final trimmed = widget.thinkingText.trim();
    final hasText = trimmed.isNotEmpty;
    // Quiet `> Thought 2.4s` disclosure on the trailing edge above the reply; expanding
    // shows a tinted panel whose content fades in (the size snaps; layout never animates).
    final toggle = Semantics(
      button: true,
      expanded: _expanded,
      label: headerLabel,
      excludeSemantics: true,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: (v) => setState(() => _hovered = v),
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              setState(() => _expanded = !_expanded);
              return null;
            },
          ),
        },
        child: DefaultSelectionStyle.merge(
          mouseCursor: MouseCursor.defer,
          child: PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _expanded = !_expanded),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  border: _focused
                      ? Border.all(color: theme.accentBrass, width: 2)
                      : null,
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: 6,
                    vertical: 6,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      BistreIcon(
                        _expanded
                            ? BistreUiIcon.chevronDown
                            : BistreUiIcon.chevronEnd,
                        size: 12,
                        color: theme.inkMuted,
                      ),
                      const SizedBox(width: 4),
                      if (widget.isStreaming) ...[
                        BistreIcon(
                          BistreUiIcon.think,
                          size: 12,
                          color: theme.accentWax,
                        ),
                        const SizedBox(width: 4),
                      ],
                      Flexible(
                        child: InkText(
                          headerLabel,
                          role: InkTextRole.captionMeta,
                          color: _hovered
                              ? theme.inkPrimary
                              : theme.inkSecondary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: BistreSpacing.s8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(alignment: AlignmentDirectional.centerEnd, child: toggle),
          if (hasText)
            DisclosureReveal(
              open: _expanded,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.bgSurface.withValues(
                    alpha: theme.isDark ? 0.5 : 0.7,
                  ),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: theme.borderHairline),
                ),
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 240),
                        child: NotificationListener<ScrollNotification>(
                          onNotification: (note) {
                            if (note.metrics.maxScrollExtent <= 0) return false;
                            final dist =
                                note.metrics.maxScrollExtent -
                                note.metrics.pixels;
                            _followTail = dist <= 24;
                            return false;
                          },
                          child: SingleChildScrollView(
                            controller: _scrollController,
                            child: MarkdownFolioView(
                              markdown: trimmed,
                              compact: true,
                              renderMath: widget.renderMath,
                              foldCodeBlocks: widget.foldCodeBlocks,
                              onCopyCode: _copyCode,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            BistreIconButton(
                              icon: _copied
                                  ? BistreUiIcon.check
                                  : BistreUiIcon.copy,
                              size: 13,
                              dimension: 28,
                              active: _copied,
                              color: _copied ? theme.accentBrass : null,
                              semanticsLabel: l10n.t(
                                _copied
                                    ? L10nKey.chatActionCopied
                                    : L10nKey.chatCopyThinking,
                              ),
                              onPressed: _copyThinking,
                            ),
                            if (widget.onQuoteIntoComposer != null) ...[
                              const SizedBox(width: 2),
                              BistreIconButton(
                                icon: BistreUiIcon.reply,
                                size: 13,
                                dimension: 28,
                                semanticsLabel: l10n.t(
                                  L10nKey.chatQuoteThinking,
                                ),
                                onPressed: () =>
                                    widget.onQuoteIntoComposer!(trimmed),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
