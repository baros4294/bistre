part of 'api.dart';

typedef _SyncBuf1UsizeNative = BistreBuf Function(
  Pointer<Uint8> p,
  IntPtr len,
  IntPtr limit,
);
typedef _SyncBuf1UsizeDart = BistreBuf Function(
  Pointer<Uint8> p,
  int len,
  int limit,
);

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

Uint8List? tryTakePrewarmedBootSnapshotBin({
  required String dataDir,
  int nodeWindowLimit = 24,
}) {
  final bytes = BistreNativeBridge.ensureInitialized()
      .tryTakePrewarmedBootSnapshotBin(
        dataDir: dataDir,
        nodeWindowLimit: nodeWindowLimit,
      );
  if (bytes != null) {
    BistreNativeBridge._runtimeInitialized = true;
  }
  return bytes;
}

Future<Uint8List> initAndBootSnapshotBin({
  required String dataDir,
  Uint8List? vaultKey,
  int nodeWindowLimit = 24,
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

Uint8List? parseActionTriggerBinOrNull(String rawInput, {int? cursorUtf16}) =>
    BistreNativeBridge.tryInstance()?.parseActionTriggerBin(
      rawInput,
      cursorUtf16: cursorUtf16,
    );

Uint8List? queryActionStreamBinOrNull(Uint8List requestBytes) =>
    BistreNativeBridge.tryInstance()?.queryActionStreamBin(requestBytes);

Uint8List? projectBranchCompareBinOrNull(Uint8List requestBytes) =>
    BistreNativeBridge.tryInstance()?.projectBranchCompareBin(requestBytes);

Future<String> linuxHostCall({
  required String action,
  required String argsJson,
}) =>
    _requireRuntime((b) => b.linuxHostCall(action: action, argsJson: argsJson));

Future<ClipboardAttachments> linuxClipboardAttachments() =>
    _requireRuntime((b) => b.linuxClipboardAttachments());

Future<void> audioPlayWavBytes({
  required List<int> wavBytes,
  bool waitForCompletion = true,
}) => BistreNativeBridge.ensureInitialized().audioPlayWavBytes(
  wavBytes: wavBytes,
  waitForCompletion: waitForCompletion,
);

Future<void> audioStopPlayback() =>
    BistreNativeBridge.ensureInitialized().audioStopPlayback();

Future<DesktopAudioVolume> audioSetVolume({
  required double volume,
  bool muted = false,
}) => BistreNativeBridge.ensureInitialized().audioSetVolume(
  volume: volume,
  muted: muted,
);

Future<List<DesktopAudioDevice>> audioListDevices() =>
    BistreNativeBridge.ensureInitialized().audioListDevices();

Future<void> audioStartMicCapture({
  required void Function(Uint8List pcm16, double rmsLevel) onFrame,
  required void Function(String error) onError,
  void Function()? onEnded,
}) => BistreNativeBridge.ensureInitialized().audioStartMicCapture(
  onFrame: onFrame,
  onError: onError,
  onEnded: onEnded,
);

Future<void> audioStopMicCapture() =>
    BistreNativeBridge.ensureInitialized().audioStopMicCapture();

Future<DesktopAudioProbeReport> audioProbe() =>
    BistreNativeBridge.ensureInitialized().audioProbe();
