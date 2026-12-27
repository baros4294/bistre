import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';

/// Read-only view of laid-out code bands exposed to [CodeBlockSelectionDelegate].
abstract interface class CodeBandSelectionHost {
  Size get size;
  bool get hasCodeContent;
  int get totalSelectableChars;
  double get headerHeight;
  double get bodyTopY;
  double get codeLeftX;
  double get scrollOffsetX;
  Matrix4 getTransformTo(RenderObject? ancestor);
  int get bandCount;
  ({TextPainter? painter, String text, double y, double height}) bandAt(
    int index,
  );
  ({TextPainter? painter, String text, double y, double height})?
  get activeLineBand;
  void onSelectionChanged();
}

abstract class _SelectableChangeNotifier extends ChangeNotifier
    implements Selectable {}

/// `Selectable` + `SelectionRegistrant` delegate backing `RenderCodeBlockSurface`
/// so committed code blocks support drag selection, Select All, and Copy with
/// zero `CodeChunkRichText` / `RenderParagraph` allocations.
final class CodeBlockSelectionDelegate extends _SelectableChangeNotifier
    with SelectionRegistrant {
  CodeBlockSelectionDelegate(this._host);

  final CodeBandSelectionHost _host;
  TextSelection? _selection;
  SelectionGeometry _geometry = const SelectionGeometry(
    status: SelectionStatus.none,
    hasContent: true,
  );
  LayerLink? _startHandleLayerLink;
  LayerLink? _endHandleLayerLink;

  LayerLink? get startHandleLayerLink => _startHandleLayerLink;
  LayerLink? get endHandleLayerLink => _endHandleLayerLink;
  TextSelection? get selection => _selection;

  @override
  Size get size => _host.size;

  @override
  int get contentLength => _host.totalSelectableChars;

  @override
  SelectionGeometry get value => _geometry;

  @override
  List<Rect> get boundingBoxes => <Rect>[Offset.zero & _host.size];

  @override
  Matrix4 getTransformTo(RenderObject? ancestor) =>
      _host.getTransformTo(ancestor);

  void syncContentPresence() {
    final has = _host.hasCodeContent;
    if (_geometry.hasContent != has && _selection == null) {
      _setGeometry(
        SelectionGeometry(status: SelectionStatus.none, hasContent: has),
      );
    }
  }

  void clearSelection() {
    if (_selection == null && _geometry.status == SelectionStatus.none) return;
    _selection = null;
    _setGeometry(
      SelectionGeometry(
        status: SelectionStatus.none,
        hasContent: _host.hasCodeContent,
      ),
    );
    _host.onSelectionChanged();
  }

  void _setGeometry(SelectionGeometry next) {
    if (_geometry == next) return;
    _geometry = next;
    notifyListeners();
  }

  List<({TextPainter? painter, String text, double y, double height})>
  _allBands() {
    final list =
        <({TextPainter? painter, String text, double y, double height})>[
          for (var i = 0; i < _host.bandCount; i++) _host.bandAt(i),
        ];
    final active = _host.activeLineBand;
    if (active != null && active.text.isNotEmpty) list.add(active);
    return list;
  }

  int _offsetAtGlobalPoint(Offset globalPosition) {
    final transform = _host.getTransformTo(null);
    final inverted = Matrix4.tryInvert(transform);
    final local = inverted != null
        ? MatrixUtils.transformPoint(inverted, globalPosition)
        : globalPosition;
    final bands = _allBands();
    if (bands.isEmpty) return 0;
    final total = contentLength;
    if (local.dy < _host.bodyTopY) return 0;

    var charCursor = 0;
    for (var i = 0; i < bands.length; i++) {
      final b = bands[i];
      final isLast = i == bands.length - 1;
      if (local.dy <= b.y + b.height || isLast) {
        final painter = b.painter;
        if (painter == null) {
          return local.dx <= _host.codeLeftX
              ? charCursor
              : math.min(total, charCursor + b.text.length);
        }
        final rel = Offset(
          local.dx - _host.codeLeftX + _host.scrollOffsetX,
          (local.dy - b.y).clamp(0.0, math.max(0.0, b.height)),
        );
        final pos = painter.getPositionForOffset(rel);
        return (charCursor + pos.offset).clamp(0, total);
      }
      charCursor += b.text.length + 1; // +1 for newline between bands
    }
    return total;
  }

  SelectionPoint? _selectionPointForOffset(int targetOffset, bool isStart) {
    final bands = _allBands();
    if (bands.isEmpty) return null;
    final clamped = targetOffset.clamp(0, contentLength);
    var charCursor = 0;
    for (var i = 0; i < bands.length; i++) {
      final b = bands[i];
      final end = charCursor + b.text.length;
      if (clamped <= end || i == bands.length - 1) {
        final localOff = (clamped - charCursor).clamp(0, b.text.length);
        final painter = b.painter;
        if (painter == null) {
          return SelectionPoint(
            localPosition: Offset(_host.codeLeftX, b.y + b.height),
            lineHeight: b.height > 0 ? b.height : 18.0,
            handleType: isStart
                ? TextSelectionHandleType.left
                : TextSelectionHandleType.right,
          );
        }
        final caret = painter.getOffsetForCaret(
          TextPosition(offset: localOff),
          Rect.zero,
        );
        final lineH = painter.preferredLineHeight;
        final x = _host.codeLeftX - _host.scrollOffsetX + caret.dx;
        final y = b.y + caret.dy + lineH;
        return SelectionPoint(
          localPosition: Offset(x, y),
          lineHeight: lineH,
          handleType: isStart
              ? TextSelectionHandleType.left
              : TextSelectionHandleType.right,
        );
      }
      charCursor = end + 1;
    }
    return null;
  }

  List<Rect> computeSelectionRects() {
    final sel = _selection;
    if (sel == null || sel.isCollapsed) return const <Rect>[];
    final start = math.min(sel.baseOffset, sel.extentOffset);
    final end = math.max(sel.baseOffset, sel.extentOffset);
    final bands = _allBands();
    final rects = <Rect>[];
    var charCursor = 0;
    for (final b in bands) {
      final bandEnd = charCursor + b.text.length;
      if (end > charCursor && start < bandEnd) {
        final s = math.max(0, start - charCursor);
        final e = math.min(b.text.length, end - charCursor);
        final painter = b.painter;
        if (painter != null && e > s) {
          final boxes = painter.getBoxesForSelection(
            TextSelection(baseOffset: s, extentOffset: e),
          );
          for (final box in boxes) {
            rects.add(
              Rect.fromLTRB(
                _host.codeLeftX - _host.scrollOffsetX + box.left,
                b.y + box.top,
                _host.codeLeftX - _host.scrollOffsetX + box.right,
                b.y + box.bottom,
              ),
            );
          }
        }
      }
      charCursor = bandEnd + 1;
    }
    return rects;
  }

  void _applySelection(TextSelection? next) {
    _selection = next;
    final has = _host.hasCodeContent;
    if (next == null) {
      _setGeometry(
        SelectionGeometry(status: SelectionStatus.none, hasContent: has),
      );
    } else {
      final start = math.min(next.baseOffset, next.extentOffset);
      final end = math.max(next.baseOffset, next.extentOffset);
      _setGeometry(
        SelectionGeometry(
          startSelectionPoint: _selectionPointForOffset(start, true),
          endSelectionPoint: _selectionPointForOffset(end, false),
          selectionRects: computeSelectionRects(),
          status: next.isCollapsed
              ? SelectionStatus.collapsed
              : SelectionStatus.uncollapsed,
          hasContent: has,
        ),
      );
    }
    _host.onSelectionChanged();
  }

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    final total = contentLength;
    switch (event.type) {
      case SelectionEventType.selectAll:
        _applySelection(TextSelection(baseOffset: 0, extentOffset: total));
        return SelectionResult.none;
      case SelectionEventType.clear:
        _applySelection(null);
        return SelectionResult.none;
      case SelectionEventType.startEdgeUpdate:
        final e = event as SelectionEdgeUpdateEvent;
        final off = _offsetAtGlobalPoint(e.globalPosition);
        final extent = _selection?.extentOffset ?? total;
        _applySelection(TextSelection(baseOffset: off, extentOffset: extent));
        return _edgeResult(e.globalPosition);
      case SelectionEventType.endEdgeUpdate:
        final e = event as SelectionEdgeUpdateEvent;
        final off = _offsetAtGlobalPoint(e.globalPosition);
        final base = _selection?.baseOffset ?? 0;
        _applySelection(TextSelection(baseOffset: base, extentOffset: off));
        return _edgeResult(e.globalPosition);
      case SelectionEventType.selectWord:
        final e = event as SelectWordSelectionEvent;
        final off = _offsetAtGlobalPoint(e.globalPosition);
        final full = _fullPlainText();
        var s = off, end = off;
        while (s > 0 && _isWordChar(full.codeUnitAt(s - 1))) {
          s--;
        }
        while (end < full.length && _isWordChar(full.codeUnitAt(end))) {
          end++;
        }
        _applySelection(TextSelection(baseOffset: s, extentOffset: end));
        return SelectionResult.end;
      case SelectionEventType.selectParagraph:
        _applySelection(TextSelection(baseOffset: 0, extentOffset: total));
        return SelectionResult.end;
      case SelectionEventType.granularlyExtendSelection:
      case SelectionEventType.directionallyExtendSelection:
        return SelectionResult.none;
    }
  }

  SelectionResult _edgeResult(Offset globalPos) {
    final transform = _host.getTransformTo(null);
    final inverted = Matrix4.tryInvert(transform);
    final local = inverted != null
        ? MatrixUtils.transformPoint(inverted, globalPos)
        : globalPos;
    if (local.dy < 0) return SelectionResult.previous;
    if (local.dy > _host.size.height) return SelectionResult.next;
    return SelectionResult.end;
  }

  static bool _isWordChar(int cu) =>
      (cu >= 0x30 && cu <= 0x39) ||
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A) ||
      cu == 0x5F;

  String _fullPlainText() {
    final bands = _allBands();
    if (bands.isEmpty) return '';
    if (bands.length == 1) return bands.first.text;
    final buf = StringBuffer();
    for (var i = 0; i < bands.length; i++) {
      if (i > 0) buf.write('\n');
      buf.write(bands[i].text);
    }
    return buf.toString();
  }

  @override
  SelectedContent? getSelectedContent() {
    final sel = _selection;
    if (sel == null || sel.isCollapsed) return null;
    final full = _fullPlainText();
    final start = math
        .min(sel.baseOffset, sel.extentOffset)
        .clamp(0, full.length);
    final end = math
        .max(sel.baseOffset, sel.extentOffset)
        .clamp(0, full.length);
    if (end <= start) return null;
    return SelectedContent(plainText: full.substring(start, end));
  }

  @override
  SelectedContentRange? getSelection() {
    final sel = _selection;
    if (sel == null) return null;
    return SelectedContentRange(
      startOffset: sel.baseOffset,
      endOffset: sel.extentOffset,
    );
  }

  @override
  void pushHandleLayers(LayerLink? startHandle, LayerLink? endHandle) {
    if (_startHandleLayerLink == startHandle &&
        _endHandleLayerLink == endHandle) {
      return;
    }
    _startHandleLayerLink = startHandle;
    _endHandleLayerLink = endHandle;
    _host.onSelectionChanged();
  }
}
