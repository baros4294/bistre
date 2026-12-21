import 'dart:convert';

import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/plain_preview.dart';
import 'tool_args_cache.dart';
import 'tool_timeline_view.dart';
import 'turn_timeline.dart';

/// One clickable search result parsed from `web_search` output.
class ParsedWebSearchHit {
  const ParsedWebSearchHit({
    required this.title,
    required this.host,
    required this.url,
  });

  final String title, host, url;
}

/// Decodes tool call `argumentsJson` into a map, returning empty on invalid JSON.
Map<String, Object?> decodeToolArgsMap(String raw) =>
    decodeToolArgsMapCached(raw);

/// Short basename of a workspace path (for compact summaries).
String shortBasename(String path) {
  final clean = path.trim();
  if (clean.isEmpty) return '';
  final parts = clean.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
  return parts.isEmpty ? clean : parts.last;
}

/// Plain localized tool display name (never leaks raw snake_case identifiers; ADR-0022).
String humanToolName(
  String rawName,
  BistreLocalizationController l10n, {
  Map<String, Object?> args = const <String, Object?>{},
}) {
  final lower = rawName.trim().toLowerCase();
  if (lower.startsWith('mcp__')) {
    final rest = rawName.trim().substring(5);
    final idx = rest.indexOf('__');
    final action = idx >= 0 ? rest.substring(idx + 2) : rest;
    return _humanizeIdentifier(action);
  }
  return switch (lower) {
    'read' ||
    'read_file' ||
    'view' ||
    'history_open' => l10n.t(L10nKey.toolNameRead),
    'glob' => l10n.t(L10nKey.toolNameGlob),
    'grep' || 'history_search' => l10n.t(L10nKey.toolNameGrep),
    'fs_list' || 'list' => l10n.t(L10nKey.toolNameList),
    'edit' ||
    'edit_file' ||
    'fs_multi_edit' ||
    'fs_move' => l10n.t(L10nKey.toolNameEdit),
    'write' || 'write_file' || 'fs_write' => l10n.t(L10nKey.toolNameWrite),
    'shell' ||
    'run_command' ||
    'bash' ||
    'task_control' => l10n.t(L10nKey.toolNameShell),
    'web_search' => l10n.t(L10nKey.toolNameWebSearch),
    'web_fetch' || 'fetch' => l10n.t(L10nKey.toolNameWebFetch),
    'skill_load' => _skillLoadedLabel(args, l10n),
    'agent_delegate' => _subagentLabel(args, l10n),
    'memory_save' || 'memory_recall' || 'memory' => l10n.t(L10nKey.memoryTitle),
    'goal_complete' => l10n.t(L10nKey.studioSectionGoals),
    _ => _humanizeIdentifier(rawName),
  };
}

/// Optional MCP server namespace chip for `mcp__<server>__<tool>` calls.
String? mcpServerNamespace(String rawName) {
  final trimmed = rawName.trim();
  if (!trimmed.toLowerCase().startsWith('mcp__')) return null;
  final rest = trimmed.substring(5);
  final idx = rest.indexOf('__');
  if (idx <= 0) return null;
  return rest.substring(0, idx);
}

String _skillLoadedLabel(
  Map<String, Object?> args,
  BistreLocalizationController l10n,
) {
  final raw = (args['name'] ?? args['skill'] ?? args['path'] ?? '').toString();
  final clean = shortBasename(raw)
      .replaceAll(RegExp(r'\.md$', caseSensitive: false), '');
  if (clean.isEmpty)
    return l10n.t(L10nKey.toolNameLoadedSkill, const <String, Object?>{
      'name': 'SKILL',
    });
  return l10n.t(L10nKey.toolNameLoadedSkill, <String, Object?>{'name': clean});
}

String _subagentLabel(
  Map<String, Object?> args,
  BistreLocalizationController l10n,
) {
  final name = (args['agent'] ?? args['role'] ?? '').toString().trim();
  if (name.isNotEmpty) return clipText(name, 36);
  return l10n.t(L10nKey.toolNameSubagent);
}

String _humanizeIdentifier(String raw) {
  final spaced = raw.trim().replaceAll(RegExp(r'[_-]+'), ' ').trim();
  if (spaced.isEmpty) return '';
  return spaced[0].toUpperCase() + spaced.substring(1);
}

final Set<String> _kEditTools =
    'edit,edit_file,write,write_file,fs_write,fs_multi_edit,fs_move,fs_delete'
        .split(',')
        .toSet();
final Set<String> _kShellTools = 'shell,run_command,bash,task_control'
    .split(',')
    .toSet();
final Set<String> _kReadTools = 'read,read_file,view,history_open'
    .split(',')
    .toSet();
final Set<String> _kSearchTools = 'glob,grep,fs_list,list,history_search'
    .split(',')
    .toSet();

bool isEditTool(String name) => _kEditTools.contains(name.toLowerCase());
bool isShellTool(String name) => _kShellTools.contains(name.toLowerCase());
bool isReadTool(String name) => _kReadTools.contains(name.toLowerCase());
bool isSearchOrListTool(String name) =>
    _kSearchTools.contains(name.toLowerCase());

/// Target string (path + line range, command, pattern, query, URL) shown beside the plain
/// localized tool label. Never duplicates the raw snake_case tool name.
String extractToolTarget(ToolActivityEntry e, Map<String, Object?> args) {
  final lower = e.toolName.toLowerCase();
  if (lower == 'skill_load') return '';
  if (isShellTool(lower)) {
    final cmd = (args['command'] as String? ?? '').trim();
    if (cmd.isNotEmpty) return clipText(cmd.replaceAll('\n', ' '), 96);
  }
  if (lower == 'web_fetch') {
    final url = (args['url'] as String? ?? '').trim();
    if (url.isNotEmpty) return _prettyUrl(url);
  }
  if (lower == 'web_search') {
    final q = (args['query'] as String? ?? '').trim();
    if (q.isNotEmpty) return clipText(q, 96);
  }
  if (lower == 'agent_delegate') {
    final tasks = args['tasks'];
    if (tasks is List && tasks.isNotEmpty) {
      final first = tasks.first.toString().trim();
      return tasks.length == 1
          ? clipText(first, 80)
          : '${clipText(first, 60)} (+${tasks.length - 1})';
    }
    final task = (args['task'] as String? ?? '').trim();
    if (task.isNotEmpty) return clipText(task, 96);
  }
  final path = (args['path'] ?? args['from'] ?? '').toString().trim();
  if (path.isNotEmpty) {
    final range = _rangeForEntry(lower, args, e.diffText);
    return range == null ? path : '$path $range';
  }
  final pattern = (args['pattern'] as String? ?? '').trim();
  if (pattern.isNotEmpty) return clipText(pattern, 80);
  // Strip raw tool name prefix from summary fallback if present.
  var fallback = e.summary.trim();
  if (fallback.toLowerCase() == lower) return '';
  if (fallback.toLowerCase().startsWith('$lower ')) {
    fallback = fallback.substring(lower.length + 1).trim();
  }
  if (isEditTool(lower)) {
    final range = diffLineRangeLabel(e.diffText);
    if (range != null && !fallback.contains(range)) {
      return '${clipText(fallback, 80)} $range';
    }
  }
  return clipText(fallback, 96);
}

String _prettyUrl(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.host.isEmpty) return clipText(raw, 80);
  final path = uri.path == '/' ? '' : uri.path;
  return clipText('${uri.host}$path', 84);
}

/// Formats a read tool call's line range (`L10-25`, `L10`, `L10+`) from its JSON args.
String? readLineRangeLabel(Map<String, Object?> args) {
  final start =
      (args['start_line'] as num?)?.toInt() ??
      (args['offset'] as num?)?.toInt();
  final end = (args['end_line'] as num?)?.toInt();
  final limit = (args['limit'] as num?)?.toInt();
  if (start != null && end != null && end >= start) {
    return start == end ? 'L$start' : 'L$start-$end';
  }
  if (start != null && limit != null && limit > 0) {
    final computedEnd = start + limit - 1;
    return start == computedEnd ? 'L$start' : 'L$start-$computedEnd';
  }
  return start != null ? 'L$start+' : null;
}

String? _rangeForEntry(
  String lower,
  Map<String, Object?> args,
  String? diffText,
) {
  if (isReadTool(lower)) return readLineRangeLabel(args);
  if (isEditTool(lower)) return diffLineRangeLabel(diffText);
  return null;
}

bool isWebTool(String name) => const <String>{
  'web_search',
  'web_fetch',
  'fetch',
}.contains(name.toLowerCase());

/// Consequence-ranked collapsed timeline header (`edit > run > tool > explore`, ADR-0022).
///
/// Uses ICU-pluralized category counts (`Explored 7 files, 3 searches, 2 web searches`) and
/// unified duration formatting (`>60s` -> `Xm Ys`, `>60m` -> `Xh Ym`).
String consequenceHeaderLabel({
  required List<TurnTimelineStep> steps,
  required int totalDurationMs,
  required bool isStreaming,
  required BistreLocalizationController l10n,
}) {
  final tools = <ToolActivityEntry>[
    for (final s in steps)
      if (s is ToolTimelineStep) s.entry,
  ];
  if (tools.isEmpty) {
    if (isStreaming) return l10n.t(L10nKey.chatThinkingLabel);
    if (totalDurationMs > 0) {
      final roundedMs = totalDurationMs < 1000 ? 1000 : totalDurationMs;
      return l10n.t(L10nKey.chatThinkingDuration, <String, Object?>{
        'duration': l10n.formatDuration(roundedMs),
      });
    }
    return l10n.t(L10nKey.chatThinkingLabel);
  }

  final editedFiles = <String>{};
  final readFiles = <String>{};
  var shellCount = 0;
  String? firstShellCmd;
  var readCount = 0;
  String? firstReadFile;
  var searchCount = 0;
  var webCount = 0;
  var skillCount = 0;
  var agentCount = 0;
  ToolActivityEntry? leadOtherTool;

  for (final t in tools) {
    final lower = t.toolName.toLowerCase();
    final args = memoizedDecodeToolArgs(t.id, t.argumentsJson);
    if (isEditTool(lower)) {
      final base = shortBasename(
        (args['path'] ?? args['from'] ?? '').toString(),
      );
      editedFiles.add(base.isEmpty ? t.id : base);
    } else if (isShellTool(lower)) {
      shellCount++;
      firstShellCmd ??= clipText(
        (args['command'] as String? ?? '').trim().replaceAll('\n', ' '),
        40,
      );
    } else if (isReadTool(lower)) {
      readCount++;
      final base = shortBasename((args['path'] ?? '').toString());
      if (base.isNotEmpty) {
        readFiles.add(base);
        firstReadFile ??= base;
      }
    } else if (isSearchOrListTool(lower)) {
      searchCount++;
    } else if (isWebTool(lower)) {
      webCount++;
    } else if (lower == 'skill_load') {
      skillCount++;
    } else if (lower == 'agent_delegate') {
      agentCount++;
    } else {
      leadOtherTool ??= t;
    }
  }

  List<String> explorationParts({required bool useFileNoun}) {
    final fileCount = readFiles.isNotEmpty ? readFiles.length : readCount;
    return <String>[
      if (fileCount > 0)
        l10n.t(
          useFileNoun
              ? L10nKey.chatActivityFilesCount
              : L10nKey.chatActivityReadsCount,
          <String, Object?>{'count': useFileNoun ? fileCount : readCount},
        ),
      for (final (n, key) in <(int, L10nKey)>[
        (searchCount, L10nKey.chatActivitySearchesCount),
        (webCount, L10nKey.chatActivityWebSearchesCount),
        (skillCount, L10nKey.chatActivitySkillsCount),
        (agentCount, L10nKey.chatActivityAgentsCount),
      ])
        if (n > 0) l10n.t(key, <String, Object?>{'count': n}),
    ];
  }

  final secondary = <String>[];
  String lead;
  if (editedFiles.isNotEmpty) {
    lead = editedFiles.length == 1
        ? l10n.t(L10nKey.chatActivityEditedFile, <String, Object?>{
            'file': editedFiles.first,
          })
        : l10n.t(L10nKey.chatActivityEditedFiles, <String, Object?>{
            'count': editedFiles.length,
          });
    if (shellCount > 0) {
      secondary.add(
        l10n.t(L10nKey.chatActivityRanCommands, <String, Object?>{
          'count': shellCount,
        }),
      );
    }
    secondary.addAll(explorationParts(useFileNoun: false));
  } else if (shellCount > 0) {
    lead = shellCount == 1 && firstShellCmd != null && firstShellCmd.isNotEmpty
        ? l10n.t(L10nKey.chatActivityRanCommand, <String, Object?>{
            'command': firstShellCmd,
          })
        : l10n.t(L10nKey.chatActivityRanCommands, <String, Object?>{
            'count': shellCount,
          });
    secondary.addAll(explorationParts(useFileNoun: false));
  } else if (leadOtherTool != null) {
    final args = memoizedDecodeToolArgs(
      leadOtherTool.id,
      leadOtherTool.argumentsJson,
    );
    final label = humanToolName(leadOtherTool.toolName, l10n, args: args);
    final target = extractToolTarget(leadOtherTool, args);
    lead = target.isEmpty ? label : '$label $target';
    secondary.addAll(explorationParts(useFileNoun: false));
  } else if (readCount == 1 &&
      searchCount == 0 &&
      webCount == 0 &&
      skillCount == 0 &&
      agentCount == 0 &&
      firstReadFile != null &&
      firstReadFile.isNotEmpty) {
    lead = '${l10n.t(L10nKey.toolNameRead)} $firstReadFile';
  } else {
    final parts = explorationParts(useFileNoun: true);
    lead = parts.isEmpty
        ? l10n.t(L10nKey.chatActivityExplored)
        : l10n.t(L10nKey.chatActivityExploredSummary, <String, Object?>{
            'items': parts.join(', '),
          });
  }

  if (secondary.isEmpty) return lead;
  return l10n.joinMeta(<String>[lead, secondary.join(', ')]);
}

/// Synthesizes a clean unified diff preview for a pending `awaiting_approval` edit or write
/// tool call when core has not emitted `diffText` yet (prevents raw JSON dumps on approval).
String? synthesizePendingEditDiff(String toolName, Map<String, Object?> args) {
  final lower = toolName.toLowerCase();
  if (!isEditTool(lower)) return null;
  final path = (args['path'] as String? ?? '').trim();
  final buf = StringBuffer();
  if (path.isNotEmpty) {
    buf
      ..writeln('--- $path')
      ..writeln('+++ $path');
  }
  void writeLines(String prefix, String text) {
    final lines = text.split('\n');
    final capped = lines.length > 80 ? lines.sublist(0, 80) : lines;
    for (final line in capped) {
      buf.writeln('$prefix$line');
    }
    if (lines.length > 80) {
      buf.writeln('... (${lines.length - 80} more lines)');
    }
  }

  bool writePair(Map<String, Object?> m, {bool includeContent = false}) {
    final oldStr = (m['old_string'] ?? m['old_text'] ?? m['old'] ?? '')
        .toString();
    final newStr =
        (m['new_string'] ??
                m['new_text'] ??
                m['new'] ??
                (includeContent ? m['content'] : null) ??
                '')
            .toString();
    if (oldStr.isNotEmpty) writeLines('-', oldStr);
    if (newStr.isNotEmpty) writeLines('+', newStr);
    return oldStr.isNotEmpty || newStr.isNotEmpty;
  }

  if (lower == 'fs_multi_edit' || args['edits'] is List) {
    final edits = args['edits'];
    if (edits is List && edits.isNotEmpty) {
      for (var i = 0; i < edits.length; i++) {
        final item = edits[i];
        if (item is! Map<String, Object?>) continue;
        buf.writeln('@@ edit ${i + 1} @@');
        writePair(item);
      }
      return buf.toString().trimRight();
    }
  }

  if (!writePair(args, includeContent: true)) return null;
  return buf.toString().trimRight();
}

/// Counts non-empty match or file rows in `glob`, `grep`, or `fs_list` output.
int? countMatchLines(String toolName, String outputText) {
  final clean = outputText.trim();
  if (clean.isEmpty) return 0;
  final lower = toolName.toLowerCase();
  if (lower == 'glob' ||
      lower == 'fs_list' ||
      lower == 'list' ||
      lower == 'grep') {
    final lines = clean
        .split('\n')
        .map((l) => l.trim())
        .where(
          (l) =>
              l.isNotEmpty &&
              !l.startsWith('... (') &&
              !l.startsWith('[truncated') &&
              !l.startsWith('No matches'),
        )
        .toList(growable: false);
    if (clean.startsWith('No matches') || clean.startsWith('No files')) {
      return 0;
    }
    return lines.length;
  }
  return null;
}

final RegExp _kMdLinkRe = RegExp(r'\[([^\]]+)\]\((https?://[^\s)]+)\)');
final RegExp _kBareUrlRe = RegExp(r'https?://[^\s<>()"\]]+');

/// Parses clickable web search hits from `web_search` tool output (JSON, Markdown links,
/// or numbered title + URL lines).
List<ParsedWebSearchHit> parseWebSearchResults(String outputText) {
  final clean = outputText.trim();
  if (clean.isEmpty) return const <ParsedWebSearchHit>[];
  final hits = <ParsedWebSearchHit>[];
  final seen = <String>{};

  void addHit(String rawUrl, String rawTitle) {
    final url = rawUrl.trim().replaceAll(RegExp(r'[.,;:]+$'), '');
    if (url.isEmpty || !seen.add(url)) return;
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) return;
    final host = uri.host.replaceFirst(RegExp(r'^www\.'), '');
    final title = rawTitle.trim().isEmpty ? host : rawTitle.trim();
    hits.add(ParsedWebSearchHit(title: title, host: host, url: url));
  }

  // 1. Try JSON array or `{results: [...]}` format.
  if (clean.startsWith('{') || clean.startsWith('[')) {
    try {
      final decoded = jsonDecode(clean);
      final List<Object?>? items = decoded is List<Object?>
          ? decoded
          : (decoded is Map<String, Object?> &&
                decoded['results'] is List<Object?>)
          ? decoded['results']! as List<Object?>
          : null;
      if (items != null) {
        for (final item in items) {
          if (item is Map<String, Object?>) {
            final url = (item['url'] ?? item['link'] ?? '').toString();
            final title = (item['title'] ?? '').toString();
            addHit(url, title);
          }
        }
        if (hits.isNotEmpty) return hits;
      }
    } on FormatException {
      // Fall through to text parsers.
    }
  }

  // 2. Markdown `[Title](https://...)` links.
  for (final m in _kMdLinkRe.allMatches(clean)) {
    addHit(m.group(2)!, m.group(1)!);
  }
  if (hits.isNotEmpty) return hits;

  // 3. Numbered or paired title / URL lines.
  final lines = clean.split('\n');
  String pendingTitle = '';
  for (final rawLine in lines) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final urlMatch = _kBareUrlRe.firstMatch(line);
    if (urlMatch != null) {
      final url = urlMatch.group(0)!;
      final before = line
          .substring(0, urlMatch.start)
          .replaceFirst(RegExp(r'^\d+[.)]\s*'), '')
          .replaceAll(RegExp(r'[-\u2013\u2014:|]+$'), '')
          .trim();
      addHit(url, before.isNotEmpty ? before : pendingTitle);
      pendingTitle = '';
    } else {
      final stripped = line.replaceFirst(RegExp(r'^\d+[.)]\s*'), '').trim();
      if (stripped.isNotEmpty && stripped.length <= 160) {
        pendingTitle = stripped;
      }
    }
  }
  return hits;
}

/// Collects a run of consecutive completed tool steps starting at [start] whose
/// tool names satisfy [match].
List<ToolActivityEntry> takeCompletedToolGroup(
  List<TurnTimelineStep> steps,
  int start,
  bool Function(String toolName) match,
) {
  final group = <ToolActivityEntry>[];
  for (var j = start; j < steps.length; j++) {
    final candidate = steps[j];
    if (candidate is! ToolTimelineStep) break;
    final entry = candidate.entry;
    if (entry.status != 'completed' || !match(entry.toolName)) break;
    group.add(entry);
  }
  return group;
}
