import 'dart:convert';

import 'wire_map_helpers.dart';

String _s(Map<String, Object?> m, String k) => m[k] as String? ?? '';
int _i(Map<String, Object?> m, String k) => (m[k] as num?)?.toInt() ?? 0;
bool _b(Map<String, Object?> m, String k, [bool d = false]) =>
    m[k] as bool? ?? d;

/// Parsed token usage, thinking trace, & model attribution metadata stored on assistant DAG nodes.
class NodeUsageMeta {
  const NodeUsageMeta({
    this.providerId = '',
    this.providerName = '',
    this.iconSlug = '',
    this.modelId = '',
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.cachedInputTokens = 0,
    this.cacheCreationInputTokens = 0,
    this.reasoningTokens = 0,
    this.firstTokenMs = 0,
    this.firstVisibleMs = 0,
    this.usageEstimated = false,
    this.costMicros = 0,
    this.costKnown = true,
    this.cancelled = false,
    this.thinkingText = '',
    this.thinkingDurationMs = 0,
    this.elapsedMs = 0,
    this.decodeMs = 0,
    this.decodeTokens = 0,
    this.decodeTokensNet = false,
    this.generatedOutputTokens = 0,
    this.outputChunks = 0,
    this.requestId = '',
    this.compactedCount = 0,
    this.goalCheck = false,
    this.bgTaskWakeup = false,
    this.taskIds = const <String>[],
    this.editedFrom = '',
  });

  final String providerId, providerName, iconSlug, modelId, thinkingText;
  final String requestId, editedFrom;
  final int inputTokens, outputTokens, cachedInputTokens;
  final int cacheCreationInputTokens, reasoningTokens, firstTokenMs;
  final int firstVisibleMs, costMicros, thinkingDurationMs, elapsedMs;
  final int decodeMs, decodeTokens, generatedOutputTokens, outputChunks;
  final int compactedCount;
  final bool usageEstimated, costKnown, cancelled, decodeTokensNet;
  final bool goalCheck, bgTaskWakeup;
  final List<String> taskIds;

  bool get hasTokens => inputTokens > 0 || outputTokens > 0;
  bool get hasThinking => thinkingText.trim().isNotEmpty;

  double? get tokensPerSecond {
    if (decodeMs >= 50 && outputChunks >= 2) {
      if (decodeTokensNet && decodeTokens >= 1) {
        return decodeTokens / (decodeMs / 1000.0);
      }
      if (!decodeTokensNet && decodeTokens >= 2) {
        return (decodeTokens - 1) / (decodeMs / 1000.0);
      }
    }
    final generated = generatedOutputTokens > 0
        ? generatedOutputTokens
        : outputTokens;
    if (elapsedMs > 0 && generated > 0) return generated / (elapsedMs / 1000.0);
    return null;
  }

  static NodeUsageMeta? tryParse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return null;
      return NodeUsageMeta(
        providerId: _s(decoded, 'provider_id'),
        providerName: _s(decoded, 'provider_name'),
        iconSlug: _s(decoded, 'icon_slug'),
        modelId: _s(decoded, 'model_id'),
        inputTokens: _i(decoded, 'input_tokens'),
        outputTokens: _i(decoded, 'output_tokens'),
        cachedInputTokens: _i(decoded, 'cached_input_tokens'),
        cacheCreationInputTokens: _i(decoded, 'cache_creation_input_tokens'),
        reasoningTokens: _i(decoded, 'reasoning_tokens'),
        firstTokenMs: _i(decoded, 'first_token_ms'),
        firstVisibleMs: _i(decoded, 'first_visible_ms'),
        usageEstimated: _b(decoded, 'usage_estimated'),
        costMicros: _i(decoded, 'cost_micros'),
        costKnown: _b(decoded, 'cost_known', true),
        cancelled: _b(decoded, 'cancelled'),
        thinkingText: _s(decoded, 'thinking_text'),
        thinkingDurationMs: _i(decoded, 'thinking_duration_ms'),
        elapsedMs: _i(decoded, 'elapsed_ms'),
        decodeMs: _i(decoded, 'decode_ms'),
        decodeTokens: _i(decoded, 'decode_tokens'),
        decodeTokensNet: _b(decoded, 'decode_tokens_net'),
        generatedOutputTokens: _i(decoded, 'generated_output_tokens'),
        outputChunks: _i(decoded, 'output_chunks'),
        requestId: _s(decoded, 'request_id'),
        compactedCount: _i(decoded, 'compacted_count'),
        goalCheck: _b(decoded, 'goal_check'),
        bgTaskWakeup: _b(decoded, 'bg_task_wakeup'),
        taskIds: decoded['task_ids'] is List
            ? <String>[
                for (final item in decoded['task_ids']! as List<Object?>)
                  if (item is String && item.isNotEmpty) item,
              ]
            : const <String>[],
        editedFrom: _s(decoded, 'edited_from'),
      );
    } on FormatException {
      return null;
    }
  }
}

/// Whole-turn aggregated usage across all provider requests in a multi-step agent turn.
class TurnUsageSummary {
  const TurnUsageSummary({
    required this.requestCount,
    required this.totalInputTokens,
    required this.totalOutputTokens,
    required this.totalCachedInputTokens,
    required this.totalCacheCreationInputTokens,
    required this.totalReasoningTokens,
    required this.totalCostMicros,
    required this.allCostsKnown,
    required this.anyEstimated,
    required this.totalElapsedMs,
    required this.totalDecodeMs,
    required this.totalDecodeTokens,
    required this.totalDecodeTokensNet,
    required this.totalOutputChunks,
    required this.firstTokenMs,
    required this.firstVisibleMs,
  });

  final int requestCount, totalInputTokens, totalOutputTokens;
  final int totalCachedInputTokens, totalCacheCreationInputTokens;
  final int totalReasoningTokens, totalCostMicros, totalElapsedMs;
  final int totalDecodeMs, totalDecodeTokens, totalOutputChunks;
  final int firstTokenMs, firstVisibleMs;
  final bool allCostsKnown, anyEstimated, totalDecodeTokensNet;

  bool get isMultiRequest => requestCount > 1;

  NodeUsageMeta asNodeMeta({required NodeUsageMeta base}) => NodeUsageMeta(
    providerId: base.providerId,
    providerName: base.providerName,
    iconSlug: base.iconSlug,
    modelId: base.modelId,
    inputTokens: totalInputTokens,
    outputTokens: totalOutputTokens,
    cachedInputTokens: totalCachedInputTokens,
    cacheCreationInputTokens: totalCacheCreationInputTokens,
    reasoningTokens: totalReasoningTokens,
    firstTokenMs: firstTokenMs,
    firstVisibleMs: firstVisibleMs,
    usageEstimated: anyEstimated,
    costMicros: totalCostMicros,
    costKnown: allCostsKnown,
    cancelled: base.cancelled,
    elapsedMs: totalElapsedMs,
    decodeMs: totalDecodeMs,
    decodeTokens: totalDecodeTokens,
    decodeTokensNet: totalDecodeTokensNet,
    generatedOutputTokens: totalOutputTokens,
    outputChunks: totalOutputChunks,
    requestId: base.requestId,
  );

  static TurnUsageSummary? aggregate(List<NodeUsageMeta> requests) {
    if (requests.isEmpty) return null;
    var input = 0, output = 0, cached = 0, cacheWrite = 0, reasoning = 0;
    var cost = 0, elapsed = 0, decodeMs = 0, decodeTokens = 0, chunks = 0;
    var firstTok = 0, firstVis = 0;
    var allKnown = true, anyEst = false, allNet = true;
    for (final m in requests) {
      input += m.inputTokens;
      output += m.generatedOutputTokens > 0
          ? m.generatedOutputTokens
          : m.outputTokens;
      cached += m.cachedInputTokens;
      cacheWrite += m.cacheCreationInputTokens;
      reasoning += m.reasoningTokens;
      cost += m.costMicros;
      allKnown &= m.costKnown;
      anyEst |= m.usageEstimated;
      elapsed += m.elapsedMs;
      decodeMs += m.decodeMs;
      decodeTokens += m.decodeTokens;
      allNet &= m.decodeTokensNet;
      chunks += m.outputChunks;
      if (firstTok == 0 && m.firstTokenMs > 0) firstTok = m.firstTokenMs;
      if (firstVis == 0 && m.firstVisibleMs > 0) firstVis = m.firstVisibleMs;
    }
    return TurnUsageSummary(
      requestCount: requests.length,
      totalInputTokens: input,
      totalOutputTokens: output,
      totalCachedInputTokens: cached,
      totalCacheCreationInputTokens: cacheWrite,
      totalReasoningTokens: reasoning,
      totalCostMicros: cost,
      allCostsKnown: allKnown,
      anyEstimated: anyEst,
      totalElapsedMs: elapsed,
      totalDecodeMs: decodeMs,
      totalDecodeTokens: decodeTokens,
      totalDecodeTokensNet: allNet,
      totalOutputChunks: chunks,
      firstTokenMs: firstTok,
      firstVisibleMs: firstVis,
    );
  }
}

/// One settled spend bucket grouped by model, provider, or spend purpose.
class WalletUsageBucket {
  const WalletUsageBucket({
    required this.key,
    this.requests = 0,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.costMicros = 0,
  });

  final String key;
  final int requests, inputTokens, outputTokens, costMicros;

  static WalletUsageBucket fromWireMap(Map<String, Object?> m) =>
      WalletUsageBucket(
        key: wireStr(m['key'], wireStr(m['purpose'])),
        requests: wireInt(m['requests']),
        inputTokens: wireInt(m['input_tokens']),
        outputTokens: wireInt(m['output_tokens']),
        costMicros: wireInt(m['cost']),
      );
}

/// Settled spend and token totals for one UTC calendar day (`YYYY-MM-DD`).
class WalletDailyUsage {
  const WalletDailyUsage({
    required this.dayUtc,
    this.requests = 0,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.costMicros = 0,
  });

  final String dayUtc;
  final int requests, inputTokens, outputTokens, costMicros;

  static WalletDailyUsage fromWireMap(Map<String, Object?> m) =>
      WalletDailyUsage(
        dayUtc: wireStr(m['day_utc']),
        requests: wireInt(m['requests']),
        inputTokens: wireInt(m['input_tokens']),
        outputTokens: wireInt(m['output_tokens']),
        costMicros: wireInt(m['cost']),
      );
}

/// Unified settled spend breakdown across models, providers, purposes, and UTC days.
class WalletSpendBreakdown {
  const WalletSpendBreakdown({
    this.totalRequests = 0,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.totalCostMicros = 0,
    this.byModel = const <WalletUsageBucket>[],
    this.byProvider = const <WalletUsageBucket>[],
    this.byPurpose = const <WalletUsageBucket>[],
    this.byDay = const <WalletDailyUsage>[],
  });

  static const WalletSpendBreakdown empty = WalletSpendBreakdown();

  final int totalRequests, totalInputTokens, totalOutputTokens, totalCostMicros;
  final List<WalletUsageBucket> byModel, byProvider, byPurpose;
  final List<WalletDailyUsage> byDay;

  bool get isEmpty =>
      totalRequests == 0 &&
      byModel.isEmpty &&
      byProvider.isEmpty &&
      byPurpose.isEmpty;

  static WalletSpendBreakdown fromWireMap(Map<String, Object?> m) =>
      WalletSpendBreakdown(
        totalRequests: wireInt(m['total_requests']),
        totalInputTokens: wireInt(m['total_input_tokens']),
        totalOutputTokens: wireInt(m['total_output_tokens']),
        totalCostMicros: wireInt(m['total_cost']),
        byModel: decodeWalletUsageBuckets(m['by_model']),
        byProvider: decodeWalletUsageBuckets(m['by_provider']),
        byPurpose: decodeWalletUsageBuckets(m['by_purpose']),
        byDay: _decodeDailyUsage(m['by_day']),
      );
}

/// Decodes a wire JSON list of spend buckets (`SpendBreakdownRow` or `PurposeUsage`).
List<WalletUsageBucket> decodeWalletUsageBuckets(Object? raw) => raw is List
    ? List<WalletUsageBucket>.unmodifiable(<WalletUsageBucket>[
        for (final item in raw)
          if (item is Map<String, Object?>) WalletUsageBucket.fromWireMap(item),
      ])
    : const <WalletUsageBucket>[];

List<WalletDailyUsage> _decodeDailyUsage(Object? raw) => raw is List
    ? List<WalletDailyUsage>.unmodifiable(<WalletDailyUsage>[
        for (final item in raw)
          if (item is Map<String, Object?>) WalletDailyUsage.fromWireMap(item),
      ])
    : const <WalletDailyUsage>[];
