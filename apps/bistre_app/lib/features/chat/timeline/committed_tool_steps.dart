import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../feed/plain_preview.dart';
import 'activity_timeline_helpers.dart' show readLineRangeLabel;
import 'tool_timeline_view.dart';

/// What a committed node carries for the feed's tool steps, parsed once per node.
class _StepMeta {
  const _StepMeta({
    this.calls = const <_Call>[],
    this.resultCallId = '',
    this.resultName = '',
    this.isError = false,
    this.riskTier = 'tier0_read_only',
    this.diffText,
    this.checkpointId,
    this.durationMs = 0,
  });

  final List<_Call> calls;
  final String resultCallId, resultName, riskTier;
  final bool isError;
  final String? diffText, checkpointId;
  final int durationMs;

  static const empty = _StepMeta();

  static _StepMeta parse(String? json) {
    if (json == null || json.isEmpty) return empty;
    final Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      return empty;
    }
    if (decoded is! Map<String, Object?>) return empty;
    final calls = <_Call>[
      if (decoded['tool_calls'] case final List<Object?> raw)
        for (final c in raw)
          if (c case {'call_id': final String id, 'name': final String name})
            _Call(
              id,
              name,
              c['arguments_json'] is String
                  ? c['arguments_json']! as String
                  : '',
            ),
    ];
    final r = decoded['tool_result'] is Map<String, Object?>
        ? decoded['tool_result']! as Map<String, Object?>
        : const <String, Object?>{};
    String s(Map<String, Object?> m, String k, [String d = '']) =>
        m[k] is String ? m[k]! as String : d;
    String? opt(Map<String, Object?> m, String k) {
      final v = s(m, k);
      return v.isEmpty ? null : v;
    }

    return _StepMeta(
      calls: calls,
      resultCallId: s(r, 'call_id'),
      resultName: s(r, 'name'),
      isError: r['is_error'] == true,
      riskTier: s(decoded, 'risk_tier', 'tier0_read_only'),
      diffText: opt(decoded, 'diff_text'),
      checkpointId: opt(decoded, 'checkpoint_id'),
      durationMs: decoded['duration_ms'] is int
          ? decoded['duration_ms']! as int
          : 0,
    );
  }
}

class _Call {
  _Call(this.id, this.name, this.argumentsJson);
  final String id, name, argumentsJson;

  /// The arguments as a map, or empty when the model sent something else. Decoded once:
  /// calls are cached per node, and row labels read this on every build.
  late final Map<String, Object?> args = () {
    try {
      final v = jsonDecode(argumentsJson);
      return v is Map<String, Object?> ? v : const <String, Object?>{};
    } on FormatException {
      return const <String, Object?>{};
    }
  }();
}

final Expando<_StepMeta> _stepCache = Expando<_StepMeta>('toolStepMeta');

_StepMeta _metaOf(EngineNode node) =>
    _stepCache[node] ??= _StepMeta.parse(node.providerMetaJson);

/// True for a tool result, or a reply that holds only tool calls (no words).
bool isToolStepNode(EngineNode node) =>
    node.role == 'tool' ||
    (node.role == 'assistant' &&
        node.content.trim().isEmpty &&
        _metaOf(node).calls.isNotEmpty);

Map<String, Object?>? _toolArgsFor(
  List<EngineNode> nodes,
  int index,
  String name,
) {
  final node = nodes[index];
  if (node.role != 'tool') return null;
  final meta = _metaOf(node);
  if (meta.resultName != name || meta.isError) return null;
  return _callFor(nodes, index, meta.resultCallId)?.args;
}

/// The question an `ask_user` tool result holds, or null for any other node.
AskUserQuestion? askUserQuestionOf(List<EngineNode> nodes, int index) {
  final args = _toolArgsFor(nodes, index, 'ask_user');
  final question = args?['question'];
  if (question is! String || question.trim().isEmpty) return null;
  final options = args?['options'];
  return AskUserQuestion(
    question: question.trim(),
    options: [
      if (options is List)
        for (final o in options)
          if (o is String && o.trim().isNotEmpty) o.trim(),
    ],
  );
}

/// The plan summary an `exit_plan_mode` tool result holds, or null for any other node.
PlanApprovalRequest? planApprovalOf(List<EngineNode> nodes, int index) {
  final args = _toolArgsFor(nodes, index, 'exit_plan_mode');
  final summary = args?['summary'];
  if (summary is! String || summary.trim().isEmpty) return null;
  final rawTitle = args?['title'];
  return PlanApprovalRequest(
    title: rawTitle is String && rawTitle.trim().isNotEmpty
        ? rawTitle.trim()
        : null,
    summary: summary.trim(),
  );
}

/// Whether [nodes][index] renders as a standalone interactive card (`ask_user` or `exit_plan_mode`).
bool isStandaloneToolCard(List<EngineNode> nodes, int index) =>
    askUserQuestionOf(nodes, index) != null ||
    planApprovalOf(nodes, index) != null;

bool _isStep(List<EngineNode> nodes, int i) =>
    isToolStepNode(nodes[i]) && !isStandaloneToolCard(nodes, i);

/// One finished row per tool result in the run that starts at [start], each step's
/// thinking ([withThinking]) as its own row before that step's tools, in the order they
/// happened.
List<ToolActivityEntry> committedToolEntries(
  List<EngineNode> nodes,
  int start, {
  bool withThinking = true,
}) {
  final entries = <ToolActivityEntry>[];
  for (var i = start; i < nodes.length && _isStep(nodes, i); i++) {
    final node = nodes[i];
    if (node.role != 'tool') {
      final usage = node.usageMeta;
      if (withThinking && usage != null && usage.hasThinking) {
        final text = usage.thinkingText.trim();
        final firstLine = text.split('\n').first.trim();
        entries.add(
          ToolActivityEntry(
            id: '${node.id}:thinking',
            toolName: kThinkingRow,
            summary: firstLine.length > 120
                ? '${firstLine.substring(0, wholeUnits(firstLine, 120))}…'
                : firstLine,
            status: 'completed',
            outputText: text,
            durationMs: usage.thinkingDurationMs,
            threadId: node.threadId,
          ),
        );
      }
      continue;
    }
    final meta = _metaOf(node);
    final call = _callFor(nodes, i, meta.resultCallId);
    entries.add(
      ToolActivityEntry(
        id: node.id,
        toolName: meta.resultName,
        summary: call == null
            ? meta.resultName
            : _summaryOf(call, diffText: meta.diffText),
        status: meta.isError ? 'failed' : 'completed',
        argumentsJson: call?.argumentsJson ?? '',
        riskTier: meta.riskTier,
        outputText: node.content,
        diffText: meta.diffText,
        checkpointId: meta.checkpointId,
        durationMs: meta.durationMs,
        threadId: node.threadId,
        attachments: node.attachments,
      ),
    );
  }
  return entries;
}

/// The live tool rows still running or waiting: a row whose result is already in [nodes]
/// shows in the feed's checklist instead. Returns [rows] itself when none are.
List<ToolActivityEntry> uncommittedToolRows(
  List<ToolActivityEntry> rows,
  List<EngineNode> nodes,
) {
  if (rows.isEmpty) return rows;
  final done = <String>{
    for (final n in nodes)
      if (n.role == 'tool') _metaOf(n).resultCallId,
  };
  if (!rows.any((e) => done.contains(e.id))) return rows;
  return [
    for (final e in rows)
      if (!done.contains(e.id)) e,
  ];
}

/// The call a tool result answers: the nearest earlier reply that made it.
_Call? _callFor(List<EngineNode> nodes, int index, String callId) {
  for (var i = index - 1; i >= 0; i--) {
    final n = nodes[i];
    if (n.role == 'tool') continue;
    if (n.role != 'assistant') return null;
    for (final c in _metaOf(n).calls) {
      if (c.id == callId) return c;
    }
    return null;
  }
  return null;
}

/// A short row label from the call's own arguments (the target it acted on).
String _summaryOf(_Call call, {String? diffText}) {
  final args = call.args;
  for (final key in const [
    'path',
    'from',
    'pattern',
    'command',
    'url',
    'query',
  ]) {
    final v = args[key];
    if (v is! String || v.trim().isEmpty) continue;
    final base =
        '${call.name} ${clipText(v.trim().replaceAll('\n', ' '), 120)}';
    if (key == 'path') {
      final range = call.name == 'read'
          ? readLineRangeLabel(args)
          : (call.name == 'edit' ||
                call.name == 'fs_multi_edit' ||
                call.name == 'fs_write')
          ? diffLineRangeLabel(diffText)
          : null;
      if (range != null) return '$base $range';
    }
    return base;
  }
  return call.name;
}

/// A question the assistant asked, with optional short answers.
class AskUserQuestion {
  const AskUserQuestion({required this.question, required this.options});
  final String question;
  final List<String> options;
}

/// Switches the active thread to `act` and submits [prompt] once switched.
Future<void> approvePlanAndRun(FolioController ctrl, String prompt) async {
  await ctrl.setActiveThreadMode('act');
  if (ctrl.activeThreadMode == 'act') await ctrl.submitPassage(prompt);
}

Widget _standaloneCard(List<Widget> children) =>
    BistreSpacing.only(b: BistreSpacing.s12).pad(
      FolioSurface(
        tone: FolioTone.elevated,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: BistreSpacing.s8,
          children: children,
        ),
      ),
    );

/// A drafted plan submitted via `exit_plan_mode` awaiting user approval.
class PlanApprovalRequest {
  const PlanApprovalRequest({this.title, required this.summary});
  final String? title;
  final String summary;
}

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
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return _standaloneCard([
      Row(
        spacing: BistreSpacing.s8,
        children: [
          BistreUiIcon.document.glyph(14, theme.accentBrass),
          InkText.label(
            plan.title ?? l10n.t(L10nKey.planApprovalTitle),
            color: theme.inkPrimary,
          ).exp,
          WaxSealBadge(
            label: l10n.t(L10nKey.modePlan),
            status: WaxSealStatus.neutral,
          ),
        ],
      ),
      InkText(plan.summary, color: theme.inkPrimary),
      Wrap(
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        children: [
          EngravedButton(
            key: const ValueKey('plan_approval_approve'),
            label: l10n.t(L10nKey.planApprovalApprove),
            primary: true,
            compact: true,
            onPressed: onApprove,
          ),
          EngravedButton(
            key: const ValueKey('plan_approval_revise'),
            label: l10n.t(L10nKey.planApprovalRevise),
            compact: true,
            onPressed: onRevise,
          ),
        ],
      ),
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
    final answer = onAnswer;
    return _standaloneCard([
      InkText(question.question, color: BistreTheme.of(context).inkPrimary),
      if (question.options.isNotEmpty)
        Wrap(
          spacing: BistreSpacing.s8,
          runSpacing: BistreSpacing.s8,
          children: [
            for (final option in question.options)
              EngravedButton(
                label: option,
                compact: true,
                onPressed: answer == null ? null : () => answer(option),
              ),
          ],
        ),
    ]);
  }
}
