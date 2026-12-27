part of 'api.dart';

Future<T> _requireRuntime<T>(Future<T> Function(BistreNativeBridge) call) {
  if (!BistreNativeBridge.isRuntimeInitialized) {
    return Future<T>.error(StateError('diag.runtime.not_initialized'));
  }
  return call(BistreNativeBridge.ensureInitialized());
}

Future<String> initRuntime({
  required String dataDir,
  Uint8List? vaultKey,
}) async {
  final res = await BistreNativeBridge.ensureInitialized().initRuntime(
    dataDir: dataDir,
    vaultKey: vaultKey,
  );
  BistreNativeBridge._runtimeInitialized = true;
  return res;
}

Future<Uint8List> initAndBootSnapshotBin({
  required String dataDir,
  Uint8List? vaultKey,
  int nodeWindowLimit = 80,
}) async {
  final res = await BistreNativeBridge.ensureInitialized()
      .initAndBootSnapshotBin(
        dataDir: dataDir,
        vaultKey: vaultKey,
        nodeWindowLimit: nodeWindowLimit,
      );
  BistreNativeBridge._runtimeInitialized = true;
  return res;
}

Future<void> shutdownRuntime() async {
  BistreNativeBridge._runtimeInitialized = false;
  await BistreNativeBridge.ensureInitialized().shutdownRuntime();
}

/// Reclaims idle SQLite caches and returns freed native heap pages to the OS allocator.
/// Safe no-op in pure-Dart test environments or before runtime initialization.
Future<void> reclaimIdleMemoryIfAvailable() async {
  if (!BistreNativeBridge.isRuntimeInitialized) return;
  await BistreNativeBridge.tryInstance()?.reclaimIdleMemory();
}

Future<String> rpcCall({required String method, required String paramsJson}) =>
    BistreNativeBridge.ensureInitialized().rpcCall(
      method: method,
      paramsJson: paramsJson,
    );

Future<Uint8List> rpcCallBin({
  required String method,
  required String paramsJson,
}) => BistreNativeBridge.ensureInitialized().rpcCallBin(
  method: method,
  paramsJson: paramsJson,
);

Future<Uint8List> synthesizeSpeech({
  required String providerId,
  required String modelId,
  required String text,
  String? voice,
}) => BistreNativeBridge.ensureInitialized().synthesizeSpeech(
  providerId: providerId,
  modelId: modelId,
  text: text,
  voice: voice,
);

Future<Uint8List?> getCheckpointBlob({required String checkpointId}) =>
    BistreNativeBridge.ensureInitialized().getCheckpointBlob(
      checkpointId: checkpointId,
    );

Future<String> transcribeDictationAudio({required List<int> wavBytes}) =>
    BistreNativeBridge.ensureInitialized().transcribeDictationAudio(
      wavBytes: wavBytes,
    );

Future<void> reconnectEventStream() =>
    BistreNativeBridge.ensureInitialized().reconnectEventStream();

Future<void> unsubscribeEvents() =>
    BistreNativeBridge.ensureInitialized().unsubscribeEvents();

Stream<EventFrame> subscribeEvents() =>
    BistreNativeBridge.ensureInitialized().subscribeEvents();

Uint8List providerDialectDescriptorsBin() =>
    BistreNativeBridge.ensureInitialized().providerDialectDescriptorsBin();

Uint8List providerPresetsBin() =>
    BistreNativeBridge.ensureInitialized().providerPresetsBin();

Uint8List resolveProviderEndpointBin({
  required String dialect,
  required String baseUrl,
}) => BistreNativeBridge.ensureInitialized().resolveProviderEndpointBin(
  dialect: dialect,
  baseUrl: baseUrl,
);

String defaultTitlePrompt() =>
    BistreNativeBridge.ensureInitialized().defaultTitlePrompt();

Uint8List? projectDisplayFrameBinOrNull(
  String markdown, {
  bool isStreaming = false,
}) => BistreNativeBridge.tryInstance()?.projectDisplayFrameBin(
  markdown,
  isStreaming: isStreaming,
);

Uint8List? projectDiffFrameBinOrNull(String diffText) =>
    BistreNativeBridge.tryInstance()?.projectDiffFrameBin(diffText);

String? projectMarkdownPlainTextOrNull(String markdown) =>
    BistreNativeBridge.tryInstance()?.projectMarkdownPlainText(markdown);

int? streamProjectorCreateOrNull() =>
    BistreNativeBridge.tryInstance()?.streamProjectorCreate();

Uint8List? streamProjectorPushBinOrNull(int handle, String delta) =>
    BistreNativeBridge.tryInstance()?.streamProjectorPushBin(handle, delta);

void streamProjectorResetIfAvailable(int handle) =>
    BistreNativeBridge.tryInstance()?.streamProjectorReset(handle);

void streamProjectorDestroyIfAvailable(int handle) =>
    BistreNativeBridge.tryInstance()?.streamProjectorDestroy(handle);

int? shellReducerCreateOrNull() =>
    BistreNativeBridge.tryInstance()?.shellReducerCreate();

Uint8List? shellReducerDispatchBinOrNull(int handle, Uint8List commandBytes) =>
    BistreNativeBridge.tryInstance()?.shellReducerDispatchBin(
      handle,
      commandBytes,
    );

Uint8List? shellReducerSnapshotBinOrNull(int handle) =>
    BistreNativeBridge.tryInstance()?.shellReducerSnapshotBin(handle);

void shellReducerDestroyIfAvailable(int handle) =>
    BistreNativeBridge.tryInstance()?.shellReducerDestroy(handle);

Uint8List? parseActionTriggerBinOrNull(String rawInput) =>
    BistreNativeBridge.tryInstance()?.parseActionTriggerBin(rawInput);

Uint8List? queryActionStreamBinOrNull(Uint8List requestBytes) =>
    BistreNativeBridge.tryInstance()?.queryActionStreamBin(requestBytes);

Uint8List? projectBranchCompareBinOrNull(Uint8List requestBytes) =>
    BistreNativeBridge.tryInstance()?.projectBranchCompareBin(requestBytes);

Future<String> linuxHostCall({
  required String action,
  required String argsJson,
}) =>
    _requireRuntime((b) => b.linuxHostCall(action: action, argsJson: argsJson));

Future<bool> linuxPlayWavBytes({required List<int> wavBytes}) =>
    _requireRuntime((b) => b.linuxPlayWavBytes(wavBytes: wavBytes));

Future<ClipboardAttachments> linuxClipboardAttachments() =>
    _requireRuntime((b) => b.linuxClipboardAttachments());
