import 'package:flutter/widgets.dart';

import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'tool_timeline_view.dart';

/// Filters live tool rows to exclude call IDs already committed in Rust's projection.
List<ToolActivityEntry> uncommittedToolRows(
  List<ToolActivityEntry> rows,
  Set<String> committedCallIds,
) {
  if (rows.isEmpty || committedCallIds.isEmpty) return rows;
  if (!rows.any((e) => committedCallIds.contains(e.id))) return rows;
  return [
    for (final e in rows)
      if (!committedCallIds.contains(e.id)) e,
  ];
}

/// A question the assistant asked, with optional short answers.
typedef AskUserQuestion = ({String question, List<String> options});

/// A drafted plan submitted via `exit_plan_mode` awaiting user approval.
typedef PlanApprovalRequest = ({String? title, String summary});

/// Switches the active thread to `act` and submits the execution prompt once switched.
Future<void> approvePlanRun(
  FolioController ctrl,
  BistreLocalizationController l10n,
) async {
  await ctrl.threadController.setActiveThreadMode('act');
  if (ctrl.activeThreadMode == 'act') {
    await ctrl.submitPassage(l10n.t(L10nKey.planApprovalExecutePrompt));
  }
}

Widget _editorialCard(BistreThemeData theme, List<Widget> children) =>
    BistreSpacing.only(b: 12).pad(
      bistrePanel(
        theme.bgElevated,
        radius: BistreRadius.card,
        border: theme.reducedEffects
            ? theme.borderControl
            : theme.borderHairline,
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s12),
        child: bistreColumn(children, spacing: 8, max: true),
      ),
    );

Widget _cardBtn(
  String label,
  VoidCallback? onPressed, {
  Key? key,
  bool primary = false,
}) => EngravedButton(
  key: key,
  label: label,
  primary: primary,
  compact: true,
  onPressed: onPressed,
);

/// Standalone interactive plan-approval card. Callbacks are null once answered or streaming.
class PlanApprovalCard extends StatelessWidget {
  const PlanApprovalCard({
    super.key,
    required this.plan,
    this.onApprove,
    this.onRevise,
  });

  final PlanApprovalRequest plan;
  final VoidCallback? onApprove, onRevise;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context), l = BistreLocalizations.of(context);
    return _editorialCard(t, [
      bistreRow(
        [
          BistreUiIcon.document.glyph(14, t.accentBrass),
          InkText.label(
            plan.title ?? l.t(L10nKey.planApprovalTitle),
            color: t.inkPrimary,
          ).exp,
          InkText.caption(
            l.t(L10nKey.modePlan),
            color: t.accentBrass,
            fontWeight: FontWeight.w500,
            singleLine: true,
          ),
        ],
        spacing: 8,
        max: true,
      ),
      InkText(plan.summary, color: t.inkPrimary),
      bistreWrap([
        _cardBtn(
          l.t(L10nKey.planApprovalApprove),
          onApprove,
          key: const ValueKey('plan_approval_approve'),
          primary: true,
        ),
        _cardBtn(
          l.t(L10nKey.planApprovalRevise),
          onRevise,
          key: const ValueKey('plan_approval_revise'),
        ),
      ], spacing: 8),
    ]);
  }
}

/// The assistant's question in the feed. [onAnswer] is null once it was answered.
class AskUserCard extends StatelessWidget {
  const AskUserCard({super.key, required this.question, this.onAnswer});

  final AskUserQuestion question;
  final ValueChanged<String>? onAnswer;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    return _editorialCard(t, [
      InkText(question.question, color: t.inkPrimary),
      if (question.options.isNotEmpty)
        bistreWrap([
          for (final o in question.options)
            _cardBtn(o, onAnswer == null ? null : () => onAnswer!(o)),
        ], spacing: 8),
    ]);
  }
}
