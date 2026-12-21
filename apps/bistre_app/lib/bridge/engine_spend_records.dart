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

  EngineSpendBreakdownRow.fromJson(
    Map<String, Object?> m, [
    String keyField = 'key',
  ]) : key = jsonStr(m, keyField),
       requests = jsonInt(m, 'requests'),
       inputTokens = jsonInt(m, 'input_tokens'),
       outputTokens = jsonInt(m, 'output_tokens'),
       costMicros = jsonInt(m, 'cost');

  final String key;
  final int requests, inputTokens, outputTokens, costMicros;

  int get totalTokens => inputTokens + outputTokens;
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

  EngineDailySpendRow.fromJson(Map<String, Object?> m)
    : super.fromJson(m, 'day_utc');

  String get dayUtc => key;
}

/// Unified settled spend breakdown across models, providers, purposes, and UTC days.
class EngineWalletSpendBreakdown {
  const EngineWalletSpendBreakdown({
    this.totalRequests = 0,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.totalCostMicros = 0,
    this.byModel = const [],
    this.byProvider = const [],
    this.byPurpose = const [],
    this.byDay = const [],
  });

  static const empty = EngineWalletSpendBreakdown();

  final int totalRequests, totalInputTokens, totalOutputTokens, totalCostMicros;
  final List<EngineSpendBreakdownRow> byModel, byProvider;
  final List<EnginePurposeUsage> byPurpose;
  final List<EngineDailySpendRow> byDay;

  static EngineWalletSpendBreakdown fromJson(Map<String, Object?> m) {
    const row = EngineSpendBreakdownRow.fromJson;
    return EngineWalletSpendBreakdown(
      totalRequests: jsonInt(m, 'total_requests'),
      totalInputTokens: jsonInt(m, 'total_input_tokens'),
      totalOutputTokens: jsonInt(m, 'total_output_tokens'),
      totalCostMicros: jsonInt(m, 'total_cost'),
      byModel: jsonMapList(m['by_model'], row),
      byProvider: jsonMapList(m['by_provider'], row),
      byPurpose: jsonMapList(m['by_purpose'], EnginePurposeUsage.fromJson),
      byDay: jsonMapList(m['by_day'], EngineDailySpendRow.fromJson),
    );
  }
}

/// Wallet spend breakdown & ledger export RPCs mixed into [FrbBistreEngineGateway].
mixin FrbWalletRpcMixin {
  Future<Object?> _walletRaw(String method, List<Object?> params) async =>
      jsonDecode(
        await frb.rpcCall(method: method, paramsJson: jsonEncode(params)),
      );

  Future<EngineWalletSpendBreakdown> getWalletSpendBreakdown(
    DateTime? since,
  ) async => EngineWalletSpendBreakdown.fromJson(
    (await _walletRaw('wallet_spend_breakdown', [
          since?.toUtc().millisecondsSinceEpoch ?? 0,
        ]))!
        as Map<String, Object?>,
  );

  Future<String> exportWalletLedger(DateTime? since, String format) async =>
      (await _walletRaw('export_wallet_ledger', [
            since?.toUtc().millisecondsSinceEpoch ?? 0,
            format,
          ]))!
          as String;
}
