import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/folio_surfaces.dart' show FolioDivider;
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_block_controller.dart';
import 'code_block_header_layout.dart' show resolveCodeActionSpecs;
import 'code_block_interaction.dart'
    show
        CodeBlockRenderSurface,
        buildCodeActionSemanticsOverlay,
        buildCodeContextMenuEntries,
        buildCodeHScrollDetector;
import 'code_wrap_scope.dart';
import 'markdown_code_card.dart'
    show buildHoverFocusRegion, buildMarkdownCardFrame;
import 'markdown_fenced_special_bodies.dart';
import 'render_code_block_surface.dart';

export 'code_block_interaction.dart' show CodeBlockRenderSurface;

/// Unified code block surface serving both open streaming and committed code
/// fences through a single [RenderCodeBlockSurface] with zero widget swaps.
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

class _CodeBlockSurfaceState extends State<CodeBlockSurface>
    with TickerProviderStateMixin {
  CodeBlockController? _ownedController;
  CodeSurfaceEnv? _resolvedEnv;
  late bool _folded = widget.startFolded;
  bool _previewSvg = false, _hovered = false, _focusWithin = false;
  bool _copied = false, _canScrollX = false, _isSvg = false;
  bool _isOpen = false, _headMetaLocked = false;
  int _fenceKey = 0, _headMetaStart = -1, _headMetaEnd = -1;
  LiveTextRope? _headMetaRope;
  String? _headMetaBuf, _headMetaCode, _headMetaLang;
  AnimationController? _foldAnim, _copyAnim;
  Timer? _copiedTimer;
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
    if (oldWidget.startFolded != widget.startFolded) {
      _folded = widget.startFolded;
      _foldAnim?.value = _folded ? 0.0 : 1.0;
    }
    _syncHeadMeta();
  }

  @override
  void dispose() {
    CodeHighlightGate.ready.removeListener(_onHighlightGateChanged);
    _ctrl.removeListener(_onControllerMetaChanged);
    _ownedController?.dispose();
    _foldAnim?.dispose();
    _copyAnim?.dispose();
    _copiedTimer?.cancel();
    _scrollFocusNode?.dispose();
    super.dispose();
  }

  void _onControllerMetaChanged() {
    final prevSvg = _isSvg, prevOpen = _isOpen;
    _isOpen = _ctrl.isOpen;
    _syncHeadMeta();
    if ((prevSvg != _isSvg || prevOpen != _isOpen) && mounted) setState(() {});
  }

  void _syncHeadMeta() {
    final rope = _ctrl.sourceRope, buf = _ctrl.sourceBuffer;
    final lang = _ctrl.language;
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
    final head = _sliceHead64(rope, buf, start, end);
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

  String _sliceHead64(LiveTextRope? rope, String? buf, int start, int end) {
    if (rope != null) {
      final sliceEnd = math.min(end, start + 64);
      return sliceEnd > start ? rope.sliceRange(start, sliceEnd) : '';
    }
    if (buf != null) {
      final base = start.clamp(0, buf.length);
      return buf.substring(
        base,
        math.min(end, base + 64).clamp(base, buf.length),
      );
    }
    final c = _ctrl.code;
    return c.length > 64 ? c.substring(0, 64) : c;
  }

  bool get _effectiveWrap =>
      _env.wrapOverrides?.overrideFor(_fenceKey) ?? _env.wrapByDefault;

  AnimationController _ensureAnim(
    AnimationController? current,
    double initialValue,
    void Function(AnimationController) store,
  ) {
    if (current != null) return current;
    final ctrl =
        AnimationController(
          vsync: this,
          value: initialValue,
          duration: BistreMotion.overlayDuration(context),
        )..addListener(() {
          if (mounted) setState(() {});
        });
    store(ctrl);
    return ctrl;
  }

  void _handleCopy() {
    if (widget.onCopyCode != null) {
      widget.onCopyCode!(_ctrl.resolveFullCode());
    } else {
      widget.onCopy?.call();
    }
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    if (!_env.reduceMotion) {
      unawaited(
        _ensureAnim(_copyAnim, 0.0, (c) => _copyAnim = c).forward(from: 0.0),
      );
    }
    _copiedTimer = Timer(BistreMotion.copiedFeedback, () {
      if (mounted) setState(() => _copied = false);
    });
  }

  void _toggleFold() {
    final nextFolded = !_folded;
    if (_env.reduceMotion) {
      _foldAnim?.value = nextFolded ? 0.0 : 1.0;
      setState(() => _folded = nextFolded);
      return;
    }
    final anim = _ensureAnim(
      _foldAnim,
      _folded ? 0.0 : 1.0,
      (c) => _foldAnim = c,
    );
    setState(() => _folded = nextFolded);
    unawaited(nextFolded ? anim.reverse() : anim.forward());
  }

  void _handleAction(CodeActionKind kind) {
    switch (kind) {
      case CodeActionKind.copy:
        _handleCopy();
      case CodeActionKind.save:
        widget.onSave?.call(_ctrl.resolveFullCode(), _ctrl.language);
      case CodeActionKind.fold:
        _toggleFold();
      case CodeActionKind.wrap:
        _env.wrapOverrides?.set(_fenceKey, !_effectiveWrap);
        if (mounted) setState(() {});
      case CodeActionKind.svgToggle:
        setState(() => _previewSvg = !_previewSvg);
    }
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
      final sign = _env.textDirection == TextDirection.rtl ? -1.0 : 1.0;
      ro.scrollBy(delta * sign * step);
    }
  }

  List<CodeActionSpec> _actionSpecs(
    CodeSurfaceEnv env, {
    bool copied = false,
  }) => resolveCodeActionSpecs(
    env: env,
    isSvg: _isSvg,
    previewSvg: _previewSvg,
    wrap: _effectiveWrap,
    folded: _folded,
    hasSaveAction: widget.onSave != null,
    copied: copied,
  );

  List<ContextMenuEntry> _contextMenuEntries() => buildCodeContextMenuEntries(
    _actionSpecs(_env),
    folded: _folded,
    onAction: _handleAction,
  );

  Widget? _buildExternalBody(CodeSurfaceEnv env, bool wrap) {
    if (_ctrl.isOpen) return null;
    final lang = _ctrl.language;
    final surface = env.theme.codeCardSurface;
    if (_isSvg && _previewSvg) {
      return CodeSvgPreviewSlot(svgSource: _ctrl.resolveFullCode());
    }
    if (isFencedDiffLanguage(lang)) {
      return FencedDiffBody(
        code: _ctrl.resolveFullCode(),
        wrap: wrap,
        surface: surface,
      );
    }
    if (isFencedTerminalLanguage(lang)) {
      if (parseTerminalTranscript(_ctrl.resolveFullCode()) case final bands?) {
        return FencedTerminalBody(bands: bands, wrap: wrap, surface: surface);
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final env = _env;
    final wrap = _effectiveWrap;
    final foldProgress = _foldAnim != null
        ? Curves.easeOutCubic.transform(_foldAnim!.value)
        : (_folded ? 0.0 : 1.0);
    final externalBody = _buildExternalBody(env, wrap);
    final hasExternalBody = externalBody != null;
    final actionsProminent =
        env.isPhone ||
        env.theme.reducedEffects ||
        _hovered ||
        _focusWithin ||
        _copied ||
        _folded ||
        wrap ||
        _previewSvg;

    Widget surface = Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        CodeBlockRenderSurface(
          key: _renderKey,
          controller: _ctrl,
          config: CodeSurfaceConfig(
            env: env,
            wrap: wrap,
            folded: _folded,
            foldProgress: foldProgress,
            foldTurns: 0.5 * (1.0 - foldProgress),
            copied: _copied,
            copyProgress: _copyAnim?.value ?? 1.0,
            isSvg: _isSvg,
            previewSvg: _isSvg && _previewSvg,
            hasExternalBody: hasExternalBody,
            actionsProminent: actionsProminent,
            highlight: CodeHighlightGate.isReady,
            hasSaveAction: widget.onSave != null,
            onAction: _handleAction,
            onOverflowChanged: _onOverflowChanged,
          ),
        ),
        if (!_ctrl.isOpen)
          buildCodeActionSemanticsOverlay(
            env: env,
            specs: _actionSpecs(env, copied: _copied),
            onAction: _handleAction,
          ),
      ],
    );
    if (hasExternalBody && !_folded) {
      surface = buildMarkdownCardFrame(
        env.theme,
        surfaceColor: env.theme.codeCardSurface,
        children: <Widget>[surface, const FolioDivider(), externalBody],
      );
    }
    if (_canScrollX && !_folded && !hasExternalBody) {
      surface = buildCodeHScrollDetector(
        focusNode: _scrollFocusNode ??= FocusNode(
          debugLabel: 'CodeBlockSurfaceHScroll',
        ),
        onScroll: _handleKeyboardHScroll,
        child: surface,
      );
    }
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
        child: surface,
      ),
    );
  }
}
