import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';

/// Top of a partly loaded chat: loads the page before the first message shown,
/// then keeps that message in view so the reader does not lose their place.
class EarlierMessagesButton extends StatefulWidget {
  const EarlierMessagesButton({super.key, required this.controller});

  final FolioController controller;

  @override
  State<EarlierMessagesButton> createState() => _EarlierMessagesButtonState();
}

class _EarlierMessagesButtonState extends State<EarlierMessagesButton> {
  bool _loading = false;

  Future<void> _load() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final anchor = widget.controller.visibleBranchNodes.firstOrNull?.id;
      if (!await widget.controller.historyWindowController.loadEarlierNodes() ||
          anchor == null)
        return;
      widget.controller.revealRequest
        ..value = null
        ..value = anchor;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      BistreSpacing.xy(0, BistreSpacing.s12).pad(
        bistreRow(
          [
            const FolioDivider().exp,
            EngravedButton(
              label: BistreLocalizations.of(context)
                  .t(L10nKey.chatShowEarlierMessages),
              icon: BistreUiIcon.chevronUp,
              compact: true,
              onPressed: _loading ? null : () => unawaited(_load()),
            ),
            const FolioDivider().exp,
          ],
          spacing: BistreSpacing.s12,
          max: true,
        ),
      );
}
