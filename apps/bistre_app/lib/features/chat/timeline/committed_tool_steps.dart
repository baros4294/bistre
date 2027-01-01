import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_dropdown.dart';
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
    await ctrl.composerDraftController.submitPassage(
      l10n.t(L10nKey.planApprovalExecutePrompt),
    );
  }
}

Widget _stepCard(BistreThemeData theme, List<Widget> children) =>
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
  bool expand = false,
}) => EngravedButton(
  key: key,
  label: label,
  primary: primary,
  compact: true,
  expand: expand,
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
    final accentInk = Color(
      BistreContrast.ensureContrast(
        t.accentBrass.toARGB32(),
        <int>[t.bgElevated.toARGB32()],
        towardArgb: t.inkPrimary.toARGB32(),
        minRatio: t.reducedEffects ? 7.0 : 4.5,
        minApcaLc: t.reducedEffects ? 75.0 : 60.0,
      ),
    );
    return _stepCard(t, [
      bistreRow(
        [
          BistreUiIcon.document.glyph(14, accentInk),
          InkText.label(
            plan.title ?? l.t(L10nKey.planApprovalTitle),
            color: t.inkPrimary,
          ).exp,
          InkText.caption(
            l.t(L10nKey.modePlan),
            color: accentInk,
            fontWeight: FontWeight.w600,
            singleLine: true,
          ),
        ],
        spacing: 8,
        max: true,
      ),
      const FolioDivider(),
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

/// Threshold above which [AskUserCard] switches from vertical buttons to a searchable dropdown.
const int _kAskUserInlineOptionLimit = 6;

/// The assistant's question in the feed. [onAnswer] is null once it was answered.
class AskUserCard extends StatelessWidget {
  const AskUserCard({super.key, required this.question, this.onAnswer});

  final AskUserQuestion question;
  final ValueChanged<String>? onAnswer;

  @override
  Widget build(BuildContext context) {
    final t = BistreTheme.of(context);
    final l = BistreLocalizations.of(context);
    final options = question.options;
    return _stepCard(t, [
      InkText(question.question, color: t.inkPrimary),
      if (options.isNotEmpty && options.length <= _kAskUserInlineOptionLimit)
        bistreVerticalList(
          [
            for (final o in options)
              _cardBtn(
                o,
                onAnswer == null ? null : () => onAnswer!(o),
                expand: true,
              ),
          ],
          key: const ValueKey<String>('ask_user_options_list'),
          spacing: 6,
          stretch: true,
        )
      else if (options.length > _kAskUserInlineOptionLimit)
        IgnorePointer(
          ignoring: onAnswer == null,
          child: BistreDropdown<String>(
            key: const ValueKey<String>('ask_user_options_dropdown'),
            selected: options.first,
            searchable: true,
            expand: true,
            semanticsLabel: question.question,
            searchPlaceholder: l.t(L10nKey.settingsSearchPlaceholder),
            onSelected: (v) => onAnswer?.call(v),
            options: [
              for (final o in options)
                BistreDropdownOption<String>(value: o, label: o),
            ],
          ),
        ),
    ]);
  }
}
