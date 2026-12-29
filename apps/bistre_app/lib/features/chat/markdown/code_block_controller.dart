import 'package:flutter/rendering.dart' show SelectionRegistrar;
import 'package:flutter/widgets.dart';

import '../../../design/layout/formatters.dart' show bidiIsolateRtl;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_decorations.dart' show iconScaleOf;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'code_wrap_scope.dart';

/// Immutable environment snapshot resolved once per `didChangeDependencies` and
/// shared across all `CodeBlockSurface` instances in a `MarkdownStreamingBody`.
final class CodeSurfaceEnv {
  const CodeSurfaceEnv({
    required this.theme,
    required this.l10n,
    required this.textDirection,
    required this.textScaler,
    required this.iconScale,
    required this.dpr,
    required this.boldText,
    required this.defaultStyle,
    required this.wrapByDefault,
    required this.wrapOverrides,
    required this.selectionColor,
    required this.selectionRegistrar,
    required this.reduceMotion,
    this.isPhone = false,
  });

  factory CodeSurfaceEnv.of(
    BuildContext context, {
    TextDirection? textDirectionOverride,
  }) {
    final wrapScope = CodeWrapScope.maybeOf(context);
    final registrar = SelectionContainer.maybeOf(context);
    return CodeSurfaceEnv(
      theme: BistreTheme.of(context),
      l10n: BistreLocalizations.maybeOf(context),
      textDirection: textDirectionOverride ?? Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      iconScale: iconScaleOf(context),
      dpr: MediaQuery.devicePixelRatioOf(context),
      boldText: MediaQuery.maybeBoldTextOf(context) ?? false,
      defaultStyle: DefaultTextStyle.of(context).style,
      wrapByDefault: wrapScope?.wrapByDefault ?? false,
      wrapOverrides: wrapScope?.notifier,
      selectionColor:
          DefaultSelectionStyle.of(context).selectionColor ??
          DefaultSelectionStyle.defaultColor,
      selectionRegistrar: registrar,
      reduceMotion: BistreMotion.shouldReduceMotion(context),
      isPhone: isPhoneWidth(context),
    );
  }

  final BistreThemeData theme;
  final BistreLocalizationController? l10n;
  final TextDirection textDirection;
  final TextScaler textScaler;
  final double iconScale;
  final double dpr;
  final bool boldText;
  final TextStyle defaultStyle;
  final bool wrapByDefault;
  final CodeWrapOverrides? wrapOverrides;
  final Color selectionColor;
  final SelectionRegistrar? selectionRegistrar;
  final bool reduceMotion;
  final bool isPhone;

  CodeSurfaceEnv withTextDirection(TextDirection dir) => dir == textDirection
      ? this
      : CodeSurfaceEnv(
          theme: theme,
          l10n: l10n,
          textDirection: dir,
          textScaler: textScaler,
          iconScale: iconScale,
          dpr: dpr,
          boldText: boldText,
          defaultStyle: defaultStyle,
          wrapByDefault: wrapByDefault,
          wrapOverrides: wrapOverrides,
          selectionColor: selectionColor,
          selectionRegistrar: selectionRegistrar,
          reduceMotion: reduceMotion,
          isPhone: isPhone,
        );

  CodeSurfaceEnv withSelectionRegistrar(SelectionRegistrar? registrar) =>
      registrar == selectionRegistrar
      ? this
      : CodeSurfaceEnv(
          theme: theme,
          l10n: l10n,
          textDirection: textDirection,
          textScaler: textScaler,
          iconScale: iconScale,
          dpr: dpr,
          boldText: boldText,
          defaultStyle: defaultStyle,
          wrapByDefault: wrapByDefault,
          wrapOverrides: wrapOverrides,
          selectionColor: selectionColor,
          selectionRegistrar: registrar,
          reduceMotion: reduceMotion,
          isPhone: isPhone,
        );

  bool sameVisuals(CodeSurfaceEnv other) =>
      theme == other.theme &&
      l10n?.currentCatalog == other.l10n?.currentCatalog &&
      l10n?.textDirection == other.l10n?.textDirection &&
      textDirection == other.textDirection &&
      textScaler == other.textScaler &&
      iconScale == other.iconScale &&
      dpr == other.dpr &&
      boldText == other.boldText &&
      defaultStyle == other.defaultStyle &&
      wrapByDefault == other.wrapByDefault &&
      wrapOverrides == other.wrapOverrides &&
      selectionColor == other.selectionColor &&
      selectionRegistrar == other.selectionRegistrar &&
      reduceMotion == other.reduceMotion &&
      isPhone == other.isPhone;
}

/// Interactive header button kinds rendered directly by `RenderCodeBlockSurface`.
enum CodeActionKind { svgToggle, wrap, fold, save, copy }

/// Single source of truth for code block header actions, semantics overlay, and
/// context menu entries.
typedef CodeActionSpec = ({
  CodeActionKind kind,
  BistreUiIcon icon,
  String label,
  bool active,
  bool? expanded,
  bool? toggled,
  String? text,
});

/// Immutable presentation config passed from `CodeBlockRenderSurface` to
/// `RenderCodeBlockSurface` and `paintCodeBlockSurface`.
final class CodeSurfaceConfig {
  const CodeSurfaceConfig({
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

  CodeSurfaceConfig withEnv(CodeSurfaceEnv nextEnv) => CodeSurfaceConfig(
    env: nextEnv,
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

  ({
    bool styleReset,
    bool layoutChanged,
    bool paintOnlyChanged,
    bool copiedChanged,
  })
  diff(
    CodeSurfaceConfig next, {
    required CodeSurfaceEnv oldEnv,
    required CodeSurfaceEnv nextEnv,
    required bool languageChanged,
  }) {
    final copiedChanged = copied != next.copied;
    final styleReset =
        oldEnv.theme != nextEnv.theme ||
        languageChanged ||
        oldEnv.boldText != nextEnv.boldText ||
        oldEnv.defaultStyle != nextEnv.defaultStyle ||
        highlight != next.highlight;
    final layoutChanged =
        styleReset ||
        wrap != next.wrap ||
        folded != next.folded ||
        (foldProgress - next.foldProgress).abs() > 0.0001 ||
        isSvg != next.isSvg ||
        previewSvg != next.previewSvg ||
        hasExternalBody != next.hasExternalBody ||
        hasSaveAction != next.hasSaveAction ||
        oldEnv.textScaler != nextEnv.textScaler ||
        oldEnv.iconScale != nextEnv.iconScale ||
        oldEnv.l10n?.currentCatalog != nextEnv.l10n?.currentCatalog ||
        oldEnv.textDirection != nextEnv.textDirection;
    final paintOnlyChanged =
        (foldTurns - next.foldTurns).abs() > 0.0001 ||
        copiedChanged ||
        actionsProminent != next.actionsProminent ||
        (copyProgress - next.copyProgress).abs() > 0.0001 ||
        oldEnv.dpr != nextEnv.dpr ||
        oldEnv.selectionColor != nextEnv.selectionColor;
    return (
      styleReset: styleReset,
      layoutChanged: layoutChanged,
      paintOnlyChanged: paintOnlyChanged,
      copiedChanged: copiedChanged,
    );
  }
}

/// Hit-testable and semantically exposed header action button descriptor.
final class CodeActionSlot {
  const CodeActionSlot({
    required this.kind,
    required this.icon,
    required this.label,
    required this.rect,
    this.active = false,
    this.expanded,
    this.toggled,
    this.textLabel,
  });

  final CodeActionKind kind;
  final BistreUiIcon icon;
  final String label;
  final Rect rect;
  final bool active;
  final bool? expanded;
  final bool? toggled;
  final String? textLabel;
}

/// Counts non-trailing-whitespace lines in a code block tail.
int countCodeTailLines(String tail) {
  var trimmedEnd = tail.length;
  while (trimmedEnd > 0 && tail.codeUnitAt(trimmedEnd - 1) <= 0x20) {
    trimmedEnd--;
  }
  if (trimmedEnd == 0) return 0;
  var newlines = 0;
  for (var i = 0; i < trimmedEnd; i++) {
    if (tail.codeUnitAt(i) == 0x0A) newlines++;
  }
  return newlines + 1;
}

/// Caches code-card header labels, keeping a stable language label while open
/// and formatting the exact localized line count once the fence closes.
final class CodeLangLabelCache {
  int _lines = -1;
  String _lang = '';
  bool _isOpen = false;
  bool _isRtl = false;
  bool _isRtlLocale = false;
  BistreLocaleCatalog? _catalog;
  String _label = '';

  String resolve(
    BistreLocalizationController? l10n, {
    required String language,
    required int lineCount,
    required bool isOpen,
    bool isRtl = false,
  }) {
    final isRtlLocale = l10n?.textDirection == TextDirection.rtl;
    final isolateLang = isRtl || isRtlLocale;
    final staleMeta =
        _lang != language ||
        _isOpen != isOpen ||
        _isRtl != isRtl ||
        _isRtlLocale != isRtlLocale ||
        _catalog != l10n?.currentCatalog ||
        _label.isEmpty;
    if (!staleMeta && (isOpen || _lines == lineCount)) return _label;
    _lines = lineCount;
    _lang = language;
    _isOpen = isOpen;
    _isRtl = isRtl;
    _isRtlLocale = isRtlLocale;
    _catalog = l10n?.currentCatalog;
    final langToken = language.isEmpty
        ? (l10n?.t(L10nKey.modeCode) ?? 'Code')
        : (isolateLang && l10n != null ? l10n.isolateLtr(language) : language);
    if (isOpen || l10n == null) return _label = langToken;
    final header = l10n.t(L10nKey.chatCodeHeader, {
      'language': langToken,
      'count': lineCount,
    });
    if (!isRtlLocale || langToken.length >= header.length) {
      return _label = header;
    }
    final open = header.indexOf('(', langToken.length);
    final close = header.lastIndexOf(')');
    if (open < 0 || close <= open + 1) return _label = header;
    return _label =
        '${header.substring(0, open + 1)}'
        '${bidiIsolateRtl(header.substring(open + 1, close))}'
        '${header.substring(close)}';
  }
}

/// Direct `ChangeNotifier` driving a live `CodeBlockSurface` and its
/// `RenderCodeBlockSurface` without rebuilding parent widgets on token appends.
final class CodeBlockController extends ChangeNotifier {
  CodeBlockController({
    required String language,
    String code = '',
    LiveTextRope? sourceRope,
    String? sourceBuffer,
    int codeStart = 0,
    int codeEnd = 0,
    bool isOpen = false,
    CodeSurfaceEnv? env,
  }) : _language = language,
       _code = code,
       _sourceRope = sourceRope,
       _sourceBuffer = sourceBuffer,
       _codeStart = codeStart,
       _codeEnd = codeEnd,
       _isOpen = isOpen,
       _env = env;

  String _language;
  String _code;
  LiveTextRope? _sourceRope;
  String? _sourceBuffer;
  int _codeStart;
  int _codeEnd;
  bool _isOpen;
  CodeSurfaceEnv? _env;

  String get language => _language;
  String get code => _code;
  LiveTextRope? get sourceRope => _sourceRope;
  String? get sourceBuffer => _sourceBuffer;
  int get codeStart => _codeStart;
  int get codeEnd => _codeEnd;
  bool get isOpen => _isOpen;
  CodeSurfaceEnv? get env => _env;

  String resolveFullCode() {
    final rope = _sourceRope;
    if (rope != null) return rope.sliceRange(_codeStart, _codeEnd);
    final buf = _sourceBuffer;
    if (buf != null) {
      final s = _codeStart.clamp(0, buf.length);
      return buf.substring(s, _codeEnd.clamp(s, buf.length));
    }
    return _code;
  }

  /// Updates the live code block snapshot and notifies attached listeners directly.
  void update({
    required String language,
    String code = '',
    LiveTextRope? sourceRope,
    String? sourceBuffer,
    int codeStart = 0,
    int codeEnd = 0,
    required bool isOpen,
    CodeSurfaceEnv? env,
  }) {
    final changed =
        _language != language ||
        _code != code ||
        !identical(_sourceRope, sourceRope) ||
        _sourceBuffer != sourceBuffer ||
        _codeStart != codeStart ||
        _codeEnd != codeEnd ||
        _isOpen != isOpen ||
        (env != null && (_env == null || !_env!.sameVisuals(env)));
    if (!changed) return;
    _language = language;
    _code = code;
    _sourceRope = sourceRope;
    _sourceBuffer = sourceBuffer;
    _codeStart = codeStart;
    _codeEnd = codeEnd;
    _isOpen = isOpen;
    if (env != null) _env = env;
    notifyListeners();
  }

  void updateEnv(CodeSurfaceEnv env) {
    if (_env != null && _env!.sameVisuals(env)) return;
    _env = env;
    notifyListeners();
  }
}
