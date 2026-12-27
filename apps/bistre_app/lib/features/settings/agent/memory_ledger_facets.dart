import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';

/// Filter sentinel values for the vertical searchable memory and pinboard filters.
const String kLedgerFilterAll = 'all';
const String kLedgerFilterPinned = 'pinned';

String memoryScopeFilter(String scope) => 'scope:${scope.trim().toLowerCase()}';
String ledgerTagFilter(String tag) => 'tag:${tag.toLowerCase()}';
String pinnedRoleFilter(String role) => 'role:${role.trim().toLowerCase()}';

bool _isTagChar(int code) =>
    (code >= 0x30 && code <= 0x39) ||
    (code >= 0x41 && code <= 0x5A) ||
    (code >= 0x61 && code <= 0x7A) ||
    code == 0x5F ||
    code == 0x2D;

bool _isAutoNoteKey(String key) {
  if (!key.startsWith('note_')) return false;
  if (key.length <= 5) return false;
  for (var i = 5; i < key.length; i++) {
    final c = key.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return false;
  }
  return true;
}

/// Extracts unique normalized `#tag` and `@entity` tokens from [content], plus
/// an optional semantic prefix category from [key] (ignoring `note_<digits>`).
List<String> extractLedgerTags(String content, {String key = ''}) {
  final out = <String>[];
  final seen = <String>{};
  void add(String raw) {
    final norm = raw.toLowerCase();
    if (norm.length < 2 || !seen.add(norm)) return;
    out.add(norm);
  }

  final len = content.length;
  for (var i = 0; i < len; i++) {
    final ch = content.codeUnitAt(i);
    if (ch != 0x23 && ch != 0x40) continue; // '#' or '@'
    if (i > 0 && _isTagChar(content.codeUnitAt(i - 1))) continue;
    var j = i + 1;
    while (j < len && _isTagChar(content.codeUnitAt(j))) {
      j++;
    }
    if (j > i + 1) {
      add(content.substring(i, j));
      i = j - 1;
    }
  }

  final trimmedKey = key.trim();
  if (trimmedKey.isNotEmpty && !_isAutoNoteKey(trimmedKey)) {
    final sep = trimmedKey.indexOf('_');
    if (sep > 1) {
      add('#${trimmedKey.substring(0, sep)}');
    }
  }
  return out;
}

/// Returns a displayable semantic key label, or `null` for auto-generated keys.
String? displayMemoryKey(String key) {
  final trimmed = key.trim();
  if (trimmed.isEmpty || _isAutoNoteKey(trimmed)) return null;
  return trimmed;
}

/// Tests whether [entry] satisfies [filterValue] from [buildMemoryFilterOptions].
bool matchesMemoryFilter(EngineMemoryEntry entry, String filterValue) {
  if (filterValue == kLedgerFilterAll || filterValue.isEmpty) return true;
  if (filterValue == kLedgerFilterPinned) return entry.pinned;
  if (filterValue.startsWith('scope:')) {
    return entry.scope.trim().toLowerCase() == filterValue.substring(6);
  }
  if (filterValue.startsWith('tag:')) {
    final target = filterValue.substring(4);
    return extractLedgerTags(entry.content, key: entry.key).contains(target);
  }
  return true;
}

/// Builds unlimited vertical searchable dropdown options for [entries]:
/// All, Pinned (if present), distinct scopes, and all extracted `#tags` / `@entities`.
List<BistreDropdownOption<String>> buildMemoryFilterOptions(
  List<EngineMemoryEntry> entries, {
  required String allLabel,
  required String pinnedLabel,
}) {
  final options = <BistreDropdownOption<String>>[
    BistreDropdownOption<String>(
      value: kLedgerFilterAll,
      label: allLabel,
      badge: '${entries.length}',
      searchTerms: <String>[allLabel, 'all'],
    ),
  ];

  final pinnedCount = entries.where((e) => e.pinned).length;
  if (pinnedCount > 0) {
    options.add(
      BistreDropdownOption<String>(
        value: kLedgerFilterPinned,
        label: pinnedLabel,
        badge: '$pinnedCount',
        searchTerms: <String>[pinnedLabel, 'pinned'],
      ),
    );
  }

  final scopeCounts = <String, int>{};
  final tagCounts = <String, int>{};
  for (final e in entries) {
    final scope = e.scope.trim().toLowerCase();
    if (scope.isNotEmpty) {
      scopeCounts[scope] = (scopeCounts[scope] ?? 0) + 1;
    }
    for (final tag in extractLedgerTags(e.content, key: e.key)) {
      tagCounts[tag] = (tagCounts[tag] ?? 0) + 1;
    }
  }

  final scopes = scopeCounts.keys.toList()..sort();
  for (final scope in scopes) {
    options.add(
      BistreDropdownOption<String>(
        value: memoryScopeFilter(scope),
        label: scope,
        badge: '${scopeCounts[scope]}',
        searchTerms: <String>[scope, 'scope:$scope'],
      ),
    );
  }

  final tags = tagCounts.keys.toList()
    ..sort((a, b) {
      final cmp = (tagCounts[b] ?? 0).compareTo(tagCounts[a] ?? 0);
      return cmp != 0 ? cmp : a.compareTo(b);
    });
  for (final tag in tags) {
    options.add(
      BistreDropdownOption<String>(
        value: ledgerTagFilter(tag),
        label: tag,
        badge: '${tagCounts[tag]}',
        searchTerms: <String>[tag, tag.substring(1)],
      ),
    );
  }
  return options;
}

/// Tests whether a pinned [node] satisfies [filterValue] from [buildPinnedFilterOptions].
bool matchesPinnedFilter(EngineNode node, String filterValue) {
  if (filterValue == kLedgerFilterAll || filterValue.isEmpty) return true;
  if (filterValue.startsWith('role:')) {
    return node.role.trim().toLowerCase() == filterValue.substring(5);
  }
  if (filterValue.startsWith('tag:')) {
    final target = filterValue.substring(4);
    return extractLedgerTags(node.content).contains(target);
  }
  return true;
}

/// Builds unlimited vertical searchable dropdown options for pinned replies:
/// All, Assistant, User, and any extracted `#tags` / `@entities`.
List<BistreDropdownOption<String>> buildPinnedFilterOptions(
  List<EngineNode> nodes, {
  required String allLabel,
  required String assistantLabel,
  required String userLabel,
}) {
  final options = <BistreDropdownOption<String>>[
    BistreDropdownOption<String>(
      value: kLedgerFilterAll,
      label: allLabel,
      badge: '${nodes.length}',
      searchTerms: <String>[allLabel, 'all'],
    ),
  ];

  final assistantCount = nodes.where((n) => n.role != 'user').length;
  final userCount = nodes.where((n) => n.role == 'user').length;
  if (assistantCount > 0) {
    options.add(
      BistreDropdownOption<String>(
        value: pinnedRoleFilter('assistant'),
        label: assistantLabel,
        badge: '$assistantCount',
        searchTerms: <String>[assistantLabel, 'assistant'],
      ),
    );
  }
  if (userCount > 0) {
    options.add(
      BistreDropdownOption<String>(
        value: pinnedRoleFilter('user'),
        label: userLabel,
        badge: '$userCount',
        searchTerms: <String>[userLabel, 'user'],
      ),
    );
  }

  final tagCounts = <String, int>{};
  for (final n in nodes) {
    for (final tag in extractLedgerTags(n.content)) {
      tagCounts[tag] = (tagCounts[tag] ?? 0) + 1;
    }
  }
  final tags = tagCounts.keys.toList()
    ..sort((a, b) {
      final cmp = (tagCounts[b] ?? 0).compareTo(tagCounts[a] ?? 0);
      return cmp != 0 ? cmp : a.compareTo(b);
    });
  for (final tag in tags) {
    options.add(
      BistreDropdownOption<String>(
        value: ledgerTagFilter(tag),
        label: tag,
        badge: '${tagCounts[tag]}',
        searchTerms: <String>[tag, tag.substring(1)],
      ),
    );
  }
  return options;
}
