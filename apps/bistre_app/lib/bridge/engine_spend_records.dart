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

  EngineSpendBreakdownRow._fromJsonMap(Map<String, Object?> m, String keyField)
    : key = jsonStr(m, keyField),
      requests = jsonInt(m, 'requests'),
      inputTokens = jsonInt(m, 'input_tokens'),
      outputTokens = jsonInt(m, 'output_tokens'),
      costMicros = jsonInt(m, 'cost');

  final String key;
  final int requests, inputTokens, outputTokens, costMicros;

  int get totalTokens => inputTokens + outputTokens;

  static EngineSpendBreakdownRow fromJson(Map<String, Object?> m) =>
      EngineSpendBreakdownRow._fromJsonMap(m, 'key');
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

  EngineDailySpendRow._fromJson(Map<String, Object?> m)
    : super._fromJsonMap(m, 'day_utc');

  String get dayUtc => key;

  static EngineDailySpendRow fromJson(Map<String, Object?> m) =>
      EngineDailySpendRow._fromJson(m);
}

/// Unified settled spend breakdown across models, providers, purposes, and UTC days.
class EngineWalletSpendBreakdown {
  const EngineWalletSpendBreakdown({
    this.totalRequests = 0,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.totalCostMicros = 0,
    this.byModel = const <EngineSpendBreakdownRow>[],
    this.byProvider = const <EngineSpendBreakdownRow>[],
    this.byPurpose = const <EnginePurposeUsage>[],
    this.byDay = const <EngineDailySpendRow>[],
  });

  static const EngineWalletSpendBreakdown empty = EngineWalletSpendBreakdown();

  final int totalRequests, totalInputTokens, totalOutputTokens, totalCostMicros;
  final List<EngineSpendBreakdownRow> byModel;
  final List<EngineSpendBreakdownRow> byProvider;
  final List<EnginePurposeUsage> byPurpose;
  final List<EngineDailySpendRow> byDay;

  static EngineWalletSpendBreakdown fromJson(Map<String, Object?> m) =>
      EngineWalletSpendBreakdown(
        totalRequests: jsonInt(m, 'total_requests'),
        totalInputTokens: jsonInt(m, 'total_input_tokens'),
        totalOutputTokens: jsonInt(m, 'total_output_tokens'),
        totalCostMicros: jsonInt(m, 'total_cost'),
        byModel: jsonMapList(m['by_model'], EngineSpendBreakdownRow.fromJson),
        byProvider: jsonMapList(
          m['by_provider'],
          EngineSpendBreakdownRow.fromJson,
        ),
        byPurpose: jsonMapList(m['by_purpose'], EnginePurposeUsage.fromJson),
        byDay: jsonMapList(m['by_day'], EngineDailySpendRow.fromJson),
      );
}

/// Wallet ledger export RPC mixed into [FrbBistreEngineGateway].
mixin FrbWalletRpcMixin {
  Future<String> exportWalletLedger(DateTime? since, String format) async =>
      jsonDecode(
            await frb.rpcCall(
              method: 'export_wallet_ledger',
              paramsJson: jsonEncode([
                since?.toUtc().millisecondsSinceEpoch ?? 0,
                format,
              ]),
            ),
          )!
          as String;
}
