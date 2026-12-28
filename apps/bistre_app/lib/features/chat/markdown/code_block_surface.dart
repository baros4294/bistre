import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/folio_surfaces.dart' show FolioDivider;
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_block_controller.dart';
import 'code_block_header_layout.dart' show CodeSurfaceChromeState;
import 'code_wrap_scope.dart';
import 'markdown_code_card.dart' show buildMarkdownCardFrame;
import 'markdown_fenced_special_bodies.dart';
import 'render_code_block_surface.dart';
import 'streaming_code_block_paint.dart' show StreamingCodeMetrics;

final class _CodeHScrollIntent extends Intent {
  const _CodeHScrollIntent(this.delta);
  final double delta;
}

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
  static const Map<ShortcutActivator, Intent> _hScrollShortcuts = {
    SingleActivator(LogicalKeyboardKey.arrowLeft): _CodeHScrollIntent(-1),
    SingleActivator(LogicalKeyboardKey.arrowRight): _CodeHScrollIntent(1),
    SingleActivator(LogicalKeyboardKey.home): _CodeHScrollIntent(
      double.negativeInfinity,
    ),
    SingleActivator(LogicalKeyboardKey.end): _CodeHScrollIntent(
      double.infinity,
    ),
  };

  CodeBlockController? _ownedController;
  CodeSurfaceEnv? _resolvedEnv;
  late bool _folded = widget.startFolded;
  bool _previewSvg = false;
  bool _hovered = false;
  bool _focusWithin = false;
  bool _copied = false;
  bool _canScrollX = false;
  int _fenceKey = 0;
  bool _isSvg = false;
  bool _isOpen = false;
  LiveTextRope? _headMetaRope;
  String? _headMetaBuf;
  String? _headMetaCode;
  String? _headMetaLang;
  int _headMetaStart = -1;
  int _headMetaEnd = -1;
  bool _headMetaLocked = false;

  AnimationController? _foldAnim;
  AnimationController? _copyAnim;
  Timer? _copiedTimer;
  FocusNode? _scrollFocusNode;
  final GlobalKey _renderKey = GlobalKey();

  CodeBlockController get _ctrl => widget.controller ?? _ownedController!;
  CodeSurfaceEnv get _env => widget.sharedEnv ?? _resolvedEnv!;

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
    if (widget.controller == null) {
      _ownedController = CodeBlockController(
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
    _ctrl.addListener(_onControllerMetaChanged);
    _isOpen = _ctrl.isOpen;
    _syncHeadMeta();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.sharedEnv == null) {
      _resolvedEnv = CodeSurfaceEnv.of(context);
    }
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
        _ownedController ??= CodeBlockController(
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
      _ctrl.addListener(_onControllerMetaChanged);
      _headMetaLocked = false;
      _headMetaRope = null;
      _headMetaBuf = null;
      _headMetaCode = null;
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
    final prevSvg = _isSvg;
    final prevOpen = _isOpen;
    _isOpen = _ctrl.isOpen;
    _syncHeadMeta();
    if ((prevSvg != _isSvg || prevOpen != _isOpen) && mounted) {
      setState(() {});
    }
  }

  void _syncHeadMeta() {
    final rope = _ctrl.sourceRope;
    final buf = _ctrl.sourceBuffer;
    final lang = _ctrl.language;
    final start = _ctrl.codeStart;
    final end = _ctrl.codeEnd;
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
    final String head;
    if (rope != null) {
      final sliceEnd = math.min(end, start + 64);
      head = sliceEnd > start ? rope.sliceRange(start, sliceEnd) : '';
    } else if (buf != null) {
      final base = start.clamp(0, buf.length);
      final sliceEnd = math.min(end, base + 64).clamp(base, buf.length);
      head = buf.substring(base, sliceEnd);
    } else {
      final c = _ctrl.code;
      head = c.length > 64 ? c.substring(0, 64) : c;
    }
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

  bool get _effectiveWrap {
    final env = _env;
    return env.wrapOverrides?.overrideFor(_fenceKey) ?? env.wrapByDefault;
  }

  void _handleCopy() {
    if (widget.onCopyCode != null) {
      widget.onCopyCode!(_ctrl.resolveFullCode());
    } else {
      widget.onCopy?.call();
    }
    _copiedTimer?.cancel();
    if (_env.reduceMotion) {
      setState(() => _copied = true);
    } else {
      final anim = _copyAnim ??=
          AnimationController(
            vsync: this,
            duration: BistreMotion.overlayDuration(context),
          )..addListener(() {
            if (mounted) setState(() {});
          });
      setState(() => _copied = true);
      unawaited(anim.forward(from: 0.0));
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
    final anim = _foldAnim ??=
        AnimationController(
          vsync: this,
          value: _folded ? 0.0 : 1.0,
          duration: BistreMotion.overlayDuration(context),
        )..addListener(() {
          if (mounted) setState(() {});
        });
    setState(() => _folded = nextFolded);
    if (nextFolded) {
      unawaited(anim.reverse());
    } else {
      unawaited(anim.forward());
    }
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

  List<ContextMenuEntry> _contextMenuEntries() {
    final l10n = _env.l10n;
    final wrap = _effectiveWrap;
    final overrides = _env.wrapOverrides;
    return <ContextMenuEntry>[
      ContextMenuEntry(
        label: l10n?.t(L10nKey.chatCodeCopy) ?? 'Copy',
        icon: BistreUiIcon.copy,
        onSelected: _handleCopy,
      ),
      if (overrides != null)
        ContextMenuEntry(
          label: wrap
              ? (l10n?.t(L10nKey.chatCodeNoWrap) ?? 'Disable wrap')
              : (l10n?.t(L10nKey.chatCodeWrap) ?? 'Wrap lines'),
          icon: BistreUiIcon.wrap,
          onSelected: () => _handleAction(CodeActionKind.wrap),
        ),
      ContextMenuEntry(
        label: _folded
            ? (l10n?.t(L10nKey.chatCodeUnfold) ?? 'Unfold')
            : (l10n?.t(L10nKey.chatCodeFold) ?? 'Fold'),
        icon: _folded ? BistreUiIcon.chevronDown : BistreUiIcon.chevronUp,
        onSelected: _toggleFold,
      ),
      if (widget.onSave != null)
        ContextMenuEntry(
          label: l10n?.t(L10nKey.chatCodeSave) ?? 'Save',
          icon: BistreUiIcon.download,
          onSelected: () => _handleAction(CodeActionKind.save),
        ),
    ];
  }

  Widget? _buildExternalBody(CodeSurfaceEnv env, bool wrap) {
    if (_ctrl.isOpen) return null;
    if (_isSvg && _previewSvg) {
      return CodeSvgPreviewSlot(svgSource: _ctrl.resolveFullCode());
    }
    if (isFencedDiffLanguage(_ctrl.language)) {
      return FencedDiffBody(
        code: _ctrl.resolveFullCode(),
        wrap: wrap,
        surface: env.theme.codeCardSurface,
      );
    }
    if (isFencedTerminalLanguage(_ctrl.language)) {
      final bands = parseTerminalTranscript(_ctrl.resolveFullCode());
      if (bands != null) {
        return FencedTerminalBody(
          bands: bands,
          wrap: wrap,
          surface: env.theme.codeCardSurface,
        );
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
    final foldTurns = 0.5 * (1.0 - foldProgress);
    final copyProgress = _copyAnim?.value ?? 1.0;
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

    final renderWidget = CodeBlockRenderSurface(
      key: _renderKey,
      controller: _ctrl,
      env: env,
      wrap: wrap,
      folded: _folded,
      foldProgress: foldProgress,
      foldTurns: foldTurns,
      copied: _copied,
      copyProgress: copyProgress,
      isSvg: _isSvg,
      previewSvg: _isSvg && _previewSvg,
      hasExternalBody: hasExternalBody,
      actionsProminent: actionsProminent,
      highlight: CodeHighlightGate.isReady,
      hasSaveAction: widget.onSave != null,
      onAction: _handleAction,
      onOverflowChanged: _onOverflowChanged,
    );

    Widget surface = Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        renderWidget,
        if (!_ctrl.isOpen) _buildActionSemanticsOverlay(env),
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
      final node = _scrollFocusNode ??= FocusNode(
        debugLabel: 'CodeBlockSurfaceHScroll',
      );
      surface = FocusableActionDetector(
        focusNode: node,
        shortcuts: _hScrollShortcuts,
        actions: <Type, Action<Intent>>{
          _CodeHScrollIntent: CallbackAction<_CodeHScrollIntent>(
            onInvoke: (i) {
              _handleKeyboardHScroll(i.delta);
              return null;
            },
          ),
        },
        child: surface,
      );
    }

    return MouseRegion(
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
          entriesBuilder: _contextMenuEntries,
          child: surface,
        ),
      ),
    );
  }

  Widget _buildActionSemanticsOverlay(CodeSurfaceEnv env) {
    final l10n = env.l10n;
    final actionDim = StreamingCodeMetrics.actionBase * env.iconScale;
    final headerHeight = CodeSurfaceChromeState.measureHeaderHeight(env);
    final actionTop = (headerHeight - actionDim) / 2.0;
    final wrap = _effectiveWrap;
    final svgText = _previewSvg
        ? (l10n?.t(L10nKey.chatSvgSource) ?? 'Source')
        : (l10n?.t(L10nKey.chatSvgPreview) ?? 'Preview');
    Widget target({
      required String label,
      required CodeActionKind kind,
      double? width,
      bool? expanded,
      bool? toggled,
      String? hiddenText,
    }) => Semantics(
      button: true,
      enabled: true,
      label: label,
      expanded: expanded,
      toggled: toggled,
      onTap: () => _handleAction(kind),
      child: AdaptiveTapTarget(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _handleAction(kind),
          child: SizedBox(
            width: width ?? actionDim,
            height: actionDim,
            child: hiddenText == null
                ? null
                : ExcludeSemantics(
                    child: Center(
                      child: Text(
                        hiddenText,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.clip,
                        style: const TextStyle(
                          color: Color(0x00000000),
                          fontSize: 1,
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
    final items = <Widget>[
      if (_isSvg)
        target(
          label: _previewSvg
              ? (l10n?.t(L10nKey.chatSvgSourceHint) ?? 'Source')
              : (l10n?.t(L10nKey.chatSvgPreviewHint) ?? 'Preview'),
          kind: CodeActionKind.svgToggle,
          width: CodeSurfaceChromeState.measureSvgToggleWidth(env, svgText),
          toggled: _previewSvg,
          hiddenText: svgText,
        ),
      if (env.wrapOverrides != null)
        target(
          label: wrap
              ? (l10n?.t(L10nKey.chatCodeNoWrap) ?? 'Disable wrap')
              : (l10n?.t(L10nKey.chatCodeWrap) ?? 'Wrap lines'),
          kind: CodeActionKind.wrap,
          toggled: wrap,
        ),
      target(
        label: _folded
            ? (l10n?.t(L10nKey.chatCodeUnfold) ?? 'Unfold')
            : (l10n?.t(L10nKey.chatCodeFold) ?? 'Fold'),
        kind: CodeActionKind.fold,
        expanded: !_folded,
      ),
      if (widget.onSave != null)
        target(
          label: l10n?.t(L10nKey.chatCodeSave) ?? 'Save',
          kind: CodeActionKind.save,
        ),
      target(
        label: _copied
            ? (l10n?.t(L10nKey.chatActionCopied) ?? 'Copied')
            : (l10n?.t(L10nKey.chatCodeCopy) ?? 'Copy'),
        kind: CodeActionKind.copy,
      ),
    ];
    final children = <Widget>[];
    for (var i = 0; i < items.length; i++) {
      if (i > 0)
        children.add(const SizedBox(width: StreamingCodeMetrics.actionGap));
      children.add(items[i]);
    }
    return PositionedDirectional(
      top: actionTop,
      end: StreamingCodeMetrics.padEnd,
      child: Row(mainAxisSize: MainAxisSize.min, children: children),
    );
  }
}

/// Leaf render widget backing [CodeBlockSurface].
class CodeBlockRenderSurface extends LeafRenderObjectWidget {
  const CodeBlockRenderSurface({
    super.key,
    required this.controller,
    required this.env,
    required this.wrap,
    required this.folded,
    required this.foldProgress,
    required this.foldTurns,
    required this.copied,
    required this.copyProgress,
    required this.isSvg,
    required this.previewSvg,
    this.hasExternalBody = false,
    this.actionsProminent = true,
    this.highlight = true,
    required this.hasSaveAction,
    required this.onAction,
    required this.onOverflowChanged,
  });

  final CodeBlockController controller;
  final CodeSurfaceEnv env;
  final bool wrap,
      folded,
      copied,
      isSvg,
      previewSvg,
      hasExternalBody,
      actionsProminent,
      highlight,
      hasSaveAction;
  final double foldProgress, foldTurns, copyProgress;
  final ValueChanged<CodeActionKind> onAction;
  final ValueChanged<bool> onOverflowChanged;

  @override
  RenderCodeBlockSurface createRenderObject(BuildContext context) =>
      RenderCodeBlockSurface(
        controller: controller,
        env: env,
        wrap: wrap,
        folded: folded,
        foldProgress: foldProgress,
        foldTurns: foldTurns,
        copied: copied,
        copyProgress: copyProgress,
        isSvg: isSvg,
        previewSvg: previewSvg,
        hasExternalBody: hasExternalBody,
        actionsProminent: actionsProminent,
        highlight: highlight,
        hasSaveAction: hasSaveAction,
        onAction: onAction,
        onOverflowChanged: onOverflowChanged,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderCodeBlockSurface renderObject,
  ) => renderObject.updateConfig(
    controller: controller,
    env: env,
    wrap: wrap,
    folded: folded,
    foldProgress: foldProgress,
    foldTurns: foldTurns,
    copied: copied,
    copyProgress: copyProgress,
    isSvg: isSvg,
    previewSvg: previewSvg,
    hasExternalBody: hasExternalBody,
    actionsProminent: actionsProminent,
    highlight: highlight,
    hasSaveAction: hasSaveAction,
    onAction: onAction,
    onOverflowChanged: onOverflowChanged,
  );
}
