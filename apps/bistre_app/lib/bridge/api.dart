import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import '../platform/target_platform.dart';

part 'api_audio.dart';
part 'api_entrypoints.dart';
part 'api_ffi_types.dart';

/// Thin direct `dart:ffi` wrapper around `libbistre_ffi`.
class BistreNativeBridge {
  BistreNativeBridge._(this._lib);

  /// Creates a bridge bound to [lib] without eagerly resolving any FFI symbols.
  BistreNativeBridge.fromLibrary(DynamicLibrary lib) : _lib = lib;

  /// Creates a bridge with injected FFI callbacks for pure-Dart unit tests.
  BistreNativeBridge.forTesting({
    Pointer<Uint8> Function(int len)? alloc,
    void Function(Pointer<Uint8> ptr, int len)? free,
    BistreStreamPushResult Function(
      int handle,
      Pointer<Uint8> deltaPtr,
      int deltaLen,
      Pointer<Uint8> outPtr,
      int outCap,
    )?
    streamProjectorPushInto,
    int Function(int handle, Pointer<Uint8> outPtr, int outCap)?
    streamProjectorReadLastOut,
    void Function(
      int reqId,
      Pointer<NativeFunction<_EventCbNative>> eventCb,
      Pointer<NativeFunction<_AsyncCbNative>> cb,
    )?
    audioStartMicCapture,
    void Function(int reqId, Pointer<NativeFunction<_AsyncCbNative>> cb)?
    audioStopMicCapture,
    void Function(int reqId, Pointer<NativeFunction<_AsyncCbNative>> cb)?
    shutdownRuntimeFn,
    void Function(int reqId, Pointer<NativeFunction<_AsyncCbNative>> cb)?
    reclaimIdleMemoryFn,
    void Function(Pointer<NativeFunction<_EventCbNative>> cb)?
    subscribeEventsFn,
    void Function(int reqId, Pointer<NativeFunction<_AsyncCbNative>> cb)?
    unsubscribeEventsFn,
    void Function(
      int reqId,
      Pointer<Uint8> p1,
      int len1,
      Pointer<Uint8> p2,
      int len2,
      Pointer<Uint8> p3,
      int len3,
      Pointer<Uint8> p4,
      int len4,
      Pointer<NativeFunction<_AsyncCbNative>> cb,
    )?
    synthesizeSpeechFn,
  }) : _lib = DynamicLibrary.process() {
    if (alloc != null) _alloc = alloc;
    if (free != null) _free = free;
    if (streamProjectorPushInto != null) {
      _streamProjectorPushInto = streamProjectorPushInto;
    }
    if (streamProjectorReadLastOut != null) {
      _streamProjectorReadLastOut = streamProjectorReadLastOut;
    }
    if (audioStartMicCapture != null) {
      _audioStartMicCapture = audioStartMicCapture;
    }
    if (audioStopMicCapture != null) {
      _symCache[_symAudioStopMicCapture] = audioStopMicCapture;
    }
    if (shutdownRuntimeFn != null) {
      _symCache['bistre_shutdown_runtime'] = shutdownRuntimeFn;
    }
    if (reclaimIdleMemoryFn != null) {
      _symCache['bistre_reclaim_idle_memory'] = reclaimIdleMemoryFn;
    }
    if (subscribeEventsFn != null) {
      _subscribeEvents = subscribeEventsFn;
    }
    if (unsubscribeEventsFn != null) {
      _symCache['bistre_unsubscribe_events'] = unsubscribeEventsFn;
    }
    if (synthesizeSpeechFn != null) {
      _synthesizeSpeech = synthesizeSpeechFn;
    }
  }

  static BistreNativeBridge? _instance;
  static bool _probeFailed = false;
  static bool _runtimeInitialized = false;

  static bool get isInitialized => _instance != null;
  static bool get isRuntimeInitialized => _runtimeInitialized;

  final DynamicLibrary _lib;
  final Map<String, Function> _symCache = <String, Function>{};

  _SyncBuf0Dart _syncBuf0(String sym) =>
      (_symCache[sym] ??= _lib
              .lookup<NativeFunction<_SyncBuf0Native>>(sym)
              .asFunction<_SyncBuf0Dart>())
          as _SyncBuf0Dart;
  _SyncBuf1Dart _syncBuf1(String sym) =>
      (_symCache[sym] ??= _lib
              .lookup<NativeFunction<_SyncBuf1Native>>(sym)
              .asFunction<_SyncBuf1Dart>())
          as _SyncBuf1Dart;
  _SyncVoidU64Dart _syncVoidU64(String sym) =>
      (_symCache[sym] ??= _lib
              .lookup<NativeFunction<_SyncVoidU64Native>>(sym)
              .asFunction<_SyncVoidU64Dart>())
          as _SyncVoidU64Dart;
  _Async0Dart _async0(String sym) =>
      (_symCache[sym] ??= _lib
              .lookup<NativeFunction<_Async0Native>>(sym)
              .asFunction<_Async0Dart>())
          as _Async0Dart;
  _Async1Dart _async1(String sym) =>
      (_symCache[sym] ??= _lib
              .lookup<NativeFunction<_Async1Native>>(sym)
              .asFunction<_Async1Dart>())
          as _Async1Dart;
  _Async2Dart _async2(String sym) =>
      (_symCache[sym] ??= _lib
              .lookup<NativeFunction<_Async2Native>>(sym)
              .asFunction<_Async2Dart>())
          as _Async2Dart;

  late _AllocDart _alloc = _lib.lookupFunction<_AllocNative, _AllocDart>(
    'bistre_alloc_bytes',
  );
  late _FreeDart _free = _lib.lookupFunction<_FreeNative, _FreeDart>(
    'bistre_free_bytes',
  );
  late final _SyncBuf2Dart _resolveEndpointBin = _lib
      .lookupFunction<_SyncBuf2Native, _SyncBuf2Dart>(
        'bistre_resolve_provider_endpoint_bin',
      );
  late final _SyncBuf1FlagDart _projectDisplayFrameBin = _lib
      .lookupFunction<_SyncBuf1FlagNative, _SyncBuf1FlagDart>(
        'bistre_project_display_frame_bin',
      );
  late final _SyncU64VoidDart _streamProjectorCreate = _lib
      .lookupFunction<_SyncU64VoidNative, _SyncU64VoidDart>(
        'bistre_stream_projector_create',
      );
  late _SyncStreamPushIntoDart _streamProjectorPushInto = _lib
      .lookupFunction<_SyncStreamPushIntoNative, _SyncStreamPushIntoDart>(
        'bistre_stream_projector_push_into',
      );
  late _SyncStreamReadOutDart _streamProjectorReadLastOut = _lib
      .lookupFunction<_SyncStreamReadOutNative, _SyncStreamReadOutDart>(
        'bistre_stream_projector_read_last_out',
      );
  _StreamProjectorScratchPool? _streamScratch;
  late final _Async2UsizeDart _initAndBootSnapshotBin = _lib
      .lookupFunction<_Async2UsizeNative, _Async2UsizeDart>(
        'bistre_init_and_boot_snapshot_bin',
      );
  late final _SyncBuf1UsizeDart _tryTakePrewarmedBootSnapshotBin = _lib
      .lookupFunction<_SyncBuf1UsizeNative, _SyncBuf1UsizeDart>(
        'bistre_try_take_prewarmed_boot_snapshot_bin',
      );
  late final _SyncBuf1UsizeDart _parseActionTriggerBin = _lib
      .lookupFunction<_SyncBuf1UsizeNative, _SyncBuf1UsizeDart>(
        'bistre_parse_action_trigger_bin',
      );
  late _Async4Dart _synthesizeSpeech = _lib
      .lookupFunction<_Async4Native, _Async4Dart>('bistre_synthesize_speech');
  late _SubscribeDart _subscribeEvents = _lib
      .lookupFunction<_SubscribeNative, _SubscribeDart>(
        'bistre_subscribe_events',
      );
  late final _Async1FlagDart? _audioPlayWavBytes =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_Async1FlagNative, _Async1FlagDart>(
          'bistre_audio_play_wav_bytes',
        )
      : null;
  late final _AsyncFloatFlagDart? _audioSetVolume =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_AsyncFloatFlagNative, _AsyncFloatFlagDart>(
          'bistre_audio_set_volume',
        )
      : null;
  late _AsyncEventCbDart? _audioStartMicCapture =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_AsyncEventCbNative, _AsyncEventCbDart>(
          'bistre_audio_start_mic_capture',
        )
      : null;
  static const String _symAudioStopPlayback = 'bistre_audio_stop_playback';
  static const String _symAudioListDevices = 'bistre_audio_list_devices';
  static const String _symAudioStopMicCapture = 'bistre_audio_stop_mic_capture';
  int _eventStreamGen = 0;
  int _micSessionGen = 0;
  final Set<NativeCallable<_EventCbNative>> _activeMicCallables =
      <NativeCallable<_EventCbNative>>{};

  bool get debugHasStreamScratch => _streamScratch != null;
  int get debugActiveMicCallableCount => _activeMicCallables.length;

  late final NativeCallable<_AsyncCbNative> _asyncCallable =
      NativeCallable<_AsyncCbNative>.listener(_onAsyncResult);
  int _nextReqId = 1;
  final Map<int, Completer<(int, Uint8List)>> _pending =
      <int, Completer<(int, Uint8List)>>{};

  static BistreNativeBridge ensureInitialized({String? libraryPath}) {
    final existing = _instance;
    if (existing != null) return existing;
    final lib = _openNativeLibrary(libraryPath: libraryPath);
    _probeFailed = false;
    return _instance = BistreNativeBridge._(lib);
  }

  /// Returns an initialized bridge if the native shared library can be loaded,
  /// or `null` in pure-Dart unit test environments without a compiled `.so`.
  static BistreNativeBridge? tryInstance() {
    final existing = _instance;
    if (existing != null) return existing;
    if (_probeFailed) return null;
    try {
      return ensureInitialized();
    } on ArgumentError {
      _probeFailed = true;
      return null;
    } on UnsupportedError {
      _probeFailed = true;
      return null;
    }
  }

  void _onAsyncResult(int reqId, int status, Pointer<Uint8> ptr, int len) {
    final bytes = _takeBytes(ptr, len);
    final completer = _pending.remove(reqId);
    if (completer != null && !completer.isCompleted) {
      completer.complete((status, bytes));
    }
  }

  Uint8List _takeBytes(Pointer<Uint8> ptr, int len) {
    if (ptr == nullptr || len <= 0) return Uint8List(0);
    try {
      return Uint8List.fromList(ptr.asTypedList(len));
    } finally {
      _free(ptr, len);
    }
  }

  Uint8List _takeBufBytes(BistreBuf buf) => _takeBytes(buf.ptr, buf.len);
  String _takeString(BistreBuf buf) => utf8.decode(_takeBufBytes(buf));

  (Pointer<Uint8>, int) _copyBytes(List<int> bytes) {
    if (bytes.isEmpty) return (nullptr, 0);
    final ptr = _alloc(bytes.length);
    if (ptr == nullptr) {
      throw StateError(
        'Native buffer allocation failed for ${bytes.length} bytes.',
      );
    }
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return (ptr, bytes.length);
  }

  (Pointer<Uint8>, int) _copyUtf8(String value) =>
      _copyBytes(utf8.encode(value));

  void _release((Pointer<Uint8>, int) slice) {
    if (slice.$1 != nullptr && slice.$2 > 0) _free(slice.$1, slice.$2);
  }

  T _withBytes<T>(List<int> bytes, T Function(Pointer<Uint8>, int) fn) {
    final s = _copyBytes(bytes);
    try {
      return fn(s.$1, s.$2);
    } finally {
      _release(s);
    }
  }

  T _withUtf8<T>(String value, T Function(Pointer<Uint8>, int) fn) =>
      _withBytes(utf8.encode(value), fn);

  T _withUtf8Pair<T>(
    String a,
    String b,
    T Function(Pointer<Uint8>, int, Pointer<Uint8>, int) fn,
  ) => _withUtf8(a, (p1, l1) => _withUtf8(b, (p2, l2) => fn(p1, l1, p2, l2)));

  Future<(int, Uint8List)> _invokeAsync(
    void Function(int reqId, Pointer<NativeFunction<_AsyncCbNative>> cb) call,
  ) {
    final id = _nextReqId++;
    final completer = Completer<(int, Uint8List)>();
    _pending[id] = completer;
    call(id, _asyncCallable.nativeFunction);
    return completer.future;
  }

  Future<Uint8List> _expectBytes(Future<(int, Uint8List)> future) async {
    final (status, bytes) = await future;
    if (status == _kStatusOk) return bytes;
    throw StateError(utf8.decode(bytes));
  }

  Future<String> _expectString(Future<(int, Uint8List)> future) async =>
      utf8.decode(await _expectBytes(future));

  Future<void> _expectVoid(Future<(int, Uint8List)> future) async {
    await _expectBytes(future);
  }

  Uint8List providerDialectDescriptorsBin() =>
      _takeBufBytes(_syncBuf0('bistre_provider_dialect_descriptors_bin')());
  Uint8List providerPresetsBin() =>
      _takeBufBytes(_syncBuf0('bistre_provider_presets_bin')());
  String defaultTitlePrompt() =>
      _takeString(_syncBuf0('bistre_default_title_prompt')());

  Uint8List resolveProviderEndpointBin({
    required String dialect,
    required String baseUrl,
  }) => _withUtf8Pair(
    dialect,
    baseUrl,
    (d, dl, u, ul) => _takeBufBytes(_resolveEndpointBin(d, dl, u, ul)),
  );

  Uint8List projectDisplayFrameBin(
    String markdown, {
    bool isStreaming = false,
  }) => _withUtf8(
    markdown,
    (p, l) => _takeBufBytes(_projectDisplayFrameBin(p, l, isStreaming ? 1 : 0)),
  );

  Uint8List _syncBytes1(String sym, List<int> bytes) {
    final fn = _syncBuf1(sym);
    return _withBytes(bytes, (p, l) => _takeBufBytes(fn(p, l)));
  }

  Future<Uint8List> _callAsync2Bytes(String sym, String a, String b) {
    final fn = _async2(sym);
    return _withUtf8Pair(
      a,
      b,
      (p1, l1, p2, l2) =>
          _expectBytes(_invokeAsync((id, cb) => fn(id, p1, l1, p2, l2, cb))),
    );
  }

  Future<String> _callAsync2Str(String sym, String a, String b) async =>
      utf8.decode(await _callAsync2Bytes(sym, a, b));

  Uint8List projectDiffFrameBin(String diffText) =>
      _syncBytes1('bistre_project_diff_frame_bin', utf8.encode(diffText));

  String projectMarkdownPlainText(String markdown) => utf8.decode(
    _syncBytes1('bistre_project_markdown_plain_text', utf8.encode(markdown)),
  );

  int streamProjectorCreate() => _streamProjectorCreate();
  Uint8List streamProjectorPushBin(int handle, String delta) {
    final pool = _streamScratch ??= _StreamProjectorScratchPool(_alloc, _free);
    return pool.push(
      handle,
      delta,
      _streamProjectorPushInto,
      _streamProjectorReadLastOut,
    );
  }

  void streamProjectorReset(int handle) =>
      _syncVoidU64('bistre_stream_projector_reset')(handle);
  void streamProjectorDestroy(int handle) =>
      _syncVoidU64('bistre_stream_projector_destroy')(handle);

  Uint8List parseActionTriggerBin(String rawInput, {int? cursorUtf16}) =>
      _withUtf8(
        rawInput,
        (p, l) =>
            _takeBufBytes(_parseActionTriggerBin(p, l, cursorUtf16 ?? -1)),
      );
  Uint8List queryActionStreamBin(Uint8List requestBytes) =>
      _syncBytes1('bistre_query_action_stream_bin', requestBytes);
  Uint8List projectBranchCompareBin(Uint8List requestBytes) =>
      _syncBytes1('bistre_project_branch_compare_bin', requestBytes);

  Future<String> initRuntime({required String dataDir, Uint8List? vaultKey}) {
    final fn = _async2('bistre_init_runtime');
    return _withUtf8(
      dataDir,
      (dp, dl) => _withBytes(
        vaultKey ?? const <int>[],
        (kp, kl) =>
            _expectString(_invokeAsync((id, cb) => fn(id, dp, dl, kp, kl, cb))),
      ),
    );
  }

  Uint8List? tryTakePrewarmedBootSnapshotBin({
    required String dataDir,
    int nodeWindowLimit = 24,
  }) {
    final bytes = _withUtf8(
      dataDir,
      (dp, dl) => _takeBufBytes(
        _tryTakePrewarmedBootSnapshotBin(dp, dl, nodeWindowLimit),
      ),
    );
    return bytes.isEmpty ? null : bytes;
  }

  Future<Uint8List> initAndBootSnapshotBin({
    required String dataDir,
    Uint8List? vaultKey,
    int nodeWindowLimit = 80,
  }) => _withUtf8(
    dataDir,
    (dp, dl) => _withBytes(
      vaultKey ?? const <int>[],
      (kp, kl) => _expectBytes(
        _invokeAsync(
          (id, cb) =>
              _initAndBootSnapshotBin(id, dp, dl, kp, kl, nodeWindowLimit, cb),
        ),
      ),
    ),
  );

  Future<void> shutdownRuntime() async {
    try {
      await _expectVoid(_invokeAsync(_async0('bistre_shutdown_runtime')));
    } finally {
      _streamScratch?.dispose();
      _streamScratch = null;
    }
  }

  Future<void> reclaimIdleMemory() async {
    try {
      await _expectVoid(_invokeAsync(_async0('bistre_reclaim_idle_memory')));
    } finally {
      _streamScratch?.dispose();
      _streamScratch = null;
    }
  }

  Future<void> reconnectEventStream() =>
      _expectVoid(_invokeAsync(_async0('bistre_reconnect_event_stream')));
  Future<void> unsubscribeEvents() =>
      _expectVoid(_invokeAsync(_async0('bistre_unsubscribe_events')));

  Future<String> rpcCall({
    required String method,
    required String paramsJson,
  }) => _callAsync2Str('bistre_rpc_call', method, paramsJson);

  Future<Uint8List> rpcCallBin({
    required String method,
    required String paramsJson,
  }) => _callAsync2Bytes('bistre_rpc_call_bin', method, paramsJson);

  Future<Uint8List> synthesizeSpeech({
    required String providerId,
    required String modelId,
    required String text,
    String? voice,
  }) {
    (Pointer<Uint8>, int) p = (nullptr, 0);
    (Pointer<Uint8>, int) m = (nullptr, 0);
    (Pointer<Uint8>, int) t = (nullptr, 0);
    (Pointer<Uint8>, int) v = (nullptr, 0);
    try {
      p = _copyUtf8(providerId);
      m = _copyUtf8(modelId);
      t = _copyUtf8(text);
      if (voice != null) v = _copyUtf8(voice);
      return _expectBytes(
        _invokeAsync(
          (id, cb) => _synthesizeSpeech(
            id,
            p.$1,
            p.$2,
            m.$1,
            m.$2,
            t.$1,
            t.$2,
            v.$1,
            v.$2,
            cb,
          ),
        ),
      );
    } finally {
      _release(p);
      _release(m);
      _release(t);
      _release(v);
    }
  }

  Future<String> transcribeDictationAudio({required List<int> wavBytes}) {
    final fn = _async1('bistre_transcribe_dictation_audio');
    return _withBytes(
      wavBytes,
      (p, l) => _expectString(_invokeAsync((id, cb) => fn(id, p, l, cb))),
    );
  }

  Future<void> sendLiveVoicePcmChunk({
    required String sessionId,
    required List<int> pcmBytes,
  }) {
    final fn = _async2('bistre_send_live_voice_pcm_chunk');
    return _withUtf8(
      sessionId,
      (sp, sl) => _withBytes(
        pcmBytes,
        (bp, bl) =>
            _expectVoid(_invokeAsync((id, cb) => fn(id, sp, sl, bp, bl, cb))),
      ),
    );
  }

  Stream<EventFrame> subscribeEvents() {
    final gen = ++_eventStreamGen;
    late final StreamController<EventFrame> controller;
    NativeCallable<_EventCbNative>? callable;
    void closeCallable() {
      final current = callable;
      if (current == null) return;
      callable = null;
      current.close();
    }

    controller = StreamController<EventFrame>(
      onListen: () {
        callable = NativeCallable<_EventCbNative>.listener((
          int kind,
          Pointer<Uint8> ptr,
          int len,
        ) {
          final bytes = _takeBytes(ptr, len);
          if (kind == _kEventClosed) {
            closeCallable();
            if (!controller.isClosed) unawaited(controller.close());
            return;
          }
          if (!controller.isClosed) {
            controller.add(_decodeNativeEventFrame(kind, bytes));
          }
        });
        _subscribeEvents(callable!.nativeFunction);
      },
      onCancel: () {
        if (_eventStreamGen == gen) {
          unawaited(unsubscribeEvents());
        }
      },
    );
    return controller.stream;
  }

  Future<String> linuxHostCall({
    required String action,
    required String argsJson,
  }) {
    if (!kTargetIsLinux) throw UnsupportedError('bistre_linux_host_call');
    return _callAsync2Str('bistre_linux_host_call', action, argsJson);
  }

  Future<ClipboardAttachments> linuxClipboardAttachments() async {
    if (!kTargetIsLinux) {
      throw UnsupportedError('bistre_linux_clipboard_attachments');
    }
    final bytes = await _expectBytes(
      _invokeAsync(_async0('bistre_linux_clipboard_attachments')),
    );
    if (bytes.length < 4) {
      return const ClipboardAttachments(files: <String>[]);
    }
    final bd = ByteData.sublistView(bytes);
    final filesLen = bd.getUint32(0, Endian.little);
    final filesEnd = (4 + filesLen).clamp(4, bytes.length);
    final decoded = jsonDecode(utf8.decode(bytes.sublist(4, filesEnd)));
    final files = decoded is List
        ? decoded.whereType<String>().toList()
        : const <String>[];
    final png = filesEnd < bytes.length ? bytes.sublist(filesEnd) : null;
    return ClipboardAttachments(files: files, png: png);
  }
}
