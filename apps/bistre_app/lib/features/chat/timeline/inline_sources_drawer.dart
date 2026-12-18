import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../studio/runs_dock_panel.dart';

/// Accessible keyboard + touch tap surface for borderless activity timeline disclosure rows.
class ActivityRowTap extends StatelessWidget {
  const ActivityRowTap({
    super.key,
    required this.semanticsLabel,
    required this.onPressed,
    required this.child,
    this.toggled,
  });

  final String semanticsLabel;
  final VoidCallback? onPressed;
  final Widget child;
  final bool? toggled;

  @override
  Widget build(BuildContext context) {
    if (onPressed == null) return child;
    return TapTargetExpander(
      minSize: minTapTarget,
      child: Semantics(
        button: true,
        toggled: toggled,
        label: semanticsLabel,
        child: FocusableActionDetector(
          mouseCursor: SystemMouseCursors.click,
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          },
          actions: <Type, Action<Intent>>{
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                onPressed?.call();
                return null;
              },
            ),
          },
          child: DefaultSelectionStyle.merge(
            mouseCursor: MouseCursor.defer,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onPressed,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact expandable `{count} Sources` drawer placed directly beneath an assistant reply
/// when built-in `web_fetch`/`web_search` or provider-native grounding supplied web sources.
class InlineSourcesDrawer extends StatefulWidget {
  const InlineSourcesDrawer({
    super.key,
    required this.sources,
    required this.onOpenLink,
    required this.onCopyLink,
    this.reduceMotionOverride = false,
  });

  final List<EngineGroundingSource> sources;
  final ValueChanged<String> onOpenLink;
  final ValueChanged<String> onCopyLink;
  final bool reduceMotionOverride;

  @override
  State<InlineSourcesDrawer> createState() => _InlineSourcesDrawerState();
}

class _InlineSourcesDrawerState extends State<InlineSourcesDrawer> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    if (widget.sources.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatSourcesDrawerLabel, <String, Object?>{
      'count': widget.sources.length,
    });
    return Padding(
      padding: const EdgeInsetsDirectional.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          EngravedButton(
            label: label,
            semanticsLabel: label,
            compact: true,
            leading: BistreIcon(
              BistreUiIcon.globe,
              size: 12,
              color: theme.accentBrass,
            ),
            onPressed: () => setState(() => _open = !_open),
          ),
          DisclosureReveal(
            open: _open,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < widget.sources.length; i++) ...[
                    if (i > 0) const SizedBox(height: 6),
                    GroundingSourceRow(
                      source: widget.sources[i],
                      citationIndex: i + 1,
                      onOpenLink: () =>
                          widget.onOpenLink(widget.sources[i].url),
                      onCopyLink: () =>
                          widget.onCopyLink(widget.sources[i].url),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
