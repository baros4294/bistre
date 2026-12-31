import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';

/// Whether this is a touch-first platform (phone or tablet), where keyboard hints are noise.
bool get isTouchPlatform =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

/// Smallest tap area for a control: 48 dp on touch screens, 40 px with a pointer.
double get minTapTarget => isTouchPlatform ? 48 : 40;

/// Whether [context] uses touch ergonomics (phone/tablet `< 900 dp`, or touch
/// platforms below the wide desktop class `>= 1200 dp`).
bool isTouchErgonomicsFor(BuildContext context) =>
    ViewportLayoutScope.isTouchViewportOf(context) ||
    (isTouchPlatform &&
        ViewportLayoutScope.windowClassOf(context) != BistreWindowClass.large);

/// Ergonomic hit target size for [context]: `48 dp` (`44 dp` compact) on touch
/// viewports and tablets, and `40 px` (`32 px` compact) on desktop pointers.
double minTapTargetFor(BuildContext context, {bool compact = false}) {
  if (isTouchErgonomicsFor(context)) return compact ? 44.0 : 48.0;
  return compact ? 32.0 : 40.0;
}

/// Enforces a real layout hit box matching [minTapTargetFor] (or an explicit
/// [minSize]) so ancestor containers never clip pointer targets.
class AdaptiveTapTarget extends StatelessWidget {
  const AdaptiveTapTarget({
    super.key,
    required this.child,
    this.compact = false,
    this.minSize,
  });

  final Widget child;
  final bool compact;
  final double? minSize;

  @override
  Widget build(BuildContext context) {
    final target = minSize ?? minTapTargetFor(context, compact: compact);
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: target, minHeight: target),
      child: child,
    );
  }
}
