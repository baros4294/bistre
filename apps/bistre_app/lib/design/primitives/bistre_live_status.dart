import 'dart:async';

import 'package:flutter/widgets.dart';

import 'ink_primitives.dart';

/// Pure-Widgets live-region wrapper that announces dynamic status updates to
/// assistive technologies without moving keyboard focus (WCAG 2.2 SC 4.1.3).
///
/// Visual [child] updates immediately on every build while the semantic
/// [announcement] label is optionally debounced and deduplicated.
class BistreLiveStatus extends StatefulWidget {
  const BistreLiveStatus({
    super.key,
    required this.announcement,
    required this.child,
    this.debounce = Duration.zero,
    this.excludeSemantics = true,
  });

  /// Renders styled [InkText] (or [SizedBox.shrink] when [text] is empty)
  /// inside a [BistreLiveStatus] live region.
  factory BistreLiveStatus.text(
    String text, {
    Key? key,
    InkTextRole role = InkTextRole.captionMeta,
    Color? color,
    EdgeInsetsGeometry? padding,
    bool singleLine = false,
    TextAlign? textAlign,
    Duration debounce = Duration.zero,
  }) {
    final child = text.isEmpty
        ? const SizedBox.shrink()
        : InkText(
            text,
            role: role,
            color: color,
            maxLines: singleLine ? 1 : null,
            overflow: singleLine ? TextOverflow.ellipsis : null,
            textAlign: textAlign,
          );
    return BistreLiveStatus(
      key: key,
      announcement: text,
      debounce: debounce,
      child: text.isNotEmpty && padding != null
          ? Padding(padding: padding, child: child)
          : child,
    );
  }

  /// Zero-size screen-reader-only live region mounted as a sibling of visual
  /// and interactive content so status updates announce without wrapping
  /// interactive controls in a live region (WCAG 2.2 SC 4.1.3).
  const BistreLiveStatus.announcer({
    super.key,
    required this.announcement,
    this.debounce = Duration.zero,
  }) : child = const SizedBox.shrink(),
       excludeSemantics = true;

  /// Pairs a zero-size [BistreLiveStatus.announcer] sibling alongside [child]
  /// in a tight vertical [Column] without wrapping [child] in a live region.
  static Widget beside({required String announcement, required Widget child}) =>
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BistreLiveStatus.announcer(announcement: announcement),
          child,
        ],
      );

  /// Canonical debounce interval for dynamic search counts and live voice text.
  static const Duration defaultDebounce = Duration(milliseconds: 300);

  final String announcement;
  final Widget child;
  final Duration debounce;
  final bool excludeSemantics;

  @override
  State<BistreLiveStatus> createState() => _BistreLiveStatusState();
}

class _BistreLiveStatusState extends State<BistreLiveStatus> {
  late String _announced = widget.announcement;
  String? _pending;
  Timer? _timer;

  @override
  void didUpdateWidget(covariant BistreLiveStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.announcement;
    if (next == _announced) return _cancelPending();
    if (widget.debounce <= Duration.zero) {
      _cancelPending();
      _announced = next;
      return;
    }
    if (_pending == next && (_timer?.isActive ?? false)) return;
    _cancelPending();
    _pending = next;
    _timer = Timer(widget.debounce, () {
      final commit = _pending;
      _cancelPending();
      if (mounted && commit != null && commit != _announced) {
        setState(() => _announced = commit);
      }
    });
  }

  void _cancelPending() {
    _timer?.cancel();
    _timer = null;
    _pending = null;
  }

  @override
  void dispose() {
    _cancelPending();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    container: true,
    label: _announced.isEmpty ? null : _announced,
    excludeSemantics: widget.excludeSemantics,
    child: widget.child,
  );
}
