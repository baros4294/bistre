import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// Pure-core summary projection for [SharedTodoLedgerBar].
final class TodoLedgerSummary {
  const TodoLedgerSummary({
    required this.done,
    required this.total,
    required this.allDone,
    required this.progress,
    required this.headline,
  });

  factory TodoLedgerSummary.fromTodos(List<EngineTodoItemRecord> todos) {
    final active = [
      for (final t in todos)
        if (!t.isCancelled) t,
    ];
    final total = active.isEmpty ? todos.length : active.length;
    final done = active.where((t) => t.isCompleted).length;
    final headline =
        todos.where((t) => t.isInProgress).firstOrNull ??
        todos.where((t) => t.isPending).firstOrNull ??
        todos.last;
    return TodoLedgerSummary(
      done: done,
      total: total,
      allDone: total > 0 && done == total,
      progress: total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0,
      headline: headline,
    );
  }

  final int done, total;
  final bool allDone;
  final double progress;
  final EngineTodoItemRecord headline;
}

/// Routes a proof-link tap by `TodoProofKind`:
/// `node` jumps to the node, `url` opens a web link, `file` opens a local file,
/// and `command` or `note` copies the target text to the clipboard.
Future<void> dispatchTodoProofLink(
  EngineTodoItemRecord todo,
  EngineTodoProofLink link, {
  required Future<void> Function(String threadId, String nodeId) onRevealNode,
  required Future<bool> Function(String url) onOpenWebLink,
  required Future<bool> Function(String path) onOpenFile,
  required Future<void> Function(String text) onCopyText,
  VoidCallback? onCopied,
}) async {
  final target = link.target.trim();
  if (target.isEmpty) return;
  switch (link.kind) {
    case 'node':
      await onRevealNode(todo.threadId, target);
    case 'url':
      await onOpenWebLink(target);
    case 'file':
      await onOpenFile(target);
    default:
      await onCopyText(target);
      onCopied?.call();
  }
}

/// Compact, scannable DAG-anchored Shared Todo Ledger bar mounted above the
/// composer whenever the active branch has todo items.
class SharedTodoLedgerBar extends StatefulWidget {
  const SharedTodoLedgerBar({
    super.key,
    required this.todos,
    this.reduceMotionOverride = false,
    this.onCreateTodo,
    this.onToggleTodo,
    this.onUpdateTodoTitle,
    this.onDeleteTodo,
    this.onOpenProofLink,
  });

  final List<EngineTodoItemRecord> todos;
  final bool reduceMotionOverride;
  final ValueChanged<String>? onCreateTodo;
  final ValueChanged<EngineTodoItemRecord>? onToggleTodo;
  final void Function(EngineTodoItemRecord todo, String newTitle)?
  onUpdateTodoTitle;
  final ValueChanged<EngineTodoItemRecord>? onDeleteTodo;
  final void Function(EngineTodoItemRecord todo, EngineTodoProofLink link)?
  onOpenProofLink;

  @override
  State<SharedTodoLedgerBar> createState() => _SharedTodoLedgerBarState();
}

class _SharedTodoLedgerBarState extends State<SharedTodoLedgerBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _progCtrl = AnimationController(
    vsync: this,
    duration: BistreMotion.progressStep,
    value: 1.0,
  );
  late final TextEditingController _addCtrl = TextEditingController();
  late final FocusNode _addFocus = FocusNode();
  late final TextEditingController _editCtrl = TextEditingController();
  late final FocusNode _editFocus = FocusNode();
  double _fromProg = 0.0, _toProg = 0.0;
  bool _expanded = false, _adding = false;
  String? _editingTodoId;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    if (widget.todos.isNotEmpty) {
      _fromProg = _toProg = TodoLedgerSummary.fromTodos(widget.todos).progress;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_progCtrl.isAnimating && _reduced) {
      _fromProg = _toProg;
      _progCtrl
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant SharedTodoLedgerBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_editingTodoId != null &&
        !widget.todos.any((t) => t.id == _editingTodoId)) {
      _editingTodoId = null;
    }
    if (widget.todos.isEmpty) return;
    final target = TodoLedgerSummary.fromTodos(widget.todos).progress;
    if ((target - _toProg).abs() <= 0.0001) return;
    if (_reduced) {
      _progCtrl
        ..stop()
        ..value = 1.0;
      _fromProg = _toProg = target;
      return;
    }
    _fromProg =
        _fromProg +
        (_toProg - _fromProg) * BistreMotion.easeOut.transform(_progCtrl.value);
    _toProg = target;
    unawaited(_progCtrl.forward(from: 0.0));
  }

  @override
  void dispose() {
    _progCtrl.dispose();
    _addCtrl.dispose();
    _addFocus.dispose();
    _editCtrl.dispose();
    _editFocus.dispose();
    super.dispose();
  }

  void _focusAfterFrame(FocusNode node, bool Function() isActive) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && isActive()) node.requestFocus();
    });
  }

  void _startAdd() {
    setState(() {
      _adding = true;
      _editingTodoId = null;
      _addCtrl.clear();
    });
    _focusAfterFrame(_addFocus, () => _adding);
  }

  void _closeAdd({bool submit = false}) {
    final trimmed = _addCtrl.text.trim();
    _addFocus.unfocus();
    setState(() {
      _adding = false;
      _addCtrl.clear();
    });
    if (submit && trimmed.isNotEmpty) widget.onCreateTodo?.call(trimmed);
  }

  void _startEdit(EngineTodoItemRecord todo) {
    setState(() {
      _editingTodoId = todo.id;
      _adding = false;
      _editCtrl
        ..text = todo.title
        ..selection = TextSelection.collapsed(offset: todo.title.length);
    });
    _focusAfterFrame(_editFocus, () => _editingTodoId == todo.id);
  }

  void _closeEdit([EngineTodoItemRecord? commitTodo]) {
    final trimmed = _editCtrl.text.trim();
    _editFocus.unfocus();
    setState(() => _editingTodoId = null);
    if (commitTodo != null &&
        trimmed.isNotEmpty &&
        trimmed != commitTodo.title) {
      widget.onUpdateTodoTitle?.call(commitTodo, trimmed);
    }
  }

  Widget _rowAction(
    Key key,
    BistreUiIcon icon,
    String label,
    VoidCallback onPressed,
  ) => BistreIconButton(
    key: key,
    icon: icon,
    size: 13,
    dimension: 26,
    semanticsLabel: label,
    onPressed: onPressed,
  );

  Widget _statusGlyph(String status, Color color, {Key? key}) {
    final Widget glyph = switch (status) {
      'completed' || 'pending_header' => BistreUiIcon.check.glyph(13, color),
      'in_progress' => SizedBox.square(
        dimension: 13,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: color.withValues(alpha: 0.20),
          ),
          child: const EdgeInsetsDirectional.all(2.5).pad(bistreDot(color, 6)),
        ).centered,
      ),
      'cancelled' => BistreUiIcon.close.glyph(13, color),
      _ => const EdgeInsetsDirectional.all(2.5).pad(
        SizedBox.square(
          dimension: 8,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: color, width: 1.5),
            ),
          ),
        ),
      ),
    };
    return key == null ? glyph : KeyedSubtree(key: key, child: glyph);
  }

  static BistreUiIcon _proofIcon(String kind) => switch (kind) {
    'node' => BistreUiIcon.branchTree,
    'url' => BistreUiIcon.globe,
    'file' => BistreUiIcon.document,
    'command' => BistreUiIcon.terminal,
    _ => BistreUiIcon.copy,
  };

  Widget _buildProofLinkRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineTodoItemRecord todo,
    EngineTodoProofLink link,
    int index,
  ) {
    final onOpen = widget.onOpenProofLink;
    final label = '${link.kind}: ${link.displayLabel}';
    final icon = _proofIcon(link.kind);
    Widget content(bool hovered) => bistreRow([
      icon.glyph(10, hovered ? theme.accentBrass : theme.inkMuted),
      InkText.caption(
        label,
        color: hovered ? theme.inkPrimary : theme.inkSecondary,
        singleLine: true,
      ).flexible,
    ], spacing: 5);
    if (onOpen == null) return BistreSpacing.symV(1).pad(content(false));
    return BistreInteractive(
      key: ValueKey<String>('todo_proof_${todo.id}_$index'),
      link: link.kind == 'url',
      semanticsLabel: l10n.t(L10nKey.chatTodoLedgerOpenProof, <String, Object>{
        'label': link.displayLabel,
      }),
      onTap: () => onOpen(todo, link),
      builder: (_, hovered, _) => DecoratedBox(
        decoration: BoxDecoration(
          color: hovered ? theme.hoverTint : const Color(0x00000000),
          borderRadius: BistreRadius.control,
        ),
        child: BistreSpacing.xy(4, 2).pad(content(hovered)),
      ),
    );
  }

  Widget _buildInlineInput({
    required Key inputKey,
    required Key confirmKey,
    required Key cancelKey,
    required TextEditingController controller,
    required FocusNode focusNode,
    required String placeholder,
    required String semanticsLabel,
    required VoidCallback onSubmit,
    required VoidCallback onCancel,
    required BistreLocalizationController l10n,
  }) => CallbackShortcuts(
    bindings: <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.escape): onCancel,
    },
    child: bistreRow(
      [
        QuillInput(
          key: inputKey,
          controller: controller,
          focusNode: focusNode,
          placeholder: placeholder,
          semanticsLabel: semanticsLabel,
          compact: true,
          maxLines: 1,
          onSubmitted: onSubmit,
        ).exp,
        _rowAction(confirmKey, BistreUiIcon.check, semanticsLabel, onSubmit),
        _rowAction(
          cancelKey,
          BistreUiIcon.close,
          l10n.t(L10nKey.threadCancel),
          onCancel,
        ),
      ],
      spacing: BistreSpacing.s4,
      max: true,
    ),
  );

  Widget _buildTodoRow(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    EngineTodoItemRecord todo,
  ) {
    final muted = todo.isCompleted || todo.isCancelled;
    final active = todo.isInProgress;
    final editing = _editingTodoId == todo.id;
    final glyphColor = todo.isCompleted
        ? theme.statusOk
        : active
        ? theme.accentBrass
        : theme.inkMuted;
    final glyph = _statusGlyph(
      todo.status,
      glyphColor,
      key: ValueKey<String>('todo_glyph_${todo.id}'),
    );
    final leading = widget.onToggleTodo == null
        ? BistreSpacing.only(t: 2).pad(glyph)
        : BistreIconButton(
            key: ValueKey<String>('todo_toggle_${todo.id}'),
            iconBuilder: (_) => glyph,
            dimension: 26,
            color: glyphColor,
            semanticsLabel: l10n.t(L10nKey.chatTodoLedgerToggleStatus),
            toggled: todo.isCompleted,
            onPressed: () => widget.onToggleTodo!(todo),
          );
    final editLabel = l10n.t(L10nKey.chatTodoLedgerEditTitle);
    final titleSlot = editing
        ? _buildInlineInput(
            inputKey: ValueKey<String>('todo_edit_input_${todo.id}'),
            confirmKey: ValueKey<String>('todo_edit_confirm_${todo.id}'),
            cancelKey: ValueKey<String>('todo_edit_cancel_${todo.id}'),
            controller: _editCtrl,
            focusNode: _editFocus,
            placeholder: editLabel,
            semanticsLabel: editLabel,
            onSubmit: () => _closeEdit(todo),
            onCancel: _closeEdit,
            l10n: l10n,
          )
        : InkText.compact(
            todo.title,
            maxLines: 2,
            color: muted ? theme.inkMuted : theme.inkPrimary,
            fontWeight: active ? FontWeight.w500 : null,
          );
    final details = todo.details.trim();
    final row = bistreRow(
      [
        leading,
        bistreColumn(
          [
            titleSlot,
            if (!editing && details.isNotEmpty)
              InkText.caption(details, color: theme.inkMuted, maxLines: 2),
            if (todo.proofLinks.isNotEmpty)
              bistreVerticalList(
                [
                  for (var i = 0; i < todo.proofLinks.length; i++)
                    _buildProofLinkRow(
                      theme,
                      l10n,
                      todo,
                      todo.proofLinks[i],
                      i,
                    ),
                ],
                key: ValueKey<String>('todo_proof_links_${todo.id}'),
                padding: BistreSpacing.only(t: 2),
              ),
          ],
          spacing: 3,
          start: true,
        ).exp,
        if (!editing && widget.onUpdateTodoTitle != null)
          _rowAction(
            ValueKey<String>('todo_edit_${todo.id}'),
            BistreUiIcon.edit,
            editLabel,
            () => _startEdit(todo),
          ),
        if (!editing && widget.onDeleteTodo != null)
          _rowAction(
            ValueKey<String>('todo_delete_${todo.id}'),
            BistreUiIcon.trash,
            l10n.t(L10nKey.chatTodoLedgerDelete),
            () => widget.onDeleteTodo!(todo),
          ),
      ],
      spacing: BistreSpacing.s4,
      crossAxisAlignment: CrossAxisAlignment.start,
      max: true,
    );
    if (!active) return BistreSpacing.xy(10, 7).pad(row);
    return BistreSpacing.xy(6, 2).pad(
      bistrePanel(
        theme.bgSurface,
        radius: BistreRadius.control,
        padding: BistreSpacing.xy(6, 5),
        child: row,
      ),
    );
  }

  Widget _buildAddFooter(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final addLabel = l10n.t(L10nKey.chatTodoLedgerAdd);
    if (_adding) {
      return BistreSpacing.xy(10, 6).pad(
        _buildInlineInput(
          inputKey: const Key('shared_todo_add_input'),
          confirmKey: const Key('shared_todo_add_confirm'),
          cancelKey: const Key('shared_todo_add_cancel'),
          controller: _addCtrl,
          focusNode: _addFocus,
          placeholder: l10n.t(L10nKey.chatTodoLedgerAddPlaceholder),
          semanticsLabel: addLabel,
          onSubmit: () => _closeAdd(submit: true),
          onCancel: _closeAdd,
          l10n: l10n,
        ),
      );
    }
    return BistreInteractive(
      key: const Key('shared_todo_add_button'),
      semanticsLabel: addLabel,
      onTap: _startAdd,
      builder: (_, hovered, _) => ColoredBox(
        color: hovered ? theme.hoverTint : const Color(0x00000000),
        child: BistreSpacing.xy(12, 7).pad(
          bistreRow(
            [
              BistreUiIcon.plus.glyph(
                13,
                hovered ? theme.inkPrimary : theme.inkMuted,
              ),
              InkText.caption(
                addLabel,
                color: hovered ? theme.inkPrimary : theme.inkSecondary,
                fontWeight: FontWeight.w500,
                singleLine: true,
              ),
            ],
            spacing: BistreSpacing.s8,
            max: true,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final todos = widget.todos;
    if (todos.isEmpty) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final summary = TodoLedgerSummary.fromTodos(todos);
    final allDone = summary.allDone;
    final statusColor = allDone ? theme.statusOk : theme.accentBrass;
    final progressColor = allDone ? theme.statusOk : theme.accentWax;
    final countArgs = <String, Object>{
      'done': summary.done,
      'total': summary.total,
    };
    final availHeight = math.max(
      0.0,
      MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom -
          MediaQuery.paddingOf(context).vertical,
    );
    final listMaxHeight = (availHeight * 0.34).clamp(96.0, 320.0);
    final hairline = folioBorderColor(theme);

    return folioLiftedFrame(
      theme,
      key: const Key('shared_todo_ledger_bar'),
      borderColor: hairline,
      child: bistreColumn([
        BistreInteractive(
          key: const Key('shared_todo_ledger_toggle'),
          semanticsLabel: l10n.t(L10nKey.chatTodoLedgerSemantics, countArgs),
          expanded: _expanded,
          onTap: () => setState(() => _expanded = !_expanded),
          builder: (_, hovered, _) => ColoredBox(
            color: hovered ? theme.hoverTint : const Color(0x00000000),
            child: BistreSpacing.steb(12, 10, 10, 8).pad(
              bistreColumn([
                bistreRow(
                  [
                    _statusGlyph(
                      allDone ? 'completed' : 'pending_header',
                      statusColor,
                      key: const Key('shared_todo_header_glyph'),
                    ),
                    InkText.caption(
                      l10n.t(L10nKey.chatTodoLedgerBadge, countArgs),
                      key: const Key('shared_todo_header_badge'),
                      color: allDone ? theme.statusOk : theme.inkSecondary,
                      fontWeight: FontWeight.w600,
                      singleLine: true,
                      tabularFigures: true,
                    ),
                    if (_expanded)
                      const Spacer()
                    else
                      InkText.compact(
                        summary.headline.title,
                        key: const Key('shared_todo_header_title'),
                        color: theme.inkPrimary,
                        fontWeight: FontWeight.w500,
                        singleLine: true,
                      ).exp,
                    VSyncDisclosureChevron(
                      key: const Key('shared_todo_header_chevron'),
                      open: _expanded,
                      vertical: true,
                      size: 14,
                      color: theme.inkMuted,
                      reduceMotionOverride: widget.reduceMotionOverride,
                    ),
                  ],
                  spacing: BistreSpacing.s8,
                  max: true,
                ),
                const SizedBox(height: 6),
                SizedBox(
                  height: 6,
                  width: double.infinity,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      key: const Key('shared_todo_progress_bar'),
                      painter: TodoProgressPainter(
                        animation: _progCtrl,
                        from: _fromProg,
                        to: _toProg,
                        color: progressColor,
                        trackColor: theme.contextRingTrack,
                        trackBorderColor: hairline,
                        isRtl: Directionality.of(context) == TextDirection.rtl,
                      ),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        ),
        DisclosureReveal(
          open: _expanded,
          reduceMotionOverride: widget.reduceMotionOverride,
          child: bistreColumn([
            const FolioDivider(),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: listMaxHeight),
              child: ScrollEdgeFade.singleChild(
                fadeColor: theme.bgElevated,
                padding: EdgeInsetsDirectional.zero,
                child: bistreColumn([
                  for (var i = 0; i < todos.length; i++) ...[
                    if (i > 0) const FolioDivider(),
                    _buildTodoRow(theme, l10n, todos[i]),
                  ],
                ]),
              ),
            ),
            if (widget.onCreateTodo != null) ...[
              const FolioDivider(),
              _buildAddFooter(theme, l10n),
            ],
          ]),
        ),
      ]),
    );
  }
}

/// Custom painter for the Shared Todo Ledger progress bar (visible for testing).
@visibleForTesting
class TodoProgressPainter extends CustomPainter {
  TodoProgressPainter({
    required this.animation,
    required this.from,
    required this.to,
    required this.color,
    required this.trackColor,
    required this.trackBorderColor,
    required this.isRtl,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final double from, to;
  final Color color, trackColor, trackBorderColor;
  final bool isRtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    const ruleH = 5.5, radius = Radius.circular(ruleH * 0.5);
    final top = (size.height - ruleH) * 0.5;
    final trackRect = Rect.fromLTWH(0, top, size.width, ruleH);
    final trackRRect = RRect.fromRectAndRadius(trackRect, radius);
    canvas.drawRRect(trackRRect, Paint()..color = trackColor);
    canvas.save();
    canvas.clipRRect(trackRRect);
    canvas.drawRect(
      Rect.fromLTWH(0, top, size.width, 1.5),
      Paint()..color = const Color(0x1E1A140F),
    );
    final frac =
        (from + (to - from) * BistreMotion.easeOut.transform(animation.value))
            .clamp(0.0, 1.0);
    if (frac > 0.0) {
      final fillW = math.min(
        size.width,
        math.max(ruleH * 2, size.width * frac),
      );
      final fillRect = Rect.fromLTWH(
        isRtl ? size.width - fillW : 0.0,
        top,
        fillW,
        ruleH,
      );
      final fillRRect = RRect.fromRectAndRadius(fillRect, radius);
      final lit = Color.lerp(color, const Color(0xFFFFF6E5), 0.24) ?? color;
      final deep = Color.lerp(color, const Color(0xFF14100C), 0.20) ?? color;
      canvas.drawRRect(
        fillRRect,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[lit, color, deep],
            stops: const <double>[0.0, 0.45, 1.0],
          ).createShader(fillRect),
      );
      canvas.drawLine(
        Offset(fillRect.left + 2, top + 0.9),
        Offset(fillRect.right - 2, top + 0.9),
        Paint()
          ..color = const Color(0x52FFFBF2)
          ..strokeWidth = 0.85,
      );
    }
    canvas.restore();
    canvas.drawRRect(
      trackRRect.deflate(0.45),
      Paint()
        ..color = trackBorderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9,
    );
  }

  @override
  bool shouldRepaint(TodoProgressPainter old) =>
      old.from != from ||
      old.to != to ||
      old.color != color ||
      old.trackColor != trackColor ||
      old.trackBorderColor != trackBorderColor ||
      old.isRtl != isRtl ||
      old.animation != animation;
}
