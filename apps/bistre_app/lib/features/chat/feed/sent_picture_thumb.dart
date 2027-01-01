import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show CriticallyDampedMotionDriver;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import 'folio_message_cards.dart' show middleEllipsis;

export 'sent_attachment_strip.dart'
    show SentAttachmentCard, SentAttachmentStrip;

/// Side of a sent picture's standalone thumbnail, in logical pixels.
const double kSentThumbSide = 96;

/// Longest side a thumbnail is decoded at, in pixels (three times its side, for 3x screens),
/// so a large photo never decodes in full for a tile.
const int kSentThumbDecodePx = 288;

/// Maximum inline attachments rendered directly in a message before collapsing
/// the remainder into a tabular overflow trigger.
const int kMaxInlineMessageAttachments = 4;

const int _kThumbStatCacheLimit = 128;
final Map<String, bool> _kThumbStatCache = <String, bool>{};

bool? _cachedThumbExists(String path) => _kThumbStatCache[path];

void _rememberThumbExists(String path, bool exists) {
  if (_kThumbStatCache.length >= _kThumbStatCacheLimit &&
      !_kThumbStatCache.containsKey(path)) {
    _kThumbStatCache.remove(_kThumbStatCache.keys.first);
  }
  _kThumbStatCache[path] = exists;
}

/// A picture sent with a message, shown as a 1 px hairline-framed
/// recessed plate that opens its lightbox; an unreadable file shows its fallback glyph.
class SentPictureThumb extends StatefulWidget {
  const SentPictureThumb({
    super.key,
    required this.path,
    required this.name,
    required this.onOpen,
    this.reduceMotionOverride = false,
    this.expand = false,
  });

  final String path, name;
  final VoidCallback onOpen;
  final bool reduceMotionOverride;
  final bool expand;

  @override
  State<SentPictureThumb> createState() => _SentPictureThumbState();
}

class _SentPictureThumbState extends State<SentPictureThumb>
    with SingleTickerProviderStateMixin {
  late final CriticallyDampedMotionDriver _hoverDriver =
      CriticallyDampedMotionDriver(
        vsync: this,
        openSpring: BistreMotion.hoverLiftSpring,
        closeSpring: BistreMotion.hoverLiftSpring,
      );
  late final Animation<double> _scaleAnim = Tween<double>(
    begin: 1.0,
    end: 1.03,
  ).animate(_hoverDriver.animation);
  bool? _exists;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _syncPath();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_hoverDriver.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _hoverDriver.snapTo(_hovered && _exists == true ? 1.0 : 0.0);
    }
  }

  @override
  void didUpdateWidget(covariant SentPictureThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _syncPath();
  }

  @override
  void dispose() {
    _hoverDriver.dispose();
    super.dispose();
  }

  void _syncPath() {
    final p = widget.path.trim();
    if (p.isEmpty) {
      _exists = false;
      return;
    }
    _exists = _cachedThumbExists(p);
    unawaited(_probe(p));
  }

  Future<void> _probe(String p) async {
    final ok = (await FileStat.stat(p)).type == FileSystemEntityType.file;
    _rememberThumbExists(p, ok);
    if (mounted && widget.path.trim() == p && _exists != ok) {
      setState(() => _exists = ok);
    }
  }

  void _setHovered(bool inside) {
    if (_hovered == inside) return;
    _hovered = inside;
    final target = inside && _exists == true ? 1.0 : 0.0;
    _hoverDriver.animateTo(
      target,
      reduced: BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final plateFill = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(theme.bgCanvas, lightDepth: 0.04);
    Widget loading() => BistreUiIcon.eye.glyph(20, theme.inkMuted).centered;
    Widget fallback() => BistreUiIcon.eyeOff.glyph(20, theme.inkMuted).centered;
    final Widget body = switch (_exists) {
      false => fallback(),
      null => loading(),
      true => Image(
        image: ResizeImage(
          FileImage(File(widget.path)),
          width: kSentThumbDecodePx,
          height: kSentThumbDecodePx,
          policy: ResizeImagePolicy.fit,
        ),
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        frameBuilder: (_, child, frame, wasSynchronouslyLoaded) =>
            wasSynchronouslyLoaded || frame != null ? child : loading(),
        errorBuilder: (_, _, _) {
          _kThumbStatCache.remove(widget.path.trim());
          return fallback();
        },
      ),
    };
    return BistreInteractive(
      semanticsLabel: widget.name,
      focusBorderRadius: BistreRadius.r10,
      onHoverChanged: _setHovered,
      onTap: widget.onOpen,
      builder: (_, hovered, focused) {
        final active = hovered || focused;
        final border = theme.reducedEffects
            ? theme.borderControl
            : active
            ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.72 : 0.58)
            : theme.borderControl.withValues(alpha: theme.isDark ? 0.50 : 0.42);
        final scaledBody = reduce
            ? body
            : RepaintBoundary(
                child: ScaleTransition(scale: _scaleAnim, child: body),
              );
        final overlay = _exists == true
            ? buildSentPictureCaptionOverlay(
                theme: theme,
                name: widget.name,
                active: active,
                reduce: reduce,
                focused: focused,
                opacity: _hoverDriver.animation,
              )
            : null;
        final content = ColoredBox(
          color: plateFill,
          child: Stack(fit: StackFit.expand, children: [scaledBody, ?overlay]),
        );
        return bistrePanel(
          theme.bgElevated,
          radius: BistreRadius.card,
          border: border,
          padding: const EdgeInsets.all(3),
          boxShadow: folioCardShadows(theme),
          child: ClipRRect(
            borderRadius: const BorderRadius.all(
              Radius.circular(BistreRadius.r10 - 3),
            ),
            child: widget.expand
                ? content
                : SizedBox.square(dimension: kSentThumbSide, child: content),
          ),
        );
      },
    );
  }
}

/// Hover/focus bottom caption scrim for [SentPictureThumb] frames.
Widget? buildSentPictureCaptionOverlay({
  required BistreThemeData theme,
  required String name,
  required bool active,
  required bool reduce,
  required bool focused,
  required Animation<double> opacity,
}) {
  if (name.isEmpty) return null;
  final bg = theme.reducedEffects
      ? theme.bgElevated
      : theme.scrim.withValues(alpha: 0.76);
  final ink = theme.reducedEffects ? theme.inkPrimary : theme.onAccentWax;
  final bar = IgnorePointer(
    child: DecoratedBox(
      key: const ValueKey<String>('sent_picture_caption_scrim'),
      decoration: BoxDecoration(color: bg),
      child: BistreSpacing.xy(8, 5).pad(
        bistreRow(
          [
            Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                middleEllipsis(name),
                color: ink,
                fontWeight: FontWeight.w500,
                singleLine: true,
              ),
            ).exp,
            BistreUiIcon.eye.glyph(11, ink),
          ],
          spacing: 6,
          max: true,
        ),
      ),
    ),
  );
  final child = (reduce || focused)
      ? (active ? bar : null)
      : FadeTransition(opacity: opacity, child: bar);
  return child == null
      ? null
      : PositionedDirectional(start: 0, end: 0, bottom: 0, child: child);
}
