import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';

T _decodeFull<T>(Uint8List bytes, T Function(BinReader) read) {
  final r = BinReader(bytes);
  final value = read(r);
  r.finish();
  return value;
}

List<EngineDialectDescriptor> decodeDialectDescriptorsBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => r.readList(
        (r) => EngineDialectDescriptor(
          id: r.readString(),
          defaultBaseUrl: r.readString(),
          endpointPath: r.readString(),
          requiresApiKey: r.readBool(),
        ),
      ),
    );

List<EngineProviderPreset> decodeProviderPresetsBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => r.readList(
        (r) => EngineProviderPreset(
          name: r.readString(),
          dialect: r.readString(),
          defaultBaseUrl: r.readString(),
          requiresApiKey: r.readBool(),
          iconSlug: r.readString(),
        ),
      ),
    );

EngineResolvedEndpoint decodeResolvedEndpointBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EngineResolvedEndpoint(
        chatUrl: r.readString(),
        modelsUrl: r.readString(),
      ),
    );

EngineStorageStats decodeStorageStatsBin(Uint8List bytes) => _decodeFull(
  bytes,
  (r) => EngineStorageStats(
    dataDir: r.readString(),
    dbSizeBytes: r.readU64(),
    coreVersion: r.readString(),
    schemaVersion: r.readU32(),
    walModeActive: r.readBool(),
    threadCount: r.readU64(),
    nodeCount: r.readU64(),
    activeRuns: r.readU32(),
  ),
);

EngineRestoreDatabaseResult decodeRestoreDatabaseResultBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EngineRestoreDatabaseResult(
        safetyBackupPath: r.readString(),
        schemaVersion: r.readU32(),
        threadCount: r.readU64(),
        nodeCount: r.readU64(),
        restoredAttachments: r.readU32(),
        restoredProviders: r.readU32(),
      ),
    );

List<EngineStorageFileEntry> decodeStorageFilesBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => r.readList(
        (r) => EngineStorageFileEntry(
          relPath: r.readString(),
          category: EngineStorageFileCategory.parse(r.readString()),
          sizeBytes: r.readU64(),
          modifiedMs: r.readI64(),
          deletable: r.readBool(),
        ),
      ),
    );

EngineUpdateCheck decodeUpdateCheckBin(Uint8List bytes) => _decodeFull(
  bytes,
  (r) => EngineUpdateCheck(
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
  ),
);

String decodeStagedInstallApkPathBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) {
      r.readString(); // version
      return r.readString(); // android_apk_path
    });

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
      durationsS: r.readList((r) => r.readU32()),
      readsImages: r.readOptBool(),
      readsAudio: r.readOptBool(),
      readsVideo: r.readOptBool(),
      readsPdf: r.readOptBool(),
    );

EngineModelCatalogInfo? decodeOptModelCatalogInfoBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) => r.readOpt(_readModelCatalogInfo));

Map<String, EngineModelCatalogInfo> decodeModelCatalogMapBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) {
      final n = r.readLen();
      if (n == 0) return const <String, EngineModelCatalogInfo>{};
      return <String, EngineModelCatalogInfo>{
        for (var i = 0; i < n; i++) r.readString(): _readModelCatalogInfo(r),
      };
    });

List<EngineProviderModel> decodeProviderModelsBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => r.readList(
        (r) => EngineProviderModel(
          id: r.readString(),
          displayName: r.readString(),
          catalog: r.readOpt(_readModelCatalogInfo),
        ),
      ),
    );

EngineRewindPreview decodeRewindPreviewBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) {
      r.readString(); // thread_id
      final files = r.readList((r) {
        final filePath = r.readString();
        final action = EngineRewindFileAction.parse(r.readString());
        final diffText = r.readString();
        final isBinary = r.readBool();
        final hasExternalConflict = r.readBool();
        r.readString(); // current_blake3
        r.readString(); // expected_blake3
        r.readString(); // target_blake3
        r.readStrings(); // checkpoint_ids
        return EngineRewindFilePreview(
          filePath: filePath,
          action: action,
          diffText: diffText,
          isBinary: isBinary,
          hasExternalConflict: hasExternalConflict,
        );
      });
      r.readU32(); // total_checkpoints
      r.readBool(); // has_conflicts
      final activeRunBlocking = r.readBool();
      return EngineRewindPreview(
        files: files,
        activeRunBlocking: activeRunBlocking,
      );
    });

EngineRewindResult decodeRewindResultBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) {
      final restored = r.readStrings();
      r.readStrings(); // skipped_files
      r.readStrings(); // safety_checkpoint_ids
      final rewound = r.readBool();
      return EngineRewindResult(
        restoredFiles: restored,
        conversationRewound: rewound,
      );
    });

EngineRawExchange? decodeOptRawExchangeBin(Uint8List bytes) => _decodeFull(
  bytes,
  (r) => r.readOpt((r) {
    r.readString(); // request_id
    return EngineRawExchange(
      url: r.readString(),
      requestBody: r.readString(),
      response: r.readString(),
      truncated: r.readBool(),
    );
  }),
);

List<EngineChatFile> decodeChatFilesBin(Uint8List bytes) => _decodeFull(
  bytes,
  (r) => r.readList(
    (r) => EngineChatFile(
      nodeId: r.readString(),
      fromUser: r.readBool(),
      name: r.readString(),
      mimeType: r.readString(),
      sizeBytes: r.readU64(),
      blobRelPath: r.readString(),
      createdAtMs: r.readI64(),
    ),
  ),
);

EngineContextBreakdown decodeContextBreakdownBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) {
      final cats = r.readList(
        (r) => EngineContextCategory(
          kind: r.readString(),
          tokens: r.readU64(),
          count: r.readOptU32(),
          sent: r.readBool(),
        ),
      );
      final limitTokens = r.readOptU64();
      final reserveTokens = r.readU64();
      final mcp = r.readList(
        (r) => EngineMcpServerUsage(
          serverId: r.readString(),
          label: r.readString(),
          tools: r.readList(
            (r) => EngineMcpToolUsage(
              name: r.readString(),
              tokens: r.readU64(),
              deferred: r.readBool(),
              disabled: r.readBool(),
            ),
          ),
        ),
      );
      final mcpTruncated = r.readBool();
      final costMicros = r.readOptI64();
      final cacheHitPct = r.readOptU32();
      r.readBool(); // exact_tokens
      return EngineContextBreakdown(
        categories: cats,
        totalSent: cats.where((c) => c.sent).fold(0, (s, c) => s + c.tokens),
        limitTokens: limitTokens,
        reserveTokens: reserveTokens,
        mcp: mcp,
        mcpTruncated: mcpTruncated,
        estimatedRequestCostMicros: costMicros,
        promptCacheHitPct: cacheHitPct,
      );
    });

EnginePruneThreadContextResult decodePruneResultBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EnginePruneThreadContextResult(
        pruned: r.readBool(),
        tokensBefore: r.readU64(),
        tokensAfter: r.readU64(),
        targetTokens: r.readU64(),
        maskedToolCount: r.readU32(),
        excludedNodeCount: r.readU32(),
        reachedTarget: r.readBool(),
        handoffSummary: r.readOptString(),
      ),
    );

EngineInspectedRequest decodeInspectedRequestBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EngineInspectedRequest(
        method: r.readString(),
        url: r.readString(),
        dialect: r.readString(),
        model: r.readString(),
        headers: r.readList((r) => (r.readString(), r.readString())),
        bodyJson: r.readString(),
      ),
    );

List<EngineUnreadDoneEntry> decodeUnreadDoneEntriesBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => r.readList(
        (r) => EngineUnreadDoneEntry(
          threadId: r.readString(),
          latestRev: r.readI64(),
          lastViewedRev: r.readI64(),
          hasViewedRev: r.readBool(),
        ),
      ),
    );

EngineResolveContextResponse decodeResolveContextResponseBin(Uint8List bytes) =>
    _decodeFull(
      bytes,
      (r) => EngineResolveContextResponse(
        items: r.readList(
          (r) => EngineResolvedContextItem(
            kind: r.readString(),
            target: r.readString(),
            label: r.readString(),
            content: r.readString(),
            truncated: r.readBool(),
            ok: r.readBool(),
            errorDetail: r.readOptString(),
          ),
        ),
      ),
    );

List<EngineSearchHit> decodeSearchHitsBin(Uint8List bytes) => _decodeFull(
  bytes,
  (r) => r.readList(
    (r) => EngineSearchHit(
      nodeId: r.readString(),
      threadId: r.readString(),
      threadTitle: r.readString(),
      workspaceId: r.readString(),
      role: r.readString(),
      snippet: r.readString(),
      highlightRanges: r.readList(
        (r) => (start: r.readU32(), end: r.readU32()),
      ),
      createdAtMs: r.readI64(),
    ),
  ),
);

String? decodeOptDraftTextBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) => r.readOptString());

List<EngineGroundingSource> decodeThreadGroundingBin(Uint8List bytes) =>
    _decodeFull(bytes, (r) {
      final n = r.readLen();
      final out = <EngineGroundingSource>[];
      for (var i = 0; i < n; i++) {
        final nodeId = r.readString();
        final sLen = r.readLen();
        for (var j = 0; j < sLen; j++) {
          out.add(
            EngineGroundingSource(
              nodeId: nodeId,
              url: r.readString(),
              title: r.readString(),
              citedText: r.readOptString(),
            ),
          );
        }
      }
      return out;
    });
