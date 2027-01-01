import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import '../timeline/tool_timeline_view.dart' show ToolDiffViewer;
import 'code_block_controller.dart';
import 'code_block_interaction.dart'
    show CodeBlockRenderSurface, buildCodeHScrollDetector;
import 'code_wrap_scope.dart';
import 'markdown_code_card.dart';
import 'markdown_fenced_special_bodies.dart';
import 'render_code_block_surface.dart';

export 'code_block_interaction.dart' show CodeBlockRenderSurface;

/// Unified code block surface pairing standard Flutter header controls with
/// [RenderCodeBlockSurface] for virtualized streaming/committed code rendering.
class CodeBlockSurface extends StatefulWidget {
  const CodeBlockSurface({
    super.key,
    this.controller,
    this.sharedEnv,
    this.language = '',
    this.code = '',
    this.sourceBuffer,
    this.sourceRope,
    this.codeStart = 0,
    this.codeEnd = 0,
    this.onCopy,
    this.onCopyCode,
    this.onSave,
    this.startFolded = false,
    this.isOpen = false,
  }) : assert(onCopy != null || onCopyCode != null);

  final CodeBlockController? controller;
  final CodeSurfaceEnv? sharedEnv;
  final String language, code;
  final String? sourceBuffer;
  final LiveTextRope? sourceRope;
  final int codeStart, codeEnd;
  final VoidCallback? onCopy;
  final ValueChanged<String>? onCopyCode;
  final void Function(String code, String language)? onSave;
  final bool startFolded, isOpen;

  @visibleForTesting
  static int debugHeadMetaResolveCount = 0;

  @override
  State<CodeBlockSurface> createState() => _CodeBlockSurfaceState();
}

class _CodeBlockSurfaceState extends State<CodeBlockSurface> {
  CodeBlockController? _ownedController;
  CodeSurfaceEnv? _resolvedEnv;
  final CodeLangLabelCache _labelCache = CodeLangLabelCache();
  late bool _folded = widget.startFolded;
  bool _previewSvg = false,
      _hovered = false,
      _focusWithin = false,
      _copied = false,
      _canScrollX = false,
      _isSvg = false,
      _isOpen = false,
      _headMetaLocked = false;
  int _fenceKey = 0, _headMetaStart = -1, _headMetaEnd = -1, _closedLines = 1;
  LiveTextRope? _headMetaRope;
  String? _headMetaBuf, _headMetaCode, _headMetaLang;
  FocusNode? _scrollFocusNode;
  final GlobalKey _renderKey = GlobalKey();

  CodeBlockController get _ctrl => widget.controller ?? _ownedController!;
  CodeSurfaceEnv get _env => widget.sharedEnv ?? _resolvedEnv!;

  CodeBlockController _createOwnedController() => CodeBlockController(
    language: widget.language,
    code: widget.code,
    sourceRope: widget.sourceRope,
    sourceBuffer: widget.sourceBuffer,
    codeStart: widget.codeStart,
    codeEnd: widget.codeEnd,
    isOpen: widget.isOpen,
    env: widget.sharedEnv,
  );

  void _onHighlightGateChanged() {
    if (!CodeHighlightGate.isReady) return;
    CodeHighlightGate.ready.removeListener(_onHighlightGateChanged);
    unawaited(LazyFontGate.mono.ensureLoaded());
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (CodeHighlightGate.isReady) {
      unawaited(LazyFontGate.mono.ensureLoaded());
    } else {
      CodeHighlightGate.ready.addListener(_onHighlightGateChanged);
    }
    if (widget.controller == null) _ownedController = _createOwnedController();
    _ctrl.addListener(_onControllerMetaChanged);
    _isOpen = _ctrl.isOpen;
    _syncHeadMeta();
    if (!_isOpen)
      _closedLines = math.max(1, countCodeTailLines(_ctrl.resolveFullCode()));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.sharedEnv == null) _resolvedEnv = CodeSurfaceEnv.of(context);
  }

  @override
  void didUpdateWidget(covariant CodeBlockSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      (oldWidget.controller ?? _ownedController)?.removeListener(
        _onControllerMetaChanged,
      );
      if (widget.controller != null) {
        _ownedController?.dispose();
        _ownedController = null;
      } else {
        _ownedController ??= _createOwnedController();
      }
      _ctrl.addListener(_onControllerMetaChanged);
      _headMetaLocked = false;
      _headMetaRope = null;
      _headMetaBuf = _headMetaCode = null;
    }
    if (widget.controller == null) {
      _ownedController!.update(
        language: widget.language,
        code: widget.code,
        sourceRope: widget.sourceRope,
        sourceBuffer: widget.sourceBuffer,
        codeStart: widget.codeStart,
        codeEnd: widget.codeEnd,
        isOpen: widget.isOpen,
        env: widget.sharedEnv,
      );
    }
    if (oldWidget.startFolded != widget.startFolded)
      _folded = widget.startFolded;
    _syncHeadMeta();
    if (!_ctrl.isOpen)
      _closedLines = math.max(1, countCodeTailLines(_ctrl.resolveFullCode()));
  }

  @override
  void dispose() {
    CodeHighlightGate.ready.removeListener(_onHighlightGateChanged);
    _ctrl.removeListener(_onControllerMetaChanged);
    _ownedController?.dispose();
    _scrollFocusNode?.dispose();
    super.dispose();
  }

  void _onControllerMetaChanged() {
    final prevSvg = _isSvg, prevOpen = _isOpen;
    _isOpen = _ctrl.isOpen;
    _syncHeadMeta();
    if (!_isOpen && prevOpen) {
      _closedLines = math.max(1, countCodeTailLines(_ctrl.resolveFullCode()));
    }
    if ((prevSvg != _isSvg || prevOpen != _isOpen) && mounted) setState(() {});
  }

  void _syncHeadMeta() {
    final rope = _ctrl.sourceRope,
        buf = _ctrl.sourceBuffer,
        lang = _ctrl.language;
    final start = _ctrl.codeStart, end = _ctrl.codeEnd;
    if (_headMetaLocked &&
        _headMetaLang == lang &&
        _headMetaStart == start &&
        end - start >= 64 &&
        rope != null &&
        _headMetaRope != null &&
        rope.sameSource(_headMetaRope)) {
      return;
    }
    if (rope == null &&
        _headMetaRope == null &&
        _headMetaLang == lang &&
        _headMetaStart == start &&
        _headMetaEnd == end &&
        identical(buf, _headMetaBuf) &&
        identical(_ctrl.code, _headMetaCode)) {
      return;
    }
    CodeBlockSurface.debugHeadMetaResolveCount++;
    final head = rope != null
        ? (math.min(end, start + 64) > start
              ? rope.sliceRange(start, math.min(end, start + 64))
              : '')
        : buf != null
        ? buf.substring(
            start.clamp(0, buf.length),
            math
                .min(end, start.clamp(0, buf.length) + 64)
                .clamp(start.clamp(0, buf.length), buf.length),
          )
        : (_ctrl.code.length > 64 ? _ctrl.code.substring(0, 64) : _ctrl.code);
    _headMetaRope = rope;
    _headMetaBuf = buf;
    _headMetaCode = rope == null && buf == null ? _ctrl.code : null;
    _headMetaLang = lang;
    _headMetaStart = start;
    _headMetaEnd = end;
    _headMetaLocked = rope != null && end - start >= 64;
    _fenceKey = Object.hash(lang, head);
    _isSvg =
        lang.trim().toLowerCase() == 'svg' ||
        head.trimLeft().toLowerCase().startsWith('<svg');
  }

  bool get _effectiveWrap =>
      _env.wrapOverrides?.overrideFor(_fenceKey) ?? _env.wrapByDefault;

  void _copyCode() => widget.onCopyCode != null
      ? widget.onCopyCode!(_ctrl.resolveFullCode())
      : widget.onCopy?.call();

  void _toggleWrap() {
    _env.wrapOverrides?.set(_fenceKey, !_effectiveWrap);
    if (mounted) setState(() {});
  }

  void _onOverflowChanged(bool canScroll) {
    if (_canScrollX == canScroll) return;
    _canScrollX = canScroll;
    _scrollFocusNode?.canRequestFocus = canScroll;
    if (mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    }
  }

  void _handleKeyboardHScroll(double delta) {
    final ro = _renderKey.currentContext?.findRenderObject();
    if (ro is! RenderCodeBlockSurface) return;
    if (delta.isInfinite) {
      ro.scrollToEdge(start: delta.isNegative);
    } else {
      final step = (ro.size.width * 0.25).clamp(48.0, 160.0);
      ro.scrollBy(
        delta * (_env.textDirection == TextDirection.rtl ? -1.0 : 1.0) * step,
      );
    }
  }

  List<ContextMenuEntry> _contextMenuEntries() {
    String label(L10nKey k, String fb) => _env.l10n?.t(k) ?? fb;
    return <ContextMenuEntry>[
      ContextMenuEntry(
        label: label(L10nKey.chatCodeCopy, 'Copy'),
        icon: BistreUiIcon.copy,
        onSelected: _copyCode,
      ),
      if (_env.wrapOverrides != null)
        ContextMenuEntry(
          label: _effectiveWrap
              ? label(L10nKey.chatCodeNoWrap, 'Disable wrap')
              : label(L10nKey.chatCodeWrap, 'Wrap lines'),
          icon: BistreUiIcon.wrap,
          onSelected: _toggleWrap,
        ),
      ContextMenuEntry(
        label: _folded
            ? label(L10nKey.chatCodeUnfold, 'Unfold')
            : label(L10nKey.chatCodeFold, 'Fold'),
        icon: _folded ? BistreUiIcon.chevronDown : BistreUiIcon.chevronUp,
        onSelected: () => setState(() => _folded = !_folded),
      ),
      if (widget.onSave != null)
        ContextMenuEntry(
          label: label(L10nKey.chatCodeSave, 'Save'),
          icon: BistreUiIcon.download,
          onSelected: () =>
              widget.onSave!(_ctrl.resolveFullCode(), _ctrl.language),
        ),
    ];
  }

  Widget? _buildExternalBody(CodeSurfaceEnv env, bool wrap) {
    if (_ctrl.isOpen) return null;
    final lang = _ctrl.language;
    if (_isSvg && _previewSvg)
      return CodeSvgPreviewSlot(svgSource: _ctrl.resolveFullCode());
    if (isFencedDiffLanguage(lang)) {
      return ToolDiffViewer(
        diffText: _ctrl.resolveFullCode(),
        callId: 'fenced:$_fenceKey',
        frameless: true,
        showHeader: false,
        showModeToggle: false,
        horizontalScroll: !wrap,
        maxHeight: 520,
        reduceMotionOverride: env.reduceMotion,
      );
    }
    if (isFencedTerminalLanguage(lang)) {
      if (parseTerminalTranscript(_ctrl.resolveFullCode()) case final bands?) {
        return FencedTerminalBody(
          bands: bands,
          wrap: wrap,
          surface: env.theme.codeCardSurface,
        );
      }
    }
    return null;
  }

  List<Widget> _buildHeaderActions(
    CodeSurfaceEnv env,
    Color sheetSurface,
    bool wrap,
  ) => _ctrl.isOpen
      ? const <Widget>[]
      : buildCodeHeaderActions(
          theme: env.theme,
          l10n: env.l10n,
          sheetSurface: sheetSurface,
          isPhone: env.isPhone,
          reduceMotion: env.reduceMotion,
          prominent:
              env.isPhone ||
              env.theme.reducedEffects ||
              _hovered ||
              _focusWithin ||
              _copied ||
              _folded ||
              wrap ||
              _previewSvg,
          isSvg: _isSvg,
          previewSvg: _previewSvg,
          canWrap: env.wrapOverrides != null,
          wrap: wrap,
          folded: _folded,
          onToggleSvg: () => setState(() => _previewSvg = !_previewSvg),
          onToggleWrap: _toggleWrap,
          onToggleFold: () => setState(() => _folded = !_folded),
          onSave: widget.onSave == null
              ? null
              : () => widget.onSave!(_ctrl.resolveFullCode(), _ctrl.language),
          onCopy: _copyCode,
          onCopiedChanged: (v) {
            if (_copied != v && mounted) setState(() => _copied = v);
          },
        );

  @override
  Widget build(BuildContext context) {
    final env = _env,
        theme = env.theme,
        wrap = _effectiveWrap,
        surface = theme.reducedEffects ? theme.codeCardSurface : theme.bgCanvas;
    final headerText = _labelCache.resolve(
      env.l10n,
      language: _ctrl.language,
      lineCount: _closedLines,
      isOpen: _ctrl.isOpen,
      isRtl: env.textDirection == TextDirection.rtl,
    );
    final externalBody = _buildExternalBody(env, wrap);
    Widget codeBody =
        externalBody ??
        CodeBlockRenderSurface(
          key: _renderKey,
          controller: _ctrl,
          config: CodeSurfaceConfig(
            env: env,
            wrap: wrap,
            highlight: CodeHighlightGate.isReady,
            onOverflowChanged: _onOverflowChanged,
          ),
        );
    if (_canScrollX && !_folded && externalBody == null) {
      codeBody = buildCodeHScrollDetector(
        focusNode: _scrollFocusNode ??= FocusNode(
          debugLabel: 'CodeBlockSurfaceHScroll',
        ),
        onScroll: _handleKeyboardHScroll,
        child: codeBody,
      );
    }
    final actions = _buildHeaderActions(env, surface, wrap);
    final Widget framed = theme.reducedEffects
        ? buildMarkdownCardFrame(
            theme,
            surfaceColor: surface,
            children: <Widget>[
              buildArtifactHeaderStrip(
                theme,
                sheetSurface: surface,
                icon: codeLanguageIcon(_ctrl.language),
                fullRadius: _folded,
                label: InkText(
                  headerText,
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkPrimary,
                  singleLine: true,
                  tabularFigures: true,
                ),
                actions: actions,
              ),
              DisclosureReveal(
                open: !_folded,
                reduceMotionOverride: env.reduceMotion,
                child: bistreColumn([
                  const FolioDivider(),
                  codeBody,
                ], max: true),
              ),
            ],
          )
        : DecoratedBox(
            key: const ValueKey<String>('code_block_margin_rule'),
            decoration: BoxDecoration(
              border: BorderDirectional(
                start: BorderSide(color: theme.accentWax, width: 2.0),
              ),
            ),
            child: BistreSpacing.steb(14, 2, 0, 2).pad(
              bistreColumn([
                SelectionContainer.disabled(
                  child: BistreSpacing.only(b: _folded ? 0 : 4).pad(
                    bistreRow([
                      BistreIcon.accent(
                        codeLanguageIcon(_ctrl.language),
                        size: 12,
                      ),
                      const SizedBox(width: 6),
                      InkText(
                        headerText,
                        role: InkTextRole.sectionEyebrow,
                        color: theme.inkMuted,
                        singleLine: true,
                        tabularFigures: true,
                      ).exp,
                      if (actions.isNotEmpty)
                        bistreRow(
                          actions,
                          spacing: isTouchErgonomicsFor(context) ? 10 : 2,
                        ),
                    ], max: true),
                  ),
                ),
                DisclosureReveal(
                  open: !_folded,
                  reduceMotionOverride: env.reduceMotion,
                  child: codeBody,
                ),
              ], max: true),
            ),
          );
    return buildHoverFocusRegion(
      includeFocusSemantics: true,
      onHoverChanged: (v) {
        if (_hovered != v) setState(() => _hovered = v);
      },
      onFocusChanged: (v) {
        if (_focusWithin != v) setState(() => _focusWithin = v);
      },
      child: ContextMenuRegion(
        entriesBuilder: _contextMenuEntries,
        child: framed,
      ),
    );
  }
}
