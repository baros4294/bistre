import 'dart:typed_data' show Uint8List;

import 'api.dart' show parseActionTriggerBinOrNull, queryActionStreamBinOrNull;
import 'bin_reader.dart';

export 'branch_compare_wire.dart';

const int _kActionStreamBinVersion = 1;

/// Trigger surface routing an action-stream query (matches Rust `ActionTriggerKind`).
enum ActionTriggerKind {
  palette(0),
  slash(1),
  mention(2),
  unknown(3);

  const ActionTriggerKind(this.wireTag);

  final int wireTag;

  static ActionTriggerKind fromWireTag(int tag) => switch (tag) {
    0 => ActionTriggerKind.palette,
    1 => ActionTriggerKind.slash,
    2 => ActionTriggerKind.mention,
    3 => ActionTriggerKind.unknown,
    _ => throw const FormatException('binary_action_trigger_tag'),
  };
}

/// Origin category of an indexed action item (matches Rust `ActionSourceKind`).
enum ActionSourceKind {
  builtinCommand(0),
  slashCommand(1),
  skill(2),
  mentionKind(3),
  workspaceFile(4),
  thread(5),
  assistant(6),
  mcpServer(7),
  branchFork(8),
  unknown(9);

  const ActionSourceKind(this.wireTag);

  final int wireTag;

  static ActionSourceKind fromWireTag(int tag) => switch (tag) {
    0 => ActionSourceKind.builtinCommand,
    1 => ActionSourceKind.slashCommand,
    2 => ActionSourceKind.skill,
    3 => ActionSourceKind.mentionKind,
    4 => ActionSourceKind.workspaceFile,
    5 => ActionSourceKind.thread,
    6 => ActionSourceKind.assistant,
    7 => ActionSourceKind.mcpServer,
    8 => ActionSourceKind.branchFork,
    9 => ActionSourceKind.unknown,
    _ => throw const FormatException('binary_action_source_tag'),
  };
}

/// Parsed trigger route returned by Rust `bistre_protocol::parse_action_trigger`.
final class ActionTriggerRoute {
  const ActionTriggerRoute({
    required this.trigger,
    required this.prefix,
    required this.query,
    required this.replaceStart,
    required this.replaceEnd,
  });

  static const ActionTriggerRoute empty = ActionTriggerRoute(
    trigger: ActionTriggerKind.palette,
    prefix: '',
    query: '',
    replaceStart: 0,
    replaceEnd: 0,
  );

  final ActionTriggerKind trigger;
  final String prefix, query;
  final int replaceStart, replaceEnd;

  factory ActionTriggerRoute.fromBin(BinReader r) => ActionTriggerRoute(
    trigger: ActionTriggerKind.fromWireTag(r.readU8()),
    prefix: r.readString(),
    query: r.readString(),
    replaceStart: r.readU32(),
    replaceEnd: r.readU32(),
  );

  static ActionTriggerRoute decodeBytes(Uint8List bytes) {
    final r = BinReader(bytes)..expectVersion(_kActionStreamBinVersion);
    final route = ActionTriggerRoute.fromBin(r);
    r.finish();
    return route;
  }
}

/// Candidate action submitted to the Rust unified action-stream ranker.
final class ActionItemInput {
  const ActionItemInput({
    required this.id,
    required this.trigger,
    required this.source,
    this.token = '',
    required this.label,
    this.description = '',
    this.section = '',
    this.badge = '',
    this.shortcut = '',
    this.keywords = const <String>[],
    this.usageCount = 0,
    this.recencyMs = 0,
    this.isKeyCombo = false,
    this.iconKey = '',
  });

  final ActionTriggerKind trigger;
  final ActionSourceKind source;
  final String id, token, label, description, section, badge, shortcut, iconKey;
  final List<String> keywords;
  final int usageCount, recencyMs;
  final bool isKeyCombo;

  void writeTo(BinWriter w) {
    w
      ..writeString(id)
      ..writeU8(trigger.wireTag)
      ..writeU8(source.wireTag)
      ..writeString(token)
      ..writeString(label)
      ..writeString(description)
      ..writeString(section)
      ..writeString(badge)
      ..writeString(shortcut)
      ..writeStrings(keywords)
      ..writeU32(usageCount)
      ..writeI64(recencyMs)
      ..writeBool(isKeyCombo)
      ..writeString(iconKey);
  }
}

/// One deterministically ranked action projected by Rust.
final class ActionStreamItem {
  const ActionStreamItem({
    required this.id,
    required this.source,
    required this.token,
    required this.label,
    required this.description,
    required this.section,
    required this.badge,
    required this.shortcut,
    required this.isKeyCombo,
    required this.iconKey,
    required this.score,
  });

  final ActionSourceKind source;
  final String id, token, label, description, section, badge, shortcut, iconKey;
  final bool isKeyCombo;
  final int score;

  factory ActionStreamItem.fromBin(BinReader r) => ActionStreamItem(
    id: r.readString(),
    source: ActionSourceKind.fromWireTag(r.readU8()),
    token: r.readString(),
    label: r.readString(),
    description: r.readString(),
    section: r.readString(),
    badge: r.readString(),
    shortcut: r.readString(),
    isKeyCombo: r.readBool(),
    iconKey: r.readString(),
    score: r.readI32(),
  );
}

/// Ranked projection returned by Rust `bistre_protocol::query_action_stream`.
final class ActionStreamProjection {
  const ActionStreamProjection({
    required this.route,
    required this.totalMatches,
    required this.items,
  });

  static const ActionStreamProjection empty = ActionStreamProjection(
    route: ActionTriggerRoute.empty,
    totalMatches: 0,
    items: <ActionStreamItem>[],
  );

  final ActionTriggerRoute route;
  final int totalMatches;
  final List<ActionStreamItem> items;

  static ActionStreamProjection decodeBytes(Uint8List bytes) {
    final r = BinReader(bytes)..expectVersion(_kActionStreamBinVersion);
    r.readU32(); // schema_version
    final route = ActionTriggerRoute.fromBin(r);
    final totalMatches = r.readU32();
    final count = r.readLen();
    final items = count == 0
        ? const <ActionStreamItem>[]
        : List<ActionStreamItem>.generate(
            count,
            (_) => ActionStreamItem.fromBin(r),
            growable: false,
          );
    r.finish();
    return ActionStreamProjection(
      route: route,
      totalMatches: totalMatches,
      items: items,
    );
  }
}

/// Encodes an action-stream query request into compact binary wire bytes.
Uint8List encodeActionQueryRequest({
  required ActionTriggerKind trigger,
  required String query,
  String? rawInput,
  required List<ActionItemInput> items,
  int limit = 64,
}) {
  final w = BinWriter()
    ..writeU8(_kActionStreamBinVersion)
    ..writeU8(trigger.wireTag)
    ..writeString(query)
    ..writeOptString(rawInput)
    ..writeU32(limit)
    ..writeU32(items.length);
  for (final item in items) {
    item.writeTo(w);
  }
  return w.takeBytes();
}

/// Parses composer or palette text via the Rust trigger-prefix router.
ActionTriggerRoute parseActionTrigger(String rawInput) {
  final raw = parseActionTriggerBinOrNull(rawInput);
  if (raw == null || raw.isEmpty) return ActionTriggerRoute.empty;
  return ActionTriggerRoute.decodeBytes(raw);
}

/// Queries the single Rust-indexed action stream for `@`, `/`, or Command Palette.
ActionStreamProjection queryActionStream({
  required ActionTriggerKind trigger,
  required String query,
  required List<ActionItemInput> items,
  int limit = 64,
}) {
  final payload = encodeActionQueryRequest(
    trigger: trigger,
    query: query,
    items: items,
    limit: limit,
  );
  final raw = queryActionStreamBinOrNull(payload);
  if (raw == null || raw.isEmpty) return ActionStreamProjection.empty;
  return ActionStreamProjection.decodeBytes(raw);
}
