import 'dart:async';

/// Immutable ownership token for an in-flight thread activation.
class ThreadTransitionToken {
  const ThreadTransitionToken({
    required this.epoch,
    required this.targetThreadId,
  });

  final int epoch;
  final String targetThreadId;
}

/// Immutable token capturing both the thread transition epoch and branch epoch.
class BranchStateToken {
  const BranchStateToken({required this.epoch, required this.branchEpoch});

  final int epoch;
  final int branchEpoch;
}

/// Serializes thread switches, branch invalidations, deletions, and keyed
/// per-thread background draft saves under one monotonic epoch.
class ThreadTransitionCoordinator {
  int _epoch = 0;
  int _branchEpoch = 0;
  String? _pendingTargetThreadId;
  int? _pendingSwitchEpoch;
  final Map<String, Future<void>> _inFlightDraftSaves =
      <String, Future<void>>{};

  /// Current monotonic thread transition epoch.
  int get epoch => _epoch;

  /// Current monotonic branch mutation epoch.
  int get branchEpoch => _branchEpoch;

  /// Target thread ID of the currently pending switch, or `null`.
  String? get pendingTargetThreadId => _pendingTargetThreadId;

  /// Whether a thread switch is currently in flight.
  bool get isSwitching => _pendingTargetThreadId != null;

  /// Snapshot of the current thread and branch epochs.
  BranchStateToken get branchToken =>
      BranchStateToken(epoch: _epoch, branchEpoch: _branchEpoch);

  /// Snapshot of the current branch epoch paired with an optional [epoch] override.
  BranchStateToken branchTokenFor({int? epoch}) =>
      BranchStateToken(epoch: epoch ?? _epoch, branchEpoch: _branchEpoch);

  /// Whether [epoch] still matches the current transition epoch.
  bool isCurrentEpoch(int epoch) => epoch == _epoch;

  /// Whether [token] still owns the active transition epoch.
  bool isCurrentToken(ThreadTransitionToken token) => token.epoch == _epoch;

  /// Whether [token] still matches both thread and branch epochs.
  bool isCurrentBranch(BranchStateToken token) =>
      token.epoch == _epoch && token.branchEpoch == _branchEpoch;

  /// Synchronously claims switch ownership for [threadId] before any `await`.
  ThreadTransitionToken beginSwitch(String threadId) {
    final nextEpoch = ++_epoch;
    _pendingTargetThreadId = threadId;
    _pendingSwitchEpoch = nextEpoch;
    return ThreadTransitionToken(epoch: nextEpoch, targetThreadId: threadId);
  }

  /// Releases switch ownership if [token] is still the pending switch.
  void finishSwitch(ThreadTransitionToken token) {
    if (_pendingSwitchEpoch == token.epoch) {
      _pendingTargetThreadId = null;
      _pendingSwitchEpoch = null;
    }
  }

  /// Invalidates in-flight branch work on the active thread.
  void invalidateBranch() {
    _branchEpoch++;
  }

  /// Cancels in-flight transitions and branch work for a deleted [threadId].
  void cancelForThread(String threadId) {
    _branchEpoch++;
    if (_pendingTargetThreadId == threadId) {
      _epoch++;
      _pendingTargetThreadId = null;
      _pendingSwitchEpoch = null;
    } else if (_pendingTargetThreadId == null) {
      _epoch++;
    }
  }

  /// Cancels all in-flight transitions and branch work (e.g. `clearAllThreads`).
  void cancelAll() {
    _epoch++;
    _branchEpoch++;
    _pendingTargetThreadId = null;
    _pendingSwitchEpoch = null;
  }

  /// Tracks an in-flight draft save for [threadId], serializing overlapping
  /// writes for the same thread ID without blocking switches to other threads.
  Future<void> trackDraftSave(
    String threadId,
    Future<void> Function() persist,
  ) {
    final prev = _inFlightDraftSaves[threadId];
    late final Future<void> tracked;
    Future<void> run() async {
      if (prev != null) await prev;
      try {
        await persist();
      } finally {
        if (identical(_inFlightDraftSaves[threadId], tracked)) {
          unawaited(_inFlightDraftSaves.remove(threadId));
        }
      }
    }

    tracked = run();
    _inFlightDraftSaves[threadId] = tracked;
    return tracked;
  }

  /// Awaits all currently tracked draft saves for [threadId].
  Future<void> awaitDraftSave(String threadId) async {
    while (true) {
      final pending = _inFlightDraftSaves[threadId];
      if (pending == null) return;
      await pending;
    }
  }

  /// Awaits all in-flight per-thread draft saves (used during engine shutdown).
  Future<void> awaitAllDraftSaves() async {
    while (_inFlightDraftSaves.isNotEmpty) {
      await Future.wait<void>(
        List<Future<void>>.of(_inFlightDraftSaves.values),
      );
    }
  }
}
