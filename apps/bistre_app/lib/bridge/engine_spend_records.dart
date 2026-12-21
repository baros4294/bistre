import 'dart:convert';

import 'api.dart' as frb;
import 'engine_harness_records.dart';
import 'engine_settings_record.dart';

/// Settled spend and token totals for one model or provider over a time window.
class EngineSpendBreakdownRow {
  const EngineSpendBreakdownRow({
    required this.key,
    required this.requests,
    required this.inputTokens,
    required this.outputTokens,
    required this.costMicros,
  });

  final String key;
  final int requests, inputTokens, outputTokens, costMicros;

  int get totalTokens => inputTokens + outputTokens;

  static EngineSpendBreakdownRow fromJson(Map<String, Object?> m) =>
      EngineSpendBreakdownRow(
        key: jsonStr(m, 'key'),
        requests: jsonInt(m, 'requests'),
        inputTokens: jsonInt(m, 'input_tokens'),
        outputTokens: jsonInt(m, 'output_tokens'),
        costMicros: jsonInt(m, 'cost'),
      );
}

/// Settled spend and token totals for one UTC calendar day (`YYYY-MM-DD`).
class EngineDailySpendRow extends EngineSpendBreakdownRow {
  const EngineDailySpendRow({
    required String dayUtc,
    required super.requests,
    required super.inputTokens,
    required super.outputTokens,
    required super.costMicros,
  }) : super(key: dayUtc);

  String get dayUtc => key;

  static EngineDailySpendRow fromJson(Map<String, Object?> m) =>
      EngineDailySpendRow(
        dayUtc: jsonStr(m, 'day_utc'),
        requests: jsonInt(m, 'requests'),
        inputTokens: jsonInt(m, 'input_tokens'),
        outputTokens: jsonInt(m, 'output_tokens'),
        costMicros: jsonInt(m, 'cost'),
      );
}

/// Unified settled spend breakdown across models, providers, purposes, and UTC days.
class EngineWalletSpendBreakdown {
  const EngineWalletSpendBreakdown({
    required this.totalRequests,
    required this.totalInputTokens,
    required this.totalOutputTokens,
    required this.totalCostMicros,
    required this.byModel,
    required this.byProvider,
    required this.byPurpose,
    this.byDay = const <EngineDailySpendRow>[],
  });

  static const EngineWalletSpendBreakdown empty = EngineWalletSpendBreakdown(
    totalRequests: 0,
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCostMicros: 0,
    byModel: <EngineSpendBreakdownRow>[],
    byProvider: <EngineSpendBreakdownRow>[],
    byPurpose: <EnginePurposeUsage>[],
  );

  final int totalRequests, totalInputTokens, totalOutputTokens, totalCostMicros;
  final List<EngineSpendBreakdownRow> byModel;
  final List<EngineSpendBreakdownRow> byProvider;
  final List<EnginePurposeUsage> byPurpose;
  final List<EngineDailySpendRow> byDay;

  static EngineWalletSpendBreakdown fromJson(Map<String, Object?> m) {
    List<T> parseList<T>(String field, T Function(Map<String, Object?>) from) {
      final raw = m[field];
      if (raw is! List) return <T>[];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map((e) => from(e.cast<String, Object?>()))
          .toList(growable: false);
    }

    return EngineWalletSpendBreakdown(
      totalRequests: jsonInt(m, 'total_requests'),
      totalInputTokens: jsonInt(m, 'total_input_tokens'),
      totalOutputTokens: jsonInt(m, 'total_output_tokens'),
      totalCostMicros: jsonInt(m, 'total_cost'),
      byModel: parseList('by_model', EngineSpendBreakdownRow.fromJson),
      byProvider: parseList('by_provider', EngineSpendBreakdownRow.fromJson),
      byPurpose: parseList('by_purpose', EnginePurposeUsage.fromJson),
      byDay: parseList('by_day', EngineDailySpendRow.fromJson),
    );
  }
}

/// Wallet spend & ledger export RPC methods mixed into `FrbBistreEngineGateway`.
mixin FrbWalletRpcMixin {
  Future<Object?> _w(String m, [List<Object?> p = const []]) async =>
      jsonDecode(
        await frb.rpcCall(
          method: m,
          paramsJson: p.isEmpty ? 'null' : jsonEncode(p),
        ),
      );

  Future<int> getWalletDailySpendMicros() async =>
      ((await _w('wallet_daily_spend_micros'))! as num).toInt();

  Future<List<EnginePurposeUsage>> getWalletUsageByPurpose(
    DateTime since,
  ) async => [
    for (final e
        in (await _w('wallet_usage_by_purpose', [
              since.toUtc().millisecondsSinceEpoch,
            ]))!
            as List<Object?>)
      EnginePurposeUsage.fromJson(e! as Map<String, Object?>),
  ];

  Future<EngineWalletSpendBreakdown> getWalletSpendBreakdown(
    DateTime? since,
  ) async => EngineWalletSpendBreakdown.fromJson(
    (await _w('wallet_spend_breakdown', [
          since?.toUtc().millisecondsSinceEpoch ?? 0,
        ]))!
        as Map<String, Object?>,
  );

  Future<String> exportWalletLedger(DateTime? since, String format) async =>
      (await _w('export_wallet_ledger', [
            since?.toUtc().millisecondsSinceEpoch ?? 0,
            format,
          ]))!
          as String;

  Future<int> getThreadSpendMicros(String threadId) async =>
      ((await _w('thread_spend_micros', [threadId]))! as num).toInt();
}
