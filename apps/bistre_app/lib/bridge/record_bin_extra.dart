import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_local_stt_records.dart';
import 'engine_records.dart';
import 'engine_usage.dart';
import 'snapshot_bin_fields.dart'
    show readChatFilesBin, readGroundingBin, readSearchHitBin;

EngineDialectDescriptor _readDialectDescriptor(BinReader r) =>
    EngineDialectDescriptor(
      id: r.readString(),
      defaultBaseUrl: r.readString(),
      endpointPath: r.readString(),
      requiresApiKey: r.readBool(),
    );

List<EngineDialectDescriptor> decodeDialectDescriptorsBin(Uint8List bytes) =>
    decodeBinList(bytes, _readDialectDescriptor);

EngineProviderPreset _readProviderPreset(BinReader r) => EngineProviderPreset(
  name: r.readString(),
  dialect: r.readString(),
  defaultBaseUrl: r.readString(),
  requiresApiKey: r.readBool(),
  iconSlug: r.readString(),
);

List<EngineProviderPreset> decodeProviderPresetsBin(Uint8List bytes) =>
    decodeBinList(bytes, _readProviderPreset);

EngineResolvedEndpoint _readResolvedEndpoint(BinReader r) =>
    EngineResolvedEndpoint(chatUrl: r.readString(), modelsUrl: r.readString());

EngineResolvedEndpoint decodeResolvedEndpointBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readResolvedEndpoint);

EngineStorageStats _readStorageStats(BinReader r) => EngineStorageStats(
  dataDir: r.readString(),
  dbSizeBytes: r.readU64(),
  coreVersion: r.readString(),
  schemaVersion: r.readU32(),
  walModeActive: r.readBool(),
  threadCount: r.readU64(),
  nodeCount: r.readU64(),
  activeRuns: r.readU32(),
);

EngineStorageStats decodeStorageStatsBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readStorageStats);

EngineRestoreDatabaseResult _readRestoreDatabaseResult(BinReader r) =>
    EngineRestoreDatabaseResult(
      safetyBackupPath: r.readString(),
      schemaVersion: r.readU32(),
      threadCount: r.readU64(),
      nodeCount: r.readU64(),
      restoredAttachments: r.readU32(),
      restoredProviders: r.readU32(),
    );

EngineRestoreDatabaseResult decodeRestoreDatabaseResultBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readRestoreDatabaseResult);

EngineStorageFileEntry _readStorageFileEntry(BinReader r) =>
    EngineStorageFileEntry(
      relPath: r.readString(),
      category: EngineStorageFileCategory.parse(r.readString()),
      sizeBytes: r.readU64(),
      modifiedMs: r.readI64(),
      deletable: r.readBool(),
    );

List<EngineStorageFileEntry> decodeStorageFilesBin(Uint8List bytes) =>
    decodeBinList(bytes, _readStorageFileEntry);

EngineUpdateCheck _readUpdateCheck(BinReader r) => EngineUpdateCheck(
  currentVersion: r.readString(),
  latestVersion: r.readString(),
  updateAvailable: r.readBool(),
  track: r.readString(),
  ownershipMode: r.readString(),
  signatureVerified: r.readBool(),
  activeRunsBlocking: r.readBool(),
  releaseNotes: r.readString(),
  downloadUrl: r.readString(),
  sha256Hex: r.readString(),
  downloadSizeBytes: r.readU64(),
  checkedAtMs: r.readI64(),
);

EngineUpdateCheck decodeUpdateCheckBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readUpdateCheck);

String decodeStagedInstallApkPathBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final path = r.readString();
  r.finish();
  return path;
}

int _readU32(BinReader r) => r.readU32();

EngineModelCatalogInfo _readModelCatalogInfo(BinReader r) =>
    EngineModelCatalogInfo(
      contextWindow: r.readOptU32(),
      maxOutputTokens: r.readOptU32(),
      inputPerMtokMicros: r.readOptI64(),
      outputPerMtokMicros: r.readOptI64(),
      cachedInputPerMtokMicros: r.readOptI64(),
      cacheWritePerMtokMicros: r.readOptI64(),
      cacheWrite1hPerMtokMicros: r.readOptI64(),
      reasoningPerMtokMicros: r.readOptI64(),
      reasoning: r.readOptBool(),
      supportsTools: r.readOptBool(),
      effortLevels: r.readStrings(),
      writesText: r.readBool(),
      writesImages: r.readBool(),
      writesVideo: r.readBool(),
      writesAudio: r.readBool(),
      writesEmbeddings: r.readBool(),
      defaultVoice: r.readOptString(),
      aspectRatios: r.readStrings(),
      resolutions: r.readStrings(),
      durationsS: r.readList(_readU32),
      readsImages: r.readOptBool(),
      readsAudio: r.readOptBool(),
      readsVideo: r.readOptBool(),
      readsPdf: r.readOptBool(),
    );

EngineModelCatalogInfo? decodeOptModelCatalogInfoBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final value = r.readOpt(_readModelCatalogInfo);
  r.finish();
  return value;
}

Map<String, EngineModelCatalogInfo> decodeModelCatalogMapBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final n = r.readLen();
  final map = n == 0
      ? const <String, EngineModelCatalogInfo>{}
      : <String, EngineModelCatalogInfo>{
          for (var i = 0; i < n; i++) r.readString(): _readModelCatalogInfo(r),
        };
  r.finish();
  return map;
}

EngineProviderModel _readProviderModel(BinReader r) => EngineProviderModel(
  id: r.readString(),
  displayName: r.readString(),
  catalog: r.readOpt(_readModelCatalogInfo),
);

List<EngineProviderModel> decodeProviderModelsBin(Uint8List bytes) =>
    decodeBinList(bytes, _readProviderModel);

EngineRewindFilePreview _readRewindFilePreview(BinReader r) =>
    EngineRewindFilePreview(
      filePath: r.readString(),
      action: EngineRewindFileAction.parse(r.readString()),
      diffText: r.readString(),
      isBinary: r.readBool(),
      hasExternalConflict: r.readBool(),
    );

EngineRewindPreview decodeRewindPreviewBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final files = r.readList(_readRewindFilePreview);
  final activeRunBlocking = r.readBool();
  r.finish();
  return EngineRewindPreview(
    files: files,
    activeRunBlocking: activeRunBlocking,
  );
}

EngineRewindResult decodeRewindResultBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final restored = r.readStrings();
  final rewound = r.readBool();
  r.finish();
  return EngineRewindResult(
    restoredFiles: restored,
    conversationRewound: rewound,
  );
}

EngineRawExchange _readRawExchange(BinReader r) => EngineRawExchange(
  url: r.readString(),
  requestBody: r.readString(),
  response: r.readString(),
  truncated: r.readBool(),
);

EngineRawExchange? decodeOptRawExchangeBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final value = r.readOpt(_readRawExchange);
  r.finish();
  return value;
}

List<EngineChatFile> decodeChatFilesBin(Uint8List bytes) =>
    decodeBinFull(bytes, readChatFilesBin);

EngineContextCategory _readContextCategory(BinReader r) =>
    EngineContextCategory(
      kind: r.readString(),
      tokens: r.readU64(),
      count: r.readOptU32(),
      sent: r.readBool(),
    );

EngineMcpToolUsage _readMcpToolUsage(BinReader r) => EngineMcpToolUsage(
  name: r.readString(),
  tokens: r.readU64(),
  deferred: r.readBool(),
  disabled: r.readBool(),
);

EngineMcpServerUsage _readMcpServerUsage(BinReader r) => EngineMcpServerUsage(
  serverId: r.readString(),
  label: r.readString(),
  tools: r.readList(_readMcpToolUsage),
);

EngineContextBreakdown decodeContextBreakdownBin(Uint8List bytes) {
  final r = BinReader(bytes);
  final cats = r.readList(_readContextCategory);
  var totalSent = 0;
  for (final c in cats) {
    if (c.sent) totalSent += c.tokens;
  }
  final limitTokens = r.readOptU64();
  final mcp = r.readList(_readMcpServerUsage);
  final mcpTruncated = r.readBool();
  final costMicros = r.readOptI64();
  final cacheHitPct = r.readOptU32();
  r.finish();
  return EngineContextBreakdown(
    categories: cats,
    totalSent: totalSent,
    limitTokens: limitTokens,
    mcp: mcp,
    mcpTruncated: mcpTruncated,
    estimatedRequestCostMicros: costMicros,
    promptCacheHitPct: cacheHitPct,
  );
}

EnginePruneThreadContextResult _readPruneResult(BinReader r) =>
    EnginePruneThreadContextResult(
      pruned: r.readBool(),
      tokensBefore: r.readU64(),
      tokensAfter: r.readU64(),
      targetTokens: r.readU64(),
      maskedToolCount: r.readU32(),
      excludedNodeCount: r.readU32(),
      reachedTarget: r.readBool(),
      handoffSummary: r.readOptString(),
    );

EnginePruneThreadContextResult decodePruneResultBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readPruneResult);

(String, String) _readHeaderPair(BinReader r) =>
    (r.readString(), r.readString());

EngineInspectedRequest _readInspectedRequest(BinReader r) =>
    EngineInspectedRequest(
      method: r.readString(),
      url: r.readString(),
      dialect: r.readString(),
      model: r.readString(),
      headers: r.readList(_readHeaderPair),
      bodyJson: r.readString(),
    );

EngineInspectedRequest decodeInspectedRequestBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readInspectedRequest);

EngineUnreadDoneEntry _readUnreadDoneEntry(BinReader r) =>
    EngineUnreadDoneEntry(
      threadId: r.readString(),
      latestRev: r.readI64(),
      lastViewedRev: r.readI64(),
      hasViewedRev: r.readBool(),
    );

List<EngineUnreadDoneEntry> decodeUnreadDoneEntriesBin(Uint8List bytes) =>
    decodeBinList(bytes, _readUnreadDoneEntry);

EngineResolvedContextItem _readResolvedContextItem(BinReader r) =>
    EngineResolvedContextItem(
      kind: r.readString(),
      target: r.readString(),
      label: r.readString(),
      content: r.readString(),
      truncated: r.readBool(),
      ok: r.readBool(),
      errorDetail: r.readOptString(),
    );

EngineResolveContextResponse decodeResolveContextResponseBin(Uint8List bytes) =>
    EngineResolveContextResponse(
      items: decodeBinList(bytes, _readResolvedContextItem),
    );

List<EngineSearchHit> decodeSearchHitsBin(Uint8List bytes) =>
    decodeBinList(bytes, readSearchHitBin);

List<EngineGroundingSource> decodeThreadGroundingBin(Uint8List bytes) =>
    decodeBinFull(bytes, readGroundingBin);

EngineLocalSttProgress _readLocalSttProgress(BinReader r) =>
    EngineLocalSttProgress(
      modelId: r.readString(),
      downloadedBytes: r.readU64(),
      totalBytes: r.readU64(),
      percent: r.readU8(),
      state: EngineLocalSttInstallState.parse(r.readString()),
    );

EngineLocalSttModel _readLocalSttModel(BinReader r) => EngineLocalSttModel(
  id: r.readString(),
  tier: EngineLocalSttTier.parse(r.readString()),
  displayLabel: r.readString(),
  sizeBytes: r.readU64(),
  state: EngineLocalSttInstallState.parse(r.readString()),
  installedBytes: r.readU64(),
  progress: r.readOpt(_readLocalSttProgress),
  lastError: r.readOptString(),
);

EngineLocalSttStatus _readLocalSttStatus(BinReader r) => EngineLocalSttStatus(
  selectedModelId: r.readString(),
  activeLoadedModelId: r.readOptString(),
  runtimeInstalled: r.readBool(),
  totalDiskBytes: r.readU64(),
  models: r.readList(_readLocalSttModel),
);

EngineLocalSttStatus decodeLocalSttStatusBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readLocalSttStatus);

WalletUsageBucket _readWalletUsageBucket(BinReader r) => WalletUsageBucket(
  key: r.readString(),
  requests: r.readU64(),
  inputTokens: r.readU64(),
  outputTokens: r.readU64(),
  costMicros: r.readI64(),
);

WalletDailyUsage _readWalletDailyUsage(BinReader r) => WalletDailyUsage(
  dayUtc: r.readString(),
  requests: r.readU64(),
  inputTokens: r.readU64(),
  outputTokens: r.readU64(),
  costMicros: r.readI64(),
);

WalletSpendBreakdown _readWalletSpendBreakdown(BinReader r) =>
    WalletSpendBreakdown(
      totalRequests: r.readU64(),
      totalInputTokens: r.readU64(),
      totalOutputTokens: r.readU64(),
      totalCostMicros: r.readI64(),
      byModel: List<WalletUsageBucket>.unmodifiable(
        r.readList(_readWalletUsageBucket),
      ),
      byProvider: List<WalletUsageBucket>.unmodifiable(
        r.readList(_readWalletUsageBucket),
      ),
      byPurpose: List<WalletUsageBucket>.unmodifiable(
        r.readList(_readWalletUsageBucket),
      ),
      byDay: List<WalletDailyUsage>.unmodifiable(
        r.readList(_readWalletDailyUsage),
      ),
    );

WalletSpendBreakdown decodeWalletSpendBreakdownBin(Uint8List bytes) =>
    decodeBinFull(bytes, _readWalletSpendBreakdown);

({String threadId, String text, int updatedAtMs}) _readDraftRecord(
  BinReader r,
) => (threadId: r.readString(), text: r.readString(), updatedAtMs: r.readI64());

({String threadId, String text, int updatedAtMs}) decodeDraftRecordBin(
  Uint8List bytes,
) => decodeBinFull(bytes, _readDraftRecord);
