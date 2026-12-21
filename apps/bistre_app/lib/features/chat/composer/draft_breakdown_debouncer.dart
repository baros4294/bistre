import 'dart:async';

import '../../shell/controller/folio_controller.dart';
import '../../shell/controller/kv_persistence_helper.dart';

/// Debounces live composer draft text changes by 250 ms before asking core for
/// an updated context breakdown, dropping out-of-order and stale-thread replies.
class DraftBreakdownDebouncer {
  DraftBreakdownDebouncer(this._controller);

  final FolioController _controller;
  Timer? _timer;
  int _seq = 0;
  bool _disposed = false;

  void schedule(String text, {required bool Function() isMounted}) {
    if (_disposed) return;
    _timer?.cancel();
    final seq = ++_seq;
    final threadId = _controller.activeThread?.id;
    _timer = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(
        _controller.nonFatalVoid('draft_context_breakdown', () async {
          final breakdown = await _controller.contextBreakdownWithDraft(text);
          if (_disposed ||
              !isMounted() ||
              seq != _seq ||
              _controller.activeThread?.id != threadId) {
            return;
          }
          _controller.contextBreakdown.value = breakdown;
        }),
      ),
    );
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _seq++;
  }
}
