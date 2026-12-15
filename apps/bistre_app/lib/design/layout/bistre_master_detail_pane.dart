import 'package:flutter/widgets.dart';

import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';

/// Unified desktop side-by-side (`>= BistreBreakpoints.phone`) and mobile 2-step
/// (`< BistreBreakpoints.phone`) master-detail shell.
///
/// Keeps the inactive narrow pane mounted offstage (with focus, semantics, pointer,
/// and tickers muted) so scroll position and active IME state survive window resizes
/// across `720 dp` without skipped-layout `RenderBox` issues or nested `PopScope`s.
class BistreMasterDetailPane extends StatelessWidget {
  const BistreMasterDetailPane({
    super.key,
    required this.masterBuilder,
    required this.detailBuilder,
    required this.showingDetail,
    this.onWideChanged,
    this.desktopRailWidth = 248,
  });

  final Widget Function(BuildContext context, bool wide) masterBuilder;
  final Widget Function(BuildContext context, bool wide) detailBuilder;
  final bool showingDetail;
  final ValueChanged<bool>? onWideChanged;
  final double desktopRailWidth;

  static Widget _mutedOffstage({
    required bool offstage,
    required Widget child,
  }) => FocusScope(
    canRequestFocus: !offstage,
    child: ExcludeFocus(
      excluding: offstage,
      child: ExcludeSemantics(
        excluding: offstage,
        child: IgnorePointer(
          ignoring: offstage,
          child: TickerMode(
            enabled: !offstage,
            child: Offstage(offstage: offstage, child: child),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= BistreBreakpoints.phone;
        onWideChanged?.call(wide);
        final master = masterBuilder(context, wide);
        final detail = detailBuilder(context, wide);
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: textScaledWidth(context, desktopRailWidth),
                child: master,
              ),
              const FolioDivider(vertical: true),
              Expanded(child: detail),
            ],
          );
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            _mutedOffstage(offstage: showingDetail, child: master),
            _mutedOffstage(offstage: !showingDetail, child: detail),
          ],
        );
      },
    );
  }
}
