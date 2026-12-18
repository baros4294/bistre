import 'dart:convert';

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
    this.editedFrom = '',
  });

  final String providerId;
  final String providerName;
  final String iconSlug;
  final String modelId;
  final int inputTokens;
  final int outputTokens;
  final int cachedInputTokens;
  final int cacheCreationInputTokens;
  final int reasoningTokens;
  final int firstTokenMs;
  final int firstVisibleMs;
  final bool usageEstimated;
  final int costMicros;
  final bool costKnown;
  final bool cancelled;
  final String thinkingText;
  final int thinkingDurationMs;
  final int elapsedMs;
  final int decodeMs;
  final int decodeTokens;
  final bool decodeTokensNet;
  final int generatedOutputTokens;
  final int outputChunks;
  final String requestId;
  final int compactedCount;
  final bool goalCheck;
  final bool bgTaskWakeup;
  final String editedFrom;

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
    if (elapsedMs > 0 && generated > 0) {
      return generated / (elapsedMs / 1000.0);
    }
    return null;
  }

  static NodeUsageMeta? tryParse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return null;
      return NodeUsageMeta(
        providerId: decoded['provider_id'] as String? ?? '',
        providerName: decoded['provider_name'] as String? ?? '',
        iconSlug: decoded['icon_slug'] as String? ?? '',
        modelId: decoded['model_id'] as String? ?? '',
        inputTokens: (decoded['input_tokens'] as num?)?.toInt() ?? 0,
        outputTokens: (decoded['output_tokens'] as num?)?.toInt() ?? 0,
        cachedInputTokens:
            (decoded['cached_input_tokens'] as num?)?.toInt() ?? 0,
        cacheCreationInputTokens:
            (decoded['cache_creation_input_tokens'] as num?)?.toInt() ?? 0,
        reasoningTokens: (decoded['reasoning_tokens'] as num?)?.toInt() ?? 0,
        firstTokenMs: (decoded['first_token_ms'] as num?)?.toInt() ?? 0,
        firstVisibleMs: (decoded['first_visible_ms'] as num?)?.toInt() ?? 0,
        usageEstimated: decoded['usage_estimated'] as bool? ?? false,
        costMicros: (decoded['cost_micros'] as num?)?.toInt() ?? 0,
        costKnown: decoded['cost_known'] as bool? ?? true,
        cancelled: decoded['cancelled'] as bool? ?? false,
        thinkingText: decoded['thinking_text'] as String? ?? '',
        thinkingDurationMs:
            (decoded['thinking_duration_ms'] as num?)?.toInt() ?? 0,
        elapsedMs: (decoded['elapsed_ms'] as num?)?.toInt() ?? 0,
        decodeMs: (decoded['decode_ms'] as num?)?.toInt() ?? 0,
        decodeTokens: (decoded['decode_tokens'] as num?)?.toInt() ?? 0,
        decodeTokensNet: decoded['decode_tokens_net'] as bool? ?? false,
        generatedOutputTokens:
            (decoded['generated_output_tokens'] as num?)?.toInt() ?? 0,
        outputChunks: (decoded['output_chunks'] as num?)?.toInt() ?? 0,
        requestId: decoded['request_id'] as String? ?? '',
        compactedCount: (decoded['compacted_count'] as num?)?.toInt() ?? 0,
        goalCheck: decoded['goal_check'] as bool? ?? false,
        bgTaskWakeup: decoded['bg_task_wakeup'] as bool? ?? false,
        editedFrom: decoded['edited_from'] as String? ?? '',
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

  final int requestCount;
  final int totalInputTokens;
  final int totalOutputTokens;
  final int totalCachedInputTokens;
  final int totalCacheCreationInputTokens;
  final int totalReasoningTokens;
  final int totalCostMicros;
  final bool allCostsKnown;
  final bool anyEstimated;
  final int totalElapsedMs;
  final int totalDecodeMs;
  final int totalDecodeTokens;
  final bool totalDecodeTokensNet;
  final int totalOutputChunks;
  final int firstTokenMs;
  final int firstVisibleMs;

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
