import 'package:flutter/foundation.dart' show ValueNotifier;

import '../../../../bridge/bistre_engine.dart';

/// Per-thread retry backoff state.
final class ThreadBackoffState {
  const ThreadBackoffState({this.retryAt, this.attempt, this.reasonDetail});

  final DateTime? retryAt;
  final int? attempt;
  final String? reasonDetail;
}

/// Local engine / IPC event-stream connectivity lifecycle.
enum ConnectivityPhase { connected, reconnecting, offline }

/// Per-thread (or global pre-boot) diagnostic banner state.
final class ThreadDiagnosticState {
  const ThreadDiagnosticState({
    required this.key,
    this.detail,
    this.reason,
    this.occurredAt,
  });

  final String key;
  final String? detail, reason;
  final DateTime? occurredAt;

  static final RegExp _diagKeyRe = RegExp(r'\bdiag\.[a-z0-9_.]+\b');
  static final RegExp _detailRe = RegExp(
    r'(\()?diag\.[a-z0-9_.]+(:|\s\()([^\r\n]+)',
  );
  static final RegExp _diagReasonRe = RegExp(r'(?:^|;)reason=([^;]+)');

  static String extractKey(Object error) =>
      _diagKeyRe.firstMatch(error.toString())?.group(0) ??
      'diag.internal.error';

  static String? extractDetail(Object error) {
    final match = _detailRe.firstMatch(error.toString());
    if (match == null) return null;
    final wrapped = match.group(1) != null || match.group(2)!.endsWith('(');
    var raw = match.group(3)!.trim();
    if (wrapped && raw.endsWith(')')) {
      raw = raw.substring(0, raw.length - 1).trim();
    }
    return raw.isEmpty ? null : raw;
  }

  static String? extractReason(String? detail) {
    final raw = _diagReasonRe.firstMatch(detail ?? '')?.group(1)?.trim();
    return (raw == null || raw.isEmpty) ? null : raw;
  }

  factory ThreadDiagnosticState.parse(
    String rawError, {
    String? detail,
    String? reason,
    DateTime? occurredAt,
  }) {
    final key = extractKey(rawError);
    final resolvedDetail = detail ?? extractDetail(rawError);
    return ThreadDiagnosticState(
      key: key,
      detail: resolvedDetail,
      reason: reason ?? extractReason(resolvedDetail),
      occurredAt: occurredAt ?? DateTime.now(),
    );
  }
}

/// Cohesive IPC connectivity, watermark, retry backoff, and scoped diagnostic
/// state with narrow [ValueNotifier] slices for selective UI rebuilds.
mixin SessionDiagnosticsMixin {
  DateTime Function() get sessionClock;
  String? get activeThreadId;
  bool get disposed;
  int get maxEventResubscribes;
  Set<String> get resolvedApprovalKeys;
  void onConnectivityRestored();

  static final RegExp _reRetryMs = RegExp(r'retry_in_ms=(\d+)');
  static final RegExp _reReason = RegExp(r'reason=([^;]+)');
  static final RegExp _reAttempt = RegExp(r'(?:^|;)attempt=(\d+)');

  final Map<String, ThreadDiagnosticState> _diagnosticsByThread =
      <String, ThreadDiagnosticState>{};
  final Map<String, ThreadBackoffState> _backoffByThread =
      <String, ThreadBackoffState>{};
  ThreadDiagnosticState? _globalDiagnostic;
  ThreadDiagnosticState? _settingsDiagnostic;

  bool eventStreamDisconnected = false;
  ConnectivityPhase connectivityPhase = ConnectivityPhase.connected;
  DateTime? reconnectRetryAt, connectivityChangedAt;
  int reconnectAttempt = 0;
  late int eventResubscribesLeft = maxEventResubscribes;
  int? daemonEpoch;
  int lastAppliedEventSeq = -1;

  /// Narrow listenable for IPC connectivity lifecycle transitions.
  final ValueNotifier<int> connectivityRevision = ValueNotifier<int>(0);

  /// Narrow listenable for settings-scoped diagnostic banner changes.
  final ValueNotifier<int> settingsDiagnosticRevision = ValueNotifier<int>(0);

  /// Narrow listenable for per-thread/global diagnostic and backoff changes.
  final ValueNotifier<int> threadDiagnosticRevision = ValueNotifier<int>(0);

  void _bumpDiag(ValueNotifier<int> n) {
    if (!disposed) n.value++;
  }

  /// Returns false for stale or duplicate sequenced events within one epoch.
  bool acceptEventWatermark(BistreEvent event) {
    final epoch = event.daemonEpoch;
    if (epoch != null && epoch != daemonEpoch) {
      daemonEpoch = epoch;
      lastAppliedEventSeq = -1;
      resolvedApprovalKeys.clear();
    }
    final seq = event.eventSeq;
    if (seq != null) {
      if (seq <= lastAppliedEventSeq) return false;
      lastAppliedEventSeq = seq;
    }
    return true;
  }

  void clearDisconnectDiagnostic() {
    final key = _activeDiagnostic?.key;
    if ((key == 'diag.daemon.disconnected' ||
            key == 'diag.daemon.unavailable') &&
        _globalDiagnostic != null) {
      _globalDiagnostic = null;
      _bumpDiag(threadDiagnosticRevision);
    }
  }

  void markEventStreamReconnecting({DateTime? retryAt, int attempt = 1}) {
    connectivityPhase = ConnectivityPhase.reconnecting;
    reconnectRetryAt = retryAt;
    reconnectAttempt = attempt;
    connectivityChangedAt = DateTime.now();
    _bumpDiag(connectivityRevision);
  }

  void markEventStreamDisconnected(String key, {String? detail}) {
    eventStreamDisconnected = true;
    connectivityPhase = ConnectivityPhase.offline;
    reconnectRetryAt = null;
    connectivityChangedAt = DateTime.now();
    setDiagnosticFor(
      null,
      key == 'diag.runtime.not_initialized' ? 'diag.daemon.disconnected' : key,
      detail: detail,
    );
    _bumpDiag(connectivityRevision);
  }

  void markEventStreamRestored() {
    eventStreamDisconnected = false;
    connectivityPhase = ConnectivityPhase.connected;
    reconnectRetryAt = null;
    reconnectAttempt = 0;
    connectivityChangedAt = DateTime.now();
    eventResubscribesLeft = maxEventResubscribes;
    clearDisconnectDiagnostic();
    onConnectivityRestored();
    _bumpDiag(connectivityRevision);
  }

  ThreadDiagnosticState? get _activeDiagnostic => diagnosticFor(activeThreadId);

  ThreadBackoffState? backoffFor(String? threadId) =>
      threadId == null ? null : _backoffByThread[threadId];

  DateTime? get backoffRetryAt => backoffFor(activeThreadId)?.retryAt;
  int? get backoffAttempt => backoffFor(activeThreadId)?.attempt;
  String? get retryReasonDetail => backoffFor(activeThreadId)?.reasonDetail;

  void clearBackoffFor(String? threadId) {
    if (threadId != null && _backoffByThread.remove(threadId) != null) {
      _bumpDiag(threadDiagnosticRevision);
    }
  }

  void recordBackoffFromDetail(String? threadId, String? rawDetail) {
    if (threadId == null || threadId.isEmpty) return;
    final raw = rawDetail ?? '';
    final ms = int.tryParse(_reRetryMs.firstMatch(raw)?.group(1) ?? '');
    if (ms == null) {
      clearBackoffFor(threadId);
      return;
    }
    _backoffByThread[threadId] = ThreadBackoffState(
      retryAt: DateTime.now().add(Duration(milliseconds: ms)),
      attempt: int.tryParse(_reAttempt.firstMatch(raw)?.group(1) ?? ''),
      reasonDetail: _reReason.firstMatch(raw)?.group(1),
    );
    _bumpDiag(threadDiagnosticRevision);
  }

  ThreadDiagnosticState? diagnosticFor(String? threadId) =>
      (threadId != null && threadId.isNotEmpty
          ? _diagnosticsByThread[threadId]
          : null) ??
      _globalDiagnostic;

  ThreadDiagnosticState? get settingsDiagnostic => _settingsDiagnostic;

  void setDiagnosticFor(
    String? threadId,
    String? key, {
    String? detail,
    String? reason,
  }) {
    final hasTid = threadId != null && threadId.isNotEmpty;
    if (key == null) {
      if (hasTid) {
        clearDiagnosticFor(threadId);
      } else if (_globalDiagnostic != null) {
        _globalDiagnostic = null;
        _bumpDiag(threadDiagnosticRevision);
      }
      return;
    }
    final diag = ThreadDiagnosticState.parse(
      key,
      detail: detail,
      reason: reason,
      occurredAt: sessionClock(),
    );
    if (hasTid) {
      _diagnosticsByThread[threadId] = diag;
    } else {
      _globalDiagnostic = diag;
    }
    _bumpDiag(threadDiagnosticRevision);
  }

  void clearDiagnosticFor(String? threadId) {
    final tid = (threadId != null && threadId.isNotEmpty)
        ? threadId
        : activeThreadId;
    var changed = false;
    if (tid != null && _diagnosticsByThread.remove(tid) != null) changed = true;
    if (_globalDiagnostic != null) {
      _globalDiagnostic = null;
      changed = true;
    }
    if (changed) _bumpDiag(threadDiagnosticRevision);
  }

  void setSettingsDiagnostic(String? key, {String? detail, String? reason}) {
    if (key == null) {
      clearSettingsDiagnostic();
      return;
    }
    _settingsDiagnostic = ThreadDiagnosticState.parse(
      key,
      detail: detail,
      reason: reason,
      occurredAt: sessionClock(),
    );
    _bumpDiag(settingsDiagnosticRevision);
  }

  void clearSettingsDiagnostic() {
    if (_settingsDiagnostic == null) return;
    _settingsDiagnostic = null;
    _bumpDiag(settingsDiagnosticRevision);
  }

  DateTime? get lastDiagnosticAt => _activeDiagnostic?.occurredAt;
  String? get lastDiagnosticKey => _activeDiagnostic?.key;
  set lastDiagnosticKey(String? key) {
    final tid = activeThreadId;
    if (key == null) {
      clearDiagnosticFor(tid);
      return;
    }
    final prev = _activeDiagnostic;
    setDiagnosticFor(tid, key, detail: prev?.detail, reason: prev?.reason);
  }

  String? get lastDiagnosticReason => _activeDiagnostic?.reason;
  set lastDiagnosticReason(String? reason) {
    final prev = _activeDiagnostic;
    if (prev == null) return;
    setDiagnosticFor(
      activeThreadId,
      prev.key,
      detail: prev.detail,
      reason: reason,
    );
  }

  void clearDiagnosticsForThread(String threadId) {
    final removedDiag = _diagnosticsByThread.remove(threadId) != null;
    final removedBackoff = _backoffByThread.remove(threadId) != null;
    if (removedDiag || removedBackoff) _bumpDiag(threadDiagnosticRevision);
  }

  void disposeDiagnostics() {
    connectivityRevision.dispose();
    settingsDiagnosticRevision.dispose();
    threadDiagnosticRevision.dispose();
  }
}
