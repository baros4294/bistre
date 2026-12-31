/// Resolves a valid `(baselineId, candidateId)` pair against [runIds].
({String baselineId, String candidateId}) resolveStudioComparePair(
  List<String> runIds, {
  String? baselineId,
  String? candidateId,
}) {
  if (runIds.isEmpty) return (baselineId: '', candidateId: '');
  final resolvedBaseline = baselineId != null && runIds.contains(baselineId)
      ? baselineId
      : runIds.first;
  final fallbackCandidate = runIds.firstWhere(
    (id) => id != resolvedBaseline,
    orElse: () => runIds.first,
  );
  final resolvedCandidate = candidateId != null && runIds.contains(candidateId)
      ? candidateId
      : fallbackCandidate;
  return (baselineId: resolvedBaseline, candidateId: resolvedCandidate);
}

/// Pure immutable selection and comparison state owned by `RunsDockPanel`.
class StudioSelectionState {
  const StudioSelectionState({
    this.selectedRunId,
    this.targetThreadId,
    this.compareOpen = false,
    this.compareBaselineId,
    this.compareCandidateId,
  });

  final String? selectedRunId;
  final String? targetThreadId;
  final bool compareOpen;
  final String? compareBaselineId;
  final String? compareCandidateId;

  /// Resolves the currently inspected run ID against [runs] and [activeThreadId].
  String? resolveInspectedRunId({
    required String? activeThreadId,
    required Iterable<({String id, String threadId})> runs,
  }) {
    final sel = selectedRunId;
    if (sel != null) {
      for (final run in runs) {
        if (run.id == sel) return sel;
      }
    }
    if (activeThreadId == null) return null;
    for (final run in runs) {
      if (run.threadId == activeThreadId) return run.id;
    }
    return null;
  }

  /// Records a user run tap together with the run's owning thread ID.
  StudioSelectionState selectRun({
    required String runId,
    required String threadId,
  }) => StudioSelectionState(
    selectedRunId: runId,
    targetThreadId: threadId.isEmpty ? null : threadId,
    compareOpen: compareOpen,
    compareBaselineId: compareBaselineId,
    compareCandidateId: compareCandidateId,
  );

  /// Reconciles selection when the active thread changes to [activeThreadId].
  ///
  /// Preserves [selectedRunId] when the switch lands on [targetThreadId];
  /// otherwise clears the explicit run selection so the new thread defaults
  /// to its newest run.
  StudioSelectionState reconcileActiveThread(String? activeThreadId) {
    if (activeThreadId != null &&
        selectedRunId != null &&
        targetThreadId == activeThreadId) {
      return StudioSelectionState(
        selectedRunId: selectedRunId,
        compareOpen: compareOpen,
        compareBaselineId: compareBaselineId,
        compareCandidateId: compareCandidateId,
      );
    }
    return StudioSelectionState(
      compareOpen: compareOpen,
      compareBaselineId: compareBaselineId,
      compareCandidateId: compareCandidateId,
    );
  }

  /// Opens comparison for [runId] against [activeRunId] (or the first run).
  StudioSelectionState openCompareFor(
    String runId, {
    required List<String> runIds,
    required String? activeRunId,
  }) {
    if (runIds.isEmpty) {
      return StudioSelectionState(
        selectedRunId: selectedRunId,
        targetThreadId: targetThreadId,
        compareOpen: true,
      );
    }
    final baseline = activeRunId ?? runIds.first;
    final candidate = runId == baseline
        ? runIds.firstWhere((id) => id != baseline, orElse: () => runIds.last)
        : runId;
    return StudioSelectionState(
      selectedRunId: selectedRunId,
      targetThreadId: targetThreadId,
      compareOpen: true,
      compareBaselineId: baseline,
      compareCandidateId: candidate,
    );
  }

  /// Toggles comparison visibility, seeding the baseline when opening.
  StudioSelectionState toggleCompare({required String? activeRunId}) {
    final nextOpen = !compareOpen;
    return StudioSelectionState(
      selectedRunId: selectedRunId,
      targetThreadId: targetThreadId,
      compareOpen: nextOpen,
      compareBaselineId: nextOpen
          ? (compareBaselineId ?? activeRunId)
          : compareBaselineId,
      compareCandidateId: compareCandidateId,
    );
  }

  /// Updates the controlled baseline and candidate comparison pair.
  StudioSelectionState withComparePair({
    required String baselineId,
    required String candidateId,
  }) => StudioSelectionState(
    selectedRunId: selectedRunId,
    targetThreadId: targetThreadId,
    compareOpen: compareOpen,
    compareBaselineId: baselineId,
    compareCandidateId: candidateId,
  );

  /// Resolves the active comparison pair against [runIds].
  ({String baselineId, String candidateId}) resolveComparePair(
    List<String> runIds, {
    String? fallbackBaselineId,
  }) => resolveStudioComparePair(
    runIds,
    baselineId: compareBaselineId ?? fallbackBaselineId,
    candidateId: compareCandidateId,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StudioSelectionState &&
          other.selectedRunId == selectedRunId &&
          other.targetThreadId == targetThreadId &&
          other.compareOpen == compareOpen &&
          other.compareBaselineId == compareBaselineId &&
          other.compareCandidateId == compareCandidateId;

  @override
  int get hashCode => Object.hash(
    selectedRunId,
    targetThreadId,
    compareOpen,
    compareBaselineId,
    compareCandidateId,
  );
}
