import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Selected text across [child]'s separate text widgets (paragraphs, list items, code rows)
/// copies with a line break between them; Flutter's default joins them with nothing.
///
/// When [appendOrder] is true (monotonic top-to-bottom children such as streaming code chunks),
/// child selectables are ordered by registration order instead of calling `getTransformTo(null)`
/// across every existing chunk on each append.
class LineSelection extends StatefulWidget {
  const LineSelection({
    super.key,
    required this.child,
    this.appendOrder = false,
    this.slotOrder,
  });

  final Widget child;
  final bool appendOrder;
  final int? slotOrder;

  @override
  State<LineSelection> createState() => _LineSelectionState();
}

class _LineSelectionState extends State<LineSelection> {
  late final _LineJoinDelegate _delegate = _LineJoinDelegate(
    appendOrder: widget.appendOrder,
    slotOrder: widget.slotOrder,
  );

  @override
  void didUpdateWidget(covariant LineSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    _delegate
      ..appendOrder = widget.appendOrder
      ..slotOrder = widget.slotOrder;
  }

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      SelectionContainer(delegate: _delegate, child: widget.child);
}

class _LineJoinDelegate extends StaticSelectionContainerDelegate {
  _LineJoinDelegate({required this.appendOrder, this.slotOrder});

  bool appendOrder;
  int? slotOrder;
  final Map<Selectable, int> _registrationOrder = {};
  int _nextOrder = 0;

  @override
  void add(Selectable selectable) {
    _registrationOrder.putIfAbsent(selectable, () => _nextOrder++);
    super.add(selectable);
  }

  @override
  void remove(Selectable selectable) {
    _registrationOrder.remove(selectable);
    super.remove(selectable);
  }

  @override
  Comparator<Selectable> get compareOrder =>
      appendOrder ? _compareRegistrationOrder : super.compareOrder;

  static int? _slotOrderOf(Selectable selectable) {
    if (selectable case final State<SelectionContainer> state) {
      if (state.widget.delegate case final _LineJoinDelegate delegate) {
        return delegate.slotOrder;
      }
    }
    return null;
  }

  int _compareRegistrationOrder(Selectable a, Selectable b) {
    final sa = _slotOrderOf(a);
    final sb = _slotOrderOf(b);
    if (sa != null && sb != null && sa != sb) return sa.compareTo(sb);
    final oa = _registrationOrder[a];
    final ob = _registrationOrder[b];
    if (oa != null && ob != null) return oa.compareTo(ob);
    return super.compareOrder(a, b);
  }

  @override
  void dispose() {
    _registrationOrder.clear();
    super.dispose();
  }

  @override
  SelectedContent? getSelectedContent() {
    final parts = <String>[
      for (final selectable in selectables)
        if (selectable.getSelectedContent() case final SelectedContent data
            when data.plainText.isNotEmpty)
          data.plainText,
    ];
    if (parts.isEmpty) return null;
    return SelectedContent(plainText: parts.join('\n'));
  }
}
