import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_chunk_controller.dart';
import 'code_wrap_scope.dart';
import 'markdown_fenced_special_bodies.dart';
import 'streaming_code_block_view.dart' show StreamingCodeSpanCache;

export 'code_wrap_scope.dart' show kCodeChunkLines;

class FencedCodeCard extends StatefulWidget {
  const FencedCodeCard({
    super.key,
    required this.language,
    required this.code,
    this.sourceBuffer,
    this.sourceRope,
    this.codeStart = 0,
    this.codeEnd = 0,
    this.onCopy,
    this.onCopyCode,
    this.onSave,
    this.startFolded = false,
    this.isOpen = false,
    this.initialSpanCache,
  }) : assert(onCopy != null || onCopyCode != null);

  final String language, code;
  final String? sourceBuffer;
  final LiveTextRope? sourceRope;
  final int codeStart, codeEnd;
  final VoidCallback? onCopy;
  final ValueChanged<String>? onCopyCode;
  final void Function(String code, String language)? onSave;
  final bool startFolded, isOpen;
  final StreamingCodeSpanCache? initialSpanCache;

  @override
  State<FencedCodeCard> createState() => _FencedCodeCardState();
}

/// Mixin for stateful widgets that briefly show a copied confirmation after copying.
mixin CopiedFeedbackMixin<T extends StatefulWidget> on State<T> {
  String copiedTag = '';
  Timer? _copiedFeedbackTimer;

  bool get copiedFeedback => copiedTag.isNotEmpty;

  void flashCopied([String tag = '1']) {
    setState(() => copiedTag = tag);
    _copiedFeedbackTimer?.cancel();
    _copiedFeedbackTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => copiedTag = '');
    });
  }

  @override
  void dispose() {
    _copiedFeedbackTimer?.cancel();
    super.dispose();
  }
}

/// Unified editorial folio sheet shared by code, table, Mermaid, and Math artifacts.
Widget buildMarkdownCardFrame(
  BistreThemeData theme, {
  required List<Widget> children,
  Color? surfaceColor,
}) {
  final bg = surfaceColor ?? (theme.isDark ? theme.bgCanvas : theme.bgElevated);
  return ClipRRect(
    borderRadius: BistreRadius.surface,
    child: bistrePanel(
      bg,
      radius: BistreRadius.surface,
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      child: bistreColumn(children, max: true),
    ),
  );
}

/// Calm blended tonal header strip shared across reading-stream artifact folio sheets.
Widget buildArtifactHeaderStrip(
  BistreThemeData theme, {
  required Color sheetSurface,
  required BistreUiIcon icon,
  required Widget label,
  required List<Widget> actions,
  bool fullRadius = false,
}) {
  final headerSurface = theme.reducedEffects
      ? theme.bgSurface
      : theme.recessedSurfaceOn(
          sheetSurface,
          lightDepth: 0.045,
          darkDepth: 0.28,
        );
  return SelectionContainer.disabled(
    child: bistrePanel(
      headerSurface,
      radius: fullRadius
          ? BistreRadius.surface
          : BorderRadius.vertical(top: BistreRadius.surface.topLeft),
      padding: const EdgeInsetsDirectional.fromSTEB(14, 6, 8, 6),
      child: bistreRow([
        BistreIcon.accent(icon, size: 13),
        const SizedBox(width: 7),
        label.exp,
        if (actions.isNotEmpty)
          RepaintBoundary(child: bistreRow(actions, spacing: 2)),
      ], max: true),
    ),
  );
}

BistreUiIcon codeLanguageIcon(String language) =>
    switch (language.trim().toLowerCase()) {
      'sh' ||
      'bash' ||
      'zsh' ||
      'shell' ||
      'fish' ||
      'console' ||
      'terminal' ||
      'powershell' ||
      'ps1' ||
      'pwsh' ||
      'cmd' ||
      'bat' => BistreUiIcon.terminal,
      'diff' || 'patch' => BistreUiIcon.edit,
      'sql' || 'csv' || 'tsv' => BistreUiIcon.tableGrid,
      'md' ||
      'markdown' ||
      'txt' ||
      'text' ||
      'plain' ||
      'yaml' ||
      'yml' ||
      'toml' ||
      'json' ||
      'xml' => BistreUiIcon.document,
      _ => BistreUiIcon.code,
    };

class _FencedCodeCardState extends State<FencedCodeCard> {
  late bool _folded = widget.startFolded;
  late bool _everFolded = widget.startFolded;
  bool _previewSvg = false;
  bool _hovered = false;
  bool _focusWithin = false;
  bool _copied = false;

  final CodeChunkController _chunks = CodeChunkController();
  final CodeLangLabelCache _langLabelCache = CodeLangLabelCache();
  Object? _shellKey;
  Widget? _cachedShell;
  int _fenceKey = 0;
  (LiveTextRope, int, String, int, bool)? _cachedRopeHead;

  void _onHighlightGateChanged() {
    if (!CodeHighlightGate.isReady) return;
    CodeHighlightGate.ready.removeListener(_onHighlightGateChanged);
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (!CodeHighlightGate.isReady) {
      CodeHighlightGate.ready.addListener(_onHighlightGateChanged);
    }
  }

  @override
  void dispose() {
    CodeHighlightGate.ready.removeListener(_onHighlightGateChanged);
    super.dispose();
  }

  void _toggleFolded() => setState(() {
    _folded = !_folded;
    _everFolded = true;
  });

  @override
  void didUpdateWidget(covariant FencedCodeCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The fold setting changed while this block is on screen: apply it now.
    if (oldWidget.startFolded != widget.startFolded) {
      _folded = widget.startFolded;
      if (_folded) _everFolded = true;
    }
  }

  String get _resolvedCode => widget.sourceRope != null
      ? widget.sourceRope!.sliceRange(widget.codeStart, widget.codeEnd)
      : (widget.sourceBuffer != null
            ? widget.sourceBuffer!.substring(widget.codeStart, widget.codeEnd)
            : widget.code);

  void _handleCopy() => widget.onCopyCode != null
      ? widget.onCopyCode!(_resolvedCode)
      : widget.onCopy?.call();

  @override
  Widget build(BuildContext context) {
    final highlightReady = CodeHighlightGate.isReady;
    if (highlightReady) unawaited(LazyFontGate.mono.ensureLoaded());
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final rope = widget.sourceRope;
    final int fenceKey;
    final bool wrap, isSvg;
    final wrapScope = CodeWrapScope.maybeOf(context);
    final overrides = wrapScope?.notifier;
    (int, bool) metaForHead(String head) => (
      Object.hash(widget.language, head),
      widget.language.trim().toLowerCase() == 'svg' ||
          head.trimLeft().toLowerCase().startsWith('<svg'),
    );
    if (rope != null) {
      final base = widget.codeStart, end = widget.codeEnd;
      final cached = _cachedRopeHead;
      if (cached != null &&
          rope.sameSource(cached.$1) &&
          cached.$2 == base &&
          cached.$3 == widget.language) {
        (fenceKey, isSvg) = (cached.$4, cached.$5);
      } else {
        (fenceKey, isSvg) = metaForHead(
          rope.sliceRange(base, math.min(end, base + 64)),
        );
        if (end - base >= 64) {
          _cachedRopeHead = (rope, base, widget.language, fenceKey, isSvg);
        }
      }
      wrap =
          overrides?.overrideFor(fenceKey) ?? wrapScope?.wrapByDefault ?? false;
      _chunks.syncFromRope(
        rope,
        base,
        end,
        theme,
        wrap,
        language: widget.language,
        isOpen: widget.isOpen,
        highlight: highlightReady,
        initialSpanCache: widget.initialSpanCache,
      );
    } else {
      final buf = widget.sourceBuffer ?? widget.code;
      final base = widget.sourceBuffer != null ? widget.codeStart : 0;
      final end = widget.sourceBuffer != null ? widget.codeEnd : buf.length;
      (fenceKey, isSvg) = metaForHead(
        buf.substring(base, math.min(end, base + 64)),
      );
      wrap =
          overrides?.overrideFor(fenceKey) ?? wrapScope?.wrapByDefault ?? false;
      _chunks.syncFromString(
        buf,
        base,
        end,
        theme,
        wrap,
        language: widget.language,
        isOpen: widget.isOpen,
        highlight: highlightReady,
      );
    }
    final langLabel = _langLabelCache.resolve(
      l10n,
      language: widget.language,
      lineCount: _chunks.lineCount,
      isOpen: widget.isOpen,
      isRtl: Directionality.of(context) == TextDirection.rtl,
    );

    _fenceKey = fenceKey;
    final isPhone = isPhoneWidth(context);
    final actionsProminent =
        isPhone ||
        theme.reducedEffects ||
        _hovered ||
        _focusWithin ||
        _copied ||
        _folded ||
        wrap ||
        _previewSvg;
    final isDiff = !widget.isOpen && isFencedDiffLanguage(widget.language);
    final terminalBands =
        !widget.isOpen && isFencedTerminalLanguage(widget.language)
        ? parseTerminalTranscript(_resolvedCode)
        : null;
    final specialCode = (isDiff || terminalBands != null) ? _resolvedCode : '';
    final shellKey = (
      theme,
      l10n.currentCatalog,
      wrap,
      _folded,
      _everFolded,
      isSvg,
      _previewSvg,
      overrides,
      widget.onSave != null,
      actionsProminent,
      isDiff,
      terminalBands != null,
      specialCode,
    );
    if (_cachedShell == null || _shellKey != shellKey) {
      _shellKey = shellKey;
      final codeSurface = theme.codeCardSurface;
      const codePad = EdgeInsetsDirectional.fromSTEB(14, 12, 18, 12);
      const wrapPad = EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12);
      // Chunk rows paint without their newline; copying puts it back.
      const codeText = CodeChunkColumn();
      final langIcon = codeLanguageIcon(widget.language);
      final actionInk = actionsProminent
          ? theme.inkSecondary
          : theme.inkMuted.withValues(alpha: theme.isDark ? 0.52 : 0.48);
      final codeContent = bistreColumn([
        const FolioDivider(),
        if (isSvg && _previewSvg)
          const CodeSvgPreviewSlot()
        else if (isDiff)
          FencedDiffBody(code: specialCode, wrap: wrap, surface: codeSurface)
        else if (terminalBands != null)
          FencedTerminalBody(
            bands: terminalBands,
            wrap: wrap,
            surface: codeSurface,
          )
        else
          Directionality(
            textDirection: TextDirection.ltr,
            child: wrap
                ? const Padding(padding: wrapPad, child: codeText)
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const RepaintBoundary(child: CodeLineNumberGutterSlot()),
                      Expanded(
                        child: FocusableHorizontalScroller(
                          fadeColor: codeSurface,
                          padding: codePad,
                          child: codeText,
                        ),
                      ),
                    ],
                  ),
          ),
      ]);
      // Source code is always left-to-right even inside RTL Arabic conversations.
      // Right-click menu exposes the same actions as the code card header.
      // Caching the shell behind `_CodeBodyScope` lets streaming deltas jump straight to the
      // line-count label and tail chunk without rebuilding menus, buttons, disclosures, or scrollables.
      _cachedShell = MouseRegion(
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: Focus(
          skipTraversal: true,
          canRequestFocus: false,
          onFocusChange: (hasFocus) {
            if (_focusWithin != hasFocus) {
              setState(() => _focusWithin = hasFocus);
            }
          },
          child: ContextMenuRegion(
            entriesBuilder: () => [
              ContextMenuEntry(
                label: l10n.t(L10nKey.chatCodeCopy),
                icon: BistreUiIcon.copy,
                onSelected: _handleCopy,
              ),
              if (overrides != null)
                ContextMenuEntry(
                  label: wrap
                      ? l10n.t(L10nKey.chatCodeNoWrap)
                      : l10n.t(L10nKey.chatCodeWrap),
                  icon: BistreUiIcon.wrap,
                  onSelected: () => overrides.set(_fenceKey, !wrap),
                ),
              ContextMenuEntry(
                label: _folded
                    ? l10n.t(L10nKey.chatCodeUnfold)
                    : l10n.t(L10nKey.chatCodeFold),
                icon: _folded
                    ? BistreUiIcon.chevronDown
                    : BistreUiIcon.chevronUp,
                onSelected: _toggleFolded,
              ),
              if (widget.onSave != null)
                ContextMenuEntry(
                  label: l10n.t(L10nKey.chatCodeSave),
                  icon: BistreUiIcon.download,
                  onSelected: () =>
                      widget.onSave!(_resolvedCode, widget.language),
                ),
            ],
            child: ClipRRect(
              borderRadius: BistreRadius.surface,
              child: bistrePanel(
                codeSurface,
                radius: BistreRadius.surface,
                border: theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline,
                child: bistreColumn([
                  buildArtifactHeaderStrip(
                    theme,
                    sheetSurface: codeSurface,
                    icon: langIcon,
                    fullRadius: _folded,
                    label: const RepaintBoundary(child: CodeLangLabel()),
                    actions: [
                      if (isSvg) ...[
                        EngravedButton(
                          label: _previewSvg
                              ? l10n.t(L10nKey.chatSvgSource)
                              : l10n.t(L10nKey.chatSvgPreview),
                          semanticsLabel: _previewSvg
                              ? l10n.t(L10nKey.chatSvgSourceHint)
                              : l10n.t(L10nKey.chatSvgPreviewHint),
                          compact: true,
                          borderless: true,
                          quiet: true,
                          icon: _previewSvg
                              ? BistreUiIcon.code
                              : BistreUiIcon.diagram,
                          iconSize: 12,
                          iconColor: _previewSvg
                              ? theme.accentWax
                              : theme.accentBrass,
                          onPressed: () =>
                              setState(() => _previewSvg = !_previewSvg),
                        ),
                        const SizedBox(width: 2),
                      ],
                      if (overrides != null)
                        BistreIconButton(
                          icon: BistreUiIcon.wrap,
                          size: 13,
                          dimension: 26,
                          color: actionInk,
                          active: wrap,
                          deferChrome: true,
                          semanticsLabel: wrap
                              ? l10n.t(L10nKey.chatCodeNoWrap)
                              : l10n.t(L10nKey.chatCodeWrap),
                          onPressed: () => overrides.set(_fenceKey, !wrap),
                        ),
                      BistreIconButton(
                        iconBuilder: (color) => RepaintBoundary(
                          child: AnimatedRotation(
                            turns: _folded ? 0.5 : 0.0,
                            curve: BistreMotion.easeOut,
                            duration: BistreMotion.overlayDuration(context),
                            child: BistreIcon(
                              BistreUiIcon.chevronUp,
                              size: 13,
                              color: color,
                            ),
                          ),
                        ),
                        size: 13,
                        dimension: 26,
                        color: actionInk,
                        expanded: !_folded,
                        deferChrome: true,
                        semanticsLabel: _folded
                            ? l10n.t(L10nKey.chatCodeUnfold)
                            : l10n.t(L10nKey.chatCodeFold),
                        onPressed: _toggleFolded,
                      ),
                      if (widget.onSave != null)
                        BistreIconButton(
                          icon: BistreUiIcon.download,
                          size: 13,
                          dimension: 26,
                          color: actionInk,
                          deferChrome: true,
                          semanticsLabel: l10n.t(L10nKey.chatCodeSave),
                          onPressed: () =>
                              widget.onSave!(_resolvedCode, widget.language),
                        ),
                      BistreCopyIconButton(
                        dimension: 26,
                        color: actionInk,
                        copiedColor: theme.statusOk,
                        deferChrome: true,
                        semanticsLabel: l10n.t(L10nKey.chatCodeCopy),
                        copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                        onCopiedChanged: (v) {
                          if (_copied != v && mounted) {
                            setState(() => _copied = v);
                          }
                        },
                        onCopy: _handleCopy,
                      ),
                    ],
                  ),
                  if (_everFolded)
                    DisclosureReveal(
                      open: !_folded,
                      initialOpen: !widget.startFolded,
                      child: codeContent,
                    )
                  else
                    codeContent,
                ]),
              ),
            ),
          ),
        ),
      );
    }

    return CodeBodyScope(
      langLabel: langLabel,
      lineCount: _chunks.lineCount,
      completedVersion: _chunks.completedVersion,
      resetVersion: _chunks.resetVersion,
      completedChunks: _chunks.completedChunks,
      tailVersion: _chunks.tailVersion,
      tailWidget: _chunks.tailWidget,
      svgCode: isSvg && _previewSvg ? _resolvedCode : '',
      child: _cachedShell!,
    );
  }
}
