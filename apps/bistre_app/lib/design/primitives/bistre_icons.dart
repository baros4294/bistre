import 'dart:io';

import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_morph_icon.dart';
import 'engraved_icon.dart';
import 'tap_target_expander.dart';

export 'bistre_morph_icon.dart';
export 'tap_target_expander.dart';

/// Bistre's offline-compiled `.vec` UI icons (`assets/icons/ui/*.vec`).
enum BistreUiIcon {
  sidebar('sidebar'),
  newChat('new_chat'),
  plus('plus'),
  pin('pin'),
  pinFilled('pin_filled'),
  search('search'),
  settings('settings'),
  send('send'),
  queue('queue'),
  stop('stop'),
  copy('copy'),
  check('check'),
  reply('reply'),
  refresh('refresh'),
  trash('trash'),
  edit('edit'),
  close('close'),
  arrowBack('arrow_back'),
  chevronStart('chevron_start'),
  chevronEnd('chevron_end'),
  chevronDown('chevron_down'),
  chevronUp('chevron_up'),
  assistant('assistant'),
  sliders('sliders'),
  globe('globe'),
  shield('shield'),
  keyboard('keyboard'),
  sun('sun'),
  moon('moon'),
  systemTheme('system_theme'),
  document('document'),
  key('key'),
  server('server'),
  eye('eye'),
  eyeOff('eye_off'),
  download('download'),
  folder('folder'),
  exportIcon('export'),
  palette('palette'),
  code('code'),
  chat('chat'),
  think('think'),
  terminal('terminal'),
  branchTree('branch_tree'),
  rewind('rewind'),
  paperclip('paperclip'),
  awake('awake'),
  mcpPlug('mcp_plug'),
  tableGrid('table_grid'),
  diagram('diagram'),
  memory('memory'),
  bookOpen('book_open'),
  info('info'),
  wrap('wrap'),
  mic('mic'),
  volume('volume'),
  audioLines('audio_lines'),
  user('user');

  const BistreUiIcon(this.fileStem);
  final String fileStem;

  String get assetPath => 'assets/icons/ui/$fileStem.vec';

  /// Horizontal directional glyphs mirror in RTL so navigation and flow cues match reading order.
  bool get mirrorsInRtl => switch (this) {
    arrowBack || chevronStart || chevronEnd || send || wrap => true,
    volume || sidebar || reply || rewind || exportIcon => true,
    queue || branchTree => true,
    _ => false,
  };

  /// Shorthand for `BistreIcon(this, size: size, color: color)`.
  BistreIcon glyph([double size = 16, Color? color]) =>
      BistreIcon(this, size: size, color: color);
}

/// Renders one of Bistre's bespoke `.vec` UI icons tinted cleanly to the active ink color.
class BistreIcon extends StatelessWidget {
  const BistreIcon(
    this.icon, {
    super.key,
    this.size = 16,
    this.color,
    this.semanticsLabel = '',
  }) : accent = false;

  /// Renders [icon] tinted with `theme.accentBrass` so call sites stay `const`.
  const BistreIcon.accent(
    this.icon, {
    super.key,
    this.size = 16,
    this.semanticsLabel = '',
  }) : color = null,
       accent = true;

  static Widget? optional(
    BistreUiIcon? icon, {
    double size = 16,
    Color? color,
  }) => icon == null ? null : BistreIcon(icon, size: size, color: color);

  final BistreUiIcon icon;
  final double size;
  final Color? color;
  final bool accent;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final glyph = EngravedIcon(
      assetPath: icon.assetPath,
      semanticsLabel: semanticsLabel,
      // Grows with the text size (capped), so icons keep pace with the words beside them.
      size: size * iconScaleOf(context),
      color: color ?? (accent ? theme.accentBrass : theme.inkSecondary),
    );
    if (icon.mirrorsInRtl && Directionality.of(context) == TextDirection.rtl) {
      return Transform.flip(flipX: true, child: glyph);
    }
    return glyph;
  }
}

/// Keyboard-accessible tactile icon button with brass focus ring and subtle hover surface.
class BistreIconButton extends StatefulWidget {
  const BistreIconButton({
    super.key,
    this.icon,
    this.iconBuilder,
    required this.semanticsLabel,
    required this.onPressed,
    this.tooltip,
    this.shortcut,
    this.size = 17,
    this.dimension = 34,
    this.color,
    this.active,
    this.toggled,
    this.expanded,
    this.selected,
    this.focusNode,
    this.deferChrome = false,
    this.morphIcon = false,
    this.activeBackgroundColor,
    this.activeBorderColor,
  }) : assert(icon != null || iconBuilder != null);

  final BistreUiIcon? icon;
  final Widget Function(Color color)? iconBuilder;
  final String semanticsLabel;
  final String? tooltip, shortcut;
  final VoidCallback? onPressed;
  final double size, dimension;
  final Color? color, activeBackgroundColor, activeBorderColor;
  final bool? active, toggled, expanded, selected;
  final FocusNode? focusNode;
  final bool deferChrome, morphIcon;

  @override
  State<BistreIconButton> createState() => _BistreIconButtonState();
}

class _BistreIconButtonState extends State<BistreIconButton> {
  bool _pressed = false;
  late bool _chromePromoted = !widget.deferChrome;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  void _promoteChrome() {
    if (!_chromePromoted) setState(() => _chromePromoted = true);
  }

  @override
  void didUpdateWidget(covariant BistreIconButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.deferChrome && !_chromePromoted) {
      _chromePromoted = true;
    }
  }

  Widget _buildGlyph(Color fg) =>
      (widget.iconBuilder?.call(fg) ??
              (widget.morphIcon
                  ? BistreMorphIcon(widget.icon!, size: widget.size, color: fg)
                  : BistreIcon(widget.icon!, size: widget.size, color: fg)))
          .centered;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = widget.onPressed != null;
    final isActive = widget.active == true;
    final toggled =
        widget.toggled ??
        (widget.expanded == null && widget.selected == null
            ? widget.active
            : null);

    if (!_chromePromoted && !isActive) {
      final baseFg = widget.color ?? theme.inkSecondary;
      final fg = enabled ? baseFg : baseFg.withValues(alpha: baseFg.a * 0.40);
      final glyph = _buildGlyph(fg);
      return TapTargetExpander(
        minSize: minTapTarget,
        child: SizedBox.square(
          dimension: widget.dimension * iconScaleOf(context),
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onEnter: (_) => _promoteChrome(),
            child: Focus(
              focusNode: widget.focusNode,
              canRequestFocus: enabled,
              onFocusChange: (hasFocus) {
                if (hasFocus) _promoteChrome();
              },
              child: Semantics(
                button: true,
                enabled: enabled,
                toggled: toggled,
                expanded: widget.expanded,
                selected: widget.selected,
                excludeSemantics: true,
                label: widget.semanticsLabel,
                onTap: enabled ? widget.onPressed : null,
                child: Listener(
                  onPointerDown: enabled ? (_) => _promoteChrome() : null,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: enabled ? widget.onPressed : null,
                    child: glyph,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    // Taps up to the minimum target land on this button without changing layout (DESIGN §7).
    // Every icon button names itself on hover via `HoverHint`.
    // Keeping `SizedBox.square` outside the hover/press wrappers makes the fixed button a
    // relayout boundary so sibling layout changes never re-lay out its subtree.
    return TapTargetExpander(
      minSize: minTapTarget,
      child: SizedBox.square(
        dimension: widget.dimension * iconScaleOf(context),
        child: HoverHint(
          message: widget.tooltip ?? widget.semanticsLabel,
          shortcut: widget.shortcut,
          child: BistreInteractive(
            enabled: enabled,
            focusNode: widget.focusNode,
            showDefaultFocusRing: false,
            onTap: widget.onPressed,
            semanticsLabel: widget.semanticsLabel,
            toggled: toggled,
            expanded: widget.expanded,
            selected: widget.selected,
            pressScale: 0.96,
            hoverScale: 1.012,
            builder: (context, hovered, focused) {
              final baseFg =
                  widget.color ??
                  (isActive
                      ? theme.accentBrass
                      : hovered || _pressed
                      ? theme.inkPrimary
                      : theme.inkSecondary);
              final fgAlpha = !enabled ? 0.40 : (_pressed ? 0.86 : 1.0);
              final fg = fgAlpha == 1.0
                  ? baseFg
                  : baseFg.withValues(alpha: baseFg.a * fgAlpha);
              final pressBgMul = !enabled ? 0.40 : (_pressed ? 1.45 : 1.0);
              Color scaleBg(Color c) =>
                  c.withValues(alpha: (c.a * pressBgMul).clamp(0.0, 1.0));
              final bg = isActive && widget.activeBackgroundColor != null
                  ? scaleBg(widget.activeBackgroundColor!)
                  : (isActive || hovered || _pressed
                        ? scaleBg(theme.hoverTint)
                        : null);
              final borderColor = focused
                  ? focusRingColor(theme)
                  : theme.reducedEffects && isActive
                  ? (widget.activeBorderColor ?? theme.accentBrass)
                  : theme.reducedEffects && (hovered || _pressed)
                  ? theme.borderControl
                  : null;
              return Listener(
                onPointerDown: enabled ? (_) => _setPressed(true) : null,
                onPointerUp: (_) => _setPressed(false),
                onPointerCancel: (_) => _setPressed(false),
                child: EaseDecoration(
                  decoration: bistreBox(
                    color: bg,
                    borderColor: borderColor,
                    boxShadow: focused ? dualFocusRingShadows(theme) : null,
                  ),
                  child: _buildGlyph(fg),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Standard close/dismiss icon button using [BistreUiIcon.close].
BistreIconButton bistreCloseButton(
  String semanticsLabel,
  VoidCallback? onPressed, {
  Key? key,
  double size = 13,
  double dimension = 28,
}) => BistreIconButton(
  key: key,
  icon: BistreUiIcon.close,
  size: size,
  dimension: dimension,
  semanticsLabel: semanticsLabel,
  onPressed: onPressed,
);

/// Entry describing one offline-compiled AI lab/provider `.vec` mark.
@immutable
class LabIconEntry {
  const LabIconEntry({
    required this.slug,
    required this.displayName,
    this.isMonochromeBrand = false,
  });

  final String slug, displayName;
  final bool isMonochromeBrand;

  String get assetPath => 'assets/icons/labs/$slug.vec';
}

/// Pure offline registry of 42 pre-compiled `.vec` AI lab icons (zero external references).
class LabIconCatalog {
  const LabIconCatalog._();

  static final List<LabIconEntry> all = List<LabIconEntry>.unmodifiable(
    '*openai:OpenAI,gemini:Gemini,google:Google,claude:Claude,'
            '*anthropic:Anthropic,deepseek:DeepSeek,qwen:Qwen,mistral:Mistral,'
            'meta:Meta,*ollama:Ollama,openrouter:OpenRouter,*xai:xAI,*grok:Grok,'
            '*groq:Groq,cohere:Cohere,perplexity:Perplexity,together:Together,'
            'fireworks:Fireworks,huggingface:Hugging Face,azureai:Azure AI,'
            'azure:Azure,bedrock:Bedrock,vertexai:Vertex AI,kimi:Kimi,'
            '*moonshot:Moonshot,zhipu:Zhipu,nvidia:NVIDIA,cloudflare:Cloudflare,'
            '*github:GitHub,*lmstudio:LM Studio,vllm:vLLM,sambanova:SambaNova,'
            'cerebras:Cerebras,*reka:Reka,yi:Yi,minimax:MiniMax,'
            'siliconcloud:SiliconCloud,*vercel:Vercel,deepinfra:DeepInfra,'
            'novita:Novita,*replicate:Replicate,hyperbolic:Hyperbolic'
        .split(',')
        .map((e) {
          final mono = e.startsWith('*');
          final parts = (mono ? e.substring(1) : e).split(':');
          return LabIconEntry(
            slug: parts[0],
            displayName: parts[1],
            isMonochromeBrand: mono,
          );
        }),
  );

  static final Map<String, LabIconEntry> _bySlug = {
    for (final e in all) e.slug: e,
  };

  /// Resolves an opaque local icon slug, provider dialect, provider name, or model ID
  /// to a bundled offline `.vec` entry.
  static LabIconEntry? resolve({
    String? iconSlug,
    String? dialect,
    String? providerName,
    String? modelId,
  }) {
    final s = iconSlug?.trim().toLowerCase() ?? '';
    if (s.isNotEmpty && _bySlug.containsKey(s)) return _bySlug[s];

    final probe = '${modelId ?? ''} ${providerName ?? ''} ${dialect ?? ''}'
        .toLowerCase();
    for (final entry in _probeAliases) {
      if (probe.contains(entry.$1)) return _bySlug[entry.$2];
    }
    if (probe.contains('gpt-') ||
        _oSeries.hasMatch(modelId?.toLowerCase() ?? '')) {
      return _bySlug['openai'];
    }
    return null;
  }

  static final List<(String, String)> _probeAliases =
      'claude,anthropic:claude,gemini,google,deepseek,qwen,mistral,mixtral:mistral,'
              'llama:meta,meta,ollama,openrouter,grok,xai,x.ai:xai,groq,cohere,'
              'command-r:cohere,perplexity,sonar:perplexity,together,fireworks,'
              'hugging:huggingface,kimi,moonshot,zhipu,glm:zhipu,nvidia,bedrock,'
              'vertex:vertexai,azure:azureai,lmstudio,lm studio:lmstudio,vllm,openai'
          .split(',')
          .map((e) {
            final p = e.split(':');
            return (p[0], p.length > 1 ? p[1] : p[0]);
          })
          .toList(growable: false);

  /// An `o1`/`o3`/`o4` model id (optionally after a `vendor/` prefix), never a name that
  /// merely contains those letters ("solo1", "pro3").
  static final RegExp _oSeries = RegExp(r'(?:^|/)o[134](?:$|[-_.])');
}

/// Renders an authentic full-color (or theme-adaptive monochrome brand) AI lab icon,
/// with optional user-provided local `.png`/`.webp` custom image support.
class LabIcon extends StatelessWidget {
  const LabIcon({
    super.key,
    this.iconSlug,
    this.customIconPath,
    this.dialect,
    this.providerName,
    this.modelId,
    this.size = 18,
    this.framed = false,
  });

  final String? iconSlug, customIconPath, dialect, providerName, modelId;
  final double size;
  final bool framed;

  /// Whether a custom icon file exists, checked once per path (never disk I/O on every build).
  static final Map<String, bool> _existsCache = {};

  static bool _customIconExists(String path) {
    if (_existsCache.length > 128) _existsCache.clear();
    return _existsCache.putIfAbsent(path, () => File(path).existsSync());
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final customPath = customIconPath?.trim() ?? '';
    Widget mark;

    if (customPath.isNotEmpty && _customIconExists(customPath)) {
      mark = ClipRRect(
        borderRadius: BistreRadius.tiny,
        // Decoded at the size it is drawn, never the file's full size.
        child: Image.file(
          File(customPath),
          width: size,
          height: size,
          cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).ceil(),
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) =>
              BistreIcon(BistreUiIcon.server, size: size),
        ),
      );
    } else {
      final entry = LabIconCatalog.resolve(
        iconSlug: iconSlug,
        dialect: dialect,
        providerName: providerName,
        modelId: modelId,
      );
      mark = entry != null
          ? EngravedIcon(
              assetPath: entry.assetPath,
              semanticsLabel: entry.displayName,
              size: size,
              // Full-color labs keep native brand colors; monochrome brands adapt to active ink.
              color: entry.isMonochromeBrand ? theme.inkPrimary : null,
            )
          : BistreUiIcon.server.glyph(size, theme.inkSecondary);
    }

    if (!framed) return mark;

    return SizedBox.square(
      dimension: size + 12,
      child: bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.control,
        border: theme.borderHairline,
        child: mark.centered,
      ),
    );
  }
}
