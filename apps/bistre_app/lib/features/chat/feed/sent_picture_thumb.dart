import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_theme.dart';

/// Side of a sent picture's thumbnail, in logical pixels.
const double kSentThumbSide = 96;

/// Longest side a thumbnail is decoded at, in pixels (three times its side, for 3x screens),
/// so a large photo never decodes in full for a 96 dp tile.
const int kSentThumbDecodePx = 288;

/// A picture sent with a message, shown as a small thumbnail that opens its preview; a file
/// that cannot be read shows its type icon instead.
class SentPictureThumb extends StatefulWidget {
  const SentPictureThumb({
    super.key,
    required this.path,
    required this.name,
    required this.onOpen,
  });

  final String path, name;
  final VoidCallback onOpen;

  @override
  State<SentPictureThumb> createState() => _SentPictureThumbState();
}

class _SentPictureThumbState extends State<SentPictureThumb> {
  bool? _exists;

  @override
  void initState() {
    super.initState();
    _syncPath();
  }

  @override
  void didUpdateWidget(covariant SentPictureThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _syncPath();
  }

  void _syncPath() {
    final p = widget.path.trim();
    if (p.isEmpty) {
      _exists = false;
      return;
    }
    _exists = null;
    unawaited(_probe(p));
  }

  Future<void> _probe(String p) async {
    final stat = await FileStat.stat(p);
    final ok = stat.type == FileSystemEntityType.file;
    if (mounted && widget.path.trim() == p && _exists != ok) {
      setState(() => _exists = ok);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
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
        errorBuilder: (_, _, _) => fallback(),
      ),
    };
    return PressableArea(
      label: widget.name,
      onPressed: widget.onOpen,
      child: ClipRRect(
        borderRadius: BistreRadius.control,
        child: SizedBox.square(
          dimension: kSentThumbSide,
          child: ColoredBox(color: theme.bgElevated, child: body),
        ),
      ),
    );
  }
}
