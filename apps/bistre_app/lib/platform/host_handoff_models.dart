/// Shared data models for host-to-Dart handoffs (shared text, picker recovery,
/// open-thread, and workspace sync reports) without pulling Android MethodChannel
/// bridge code into desktop AOT snapshots.
const int kMaxPendingHostHandoffs = 16;

String _handoffStr(Map<Object?, Object?> m, String key) =>
    (m[key] as String? ?? '').trim();

/// Typed picker kind for an Android [AndroidPendingPickerResult] handoff.
enum AndroidPickerKind {
  file,
  folder,
  save;

  static AndroidPickerKind? tryParse(String raw) => switch (raw.trim()) {
    'file' => file,
    'folder' => folder,
    'save' => save,
    _ => null,
  };
}

/// Typed kind for a unified cold-start or live [HostHandoff].
enum HostHandoffKind {
  sharedText,
  pickerResult,
  openThread;

  static HostHandoffKind? tryParse(String raw) => switch (raw) {
    'sharedText' => sharedText,
    'pickerResult' => pickerResult,
    'openThread' => openThread,
    _ => null,
  };
}

/// Shared typed native-to-Flutter handoff envelope (`id`, `kind`, `payload`).
class HostHandoff {
  const HostHandoff(this.id, this.kind, [this.value = '', this.pickerKind]);

  factory HostHandoff.sharedText(String text, {String id = ''}) =>
      HostHandoff(id, HostHandoffKind.sharedText, text.trim());

  factory HostHandoff.pickerResult({
    required AndroidPickerKind kind,
    required String path,
    String id = '',
  }) => HostHandoff(id, HostHandoffKind.pickerResult, path.trim(), kind);

  factory HostHandoff.openThread(String threadId, {String id = ''}) =>
      HostHandoff(id, HostHandoffKind.openThread, threadId.trim());

  final String id, value;
  final HostHandoffKind kind;
  final AndroidPickerKind? pickerKind;

  String get sharedText => kind == HostHandoffKind.sharedText ? value : '';
  String get threadId => kind == HostHandoffKind.openThread ? value : '';
  AndroidPendingPickerResult? get pickerResult => switch (pickerKind) {
    final pk? when kind == HostHandoffKind.pickerResult && value.isNotEmpty =>
      AndroidPendingPickerResult(
        kind: pk,
        path: value,
        id: id.isEmpty ? null : id,
      ),
    _ => null,
  };

  static HostHandoff? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = _handoffStr(raw, 'id');
    final kind = HostHandoffKind.tryParse(_handoffStr(raw, 'kind'));
    final p = raw['payload'];
    if (id.isEmpty || kind == null || p is! Map<Object?, Object?>) return null;
    if (kind == HostHandoffKind.sharedText) {
      final t = _handoffStr(p, 'text');
      return t.isEmpty ? null : HostHandoff.sharedText(t, id: id);
    }
    if (kind == HostHandoffKind.pickerResult) {
      final r = AndroidPendingPickerResult.tryParse(p);
      return r == null
          ? null
          : HostHandoff.pickerResult(kind: r.kind, path: r.path, id: id);
    }
    return HostHandoff.openThread(_handoffStr(p, 'threadId'), id: id);
  }

  static List<HostHandoff> parseList(Object? raw) => raw is! List<Object?>
      ? const <HostHandoff>[]
      : [for (final item in raw) ?tryParse(item)];
}

/// Typed payload for `onPendingPickerResult` after Android activity recreation.
class AndroidPendingPickerResult {
  const AndroidPendingPickerResult({
    required this.kind,
    required this.path,
    this.id,
  });

  final AndroidPickerKind kind;
  final String path;
  final String? id;

  static AndroidPendingPickerResult? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final k = AndroidPickerKind.tryParse(_handoffStr(raw, 'kind'));
    final p = _handoffStr(raw, 'path');
    final id = _handoffStr(raw, 'id');
    return k == null || p.isEmpty
        ? null
        : AndroidPendingPickerResult(
            kind: k,
            path: p,
            id: id.isEmpty ? null : id,
          );
  }
}

/// One conflict entry inside an [AndroidWorkspaceSyncReport].
class AndroidWorkspaceSyncConflict {
  const AndroidWorkspaceSyncConflict({
    required this.path,
    required this.reason,
  });

  final String path, reason;

  static AndroidWorkspaceSyncConflict? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final p = _handoffStr(raw, 'path');
    final r = _handoffStr(raw, 'reason');
    return p.isEmpty && r.isEmpty
        ? null
        : AndroidWorkspaceSyncConflict(path: p, reason: r);
  }
}

/// Typed payload item for `onWorkspaceSyncResult` emitted by `SafWorkspaceMirror`.
class AndroidWorkspaceSyncReport {
  const AndroidWorkspaceSyncReport({
    required this.ok,
    required this.mirrorPath,
    this.conflicts = const <AndroidWorkspaceSyncConflict>[],
    this.error,
  });

  final bool ok;
  final String mirrorPath;
  final List<AndroidWorkspaceSyncConflict> conflicts;
  final String? error;

  bool get hasIssue =>
      conflicts.isNotEmpty || (error != null && error!.isNotEmpty);

  static AndroidWorkspaceSyncReport? tryParse(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final error = _handoffStr(raw, 'error');
    final conflicts = [
      if (raw['conflicts'] case final List<Object?> xs)
        for (final item in xs) ?AndroidWorkspaceSyncConflict.tryParse(item),
    ];
    return AndroidWorkspaceSyncReport(
      ok: raw['ok'] as bool? ?? (conflicts.isEmpty && error.isEmpty),
      mirrorPath: _handoffStr(raw, 'mirrorPath'),
      conflicts: conflicts,
      error: error.isEmpty ? null : error,
    );
  }

  static List<AndroidWorkspaceSyncReport> parseList(Object? raw) =>
      raw is! List<Object?>
      ? const <AndroidWorkspaceSyncReport>[]
      : [for (final item in raw) ?tryParse(item)];
}
