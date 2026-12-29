import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

part 'api_audio.dart';
part 'api_entrypoints.dart';
part 'api_ffi_types.dart';

/// Thin direct `dart:ffi` wrapper around `libbistre_ffi`.
class BistreNativeBridge {
  BistreNativeBridge._(this._lib);

  /// Creates a bridge bound to [lib] without eagerly resolving any FFI symbols.
  BistreNativeBridge.fromLibrary(DynamicLibrary lib) : _lib = lib;

  static BistreNativeBridge? _instance;
  static bool _probeFailed = false;
  static bool _runtimeInitialized = false;

  static bool get isInitialized => _instance != null;
  static bool get isRuntimeInitialized => _runtimeInitialized;

  @visibleForTesting
  static void resetForTesting() {
    _instance?._streamScratch?.dispose();
    _instance = null;
    _probeFailed = false;
    _runtimeInitialized = false;
  }

  @visibleForTesting
  static int get debugStreamProjectorAllocCount =>
      _instance?._streamScratch?.allocCount ?? 0;

  final DynamicLibrary _lib;

  late final _AllocDart _alloc = _lib.lookupFunction<_AllocNative, _AllocDart>(
    'bistre_alloc_bytes',
  );
  late final _FreeDart _free = _lib.lookupFunction<_FreeNative, _FreeDart>(
    'bistre_free_bytes',
  );
  late final _SyncBuf0Dart _dialectsBin = _lib
      .lookupFunction<_SyncBuf0Native, _SyncBuf0Dart>(
        'bistre_provider_dialect_descriptors_bin',
      );
  late final _SyncBuf0Dart _presetsBin = _lib
      .lookupFunction<_SyncBuf0Native, _SyncBuf0Dart>(
        'bistre_provider_presets_bin',
      );
  late final _SyncBuf2Dart _resolveEndpointBin = _lib
      .lookupFunction<_SyncBuf2Native, _SyncBuf2Dart>(
        'bistre_resolve_provider_endpoint_bin',
      );
  late final _SyncBuf0Dart _defaultTitlePrompt = _lib
      .lookupFunction<_SyncBuf0Native, _SyncBuf0Dart>(
        'bistre_default_title_prompt',
      );
  late final _SyncBuf1FlagDart _projectDisplayFrameBin = _lib
      .lookupFunction<_SyncBuf1FlagNative, _SyncBuf1FlagDart>(
        'bistre_project_display_frame_bin',
      );
  late final _SyncBuf1Dart _projectDiffFrameBin = _lib
      .lookupFunction<_SyncBuf1Native, _SyncBuf1Dart>(
        'bistre_project_diff_frame_bin',
      );
  late final _SyncBuf1Dart _projectMarkdownPlainText = _lib
      .lookupFunction<_SyncBuf1Native, _SyncBuf1Dart>(
        'bistre_project_markdown_plain_text',
      );
  late final _SyncU64VoidDart _streamProjectorCreate = _lib
      .lookupFunction<_SyncU64VoidNative, _SyncU64VoidDart>(
        'bistre_stream_projector_create',
      );
  late final _SyncStreamPushIntoDart _streamProjectorPushInto = _lib
      .lookupFunction<_SyncStreamPushIntoNative, _SyncStreamPushIntoDart>(
        'bistre_stream_projector_push_into',
      );
  late final _SyncStreamReadOutDart _streamProjectorReadLastOut = _lib
      .lookupFunction<_SyncStreamReadOutNative, _SyncStreamReadOutDart>(
        'bistre_stream_projector_read_last_out',
      );
  _StreamProjectorScratchPool? _streamScratch;
  late final _SyncVoidU64Dart _streamProjectorReset = _lib
      .lookupFunction<_SyncVoidU64Native, _SyncVoidU64Dart>(
        'bistre_stream_projector_reset',
      );
  late final _SyncVoidU64Dart _streamProjectorDestroy = _lib
      .lookupFunction<_SyncVoidU64Native, _SyncVoidU64Dart>(
        'bistre_stream_projector_destroy',
      );
  late final _SyncBuf1Dart _parseActionTriggerBin = _lib
      .lookupFunction<_SyncBuf1Native, _SyncBuf1Dart>(
        'bistre_parse_action_trigger_bin',
      );
  late final _SyncBuf1Dart _queryActionStreamBin = _lib
      .lookupFunction<_SyncBuf1Native, _SyncBuf1Dart>(
        'bistre_query_action_stream_bin',
      );
  late final _SyncBuf1Dart _projectBranchCompareBin = _lib
      .lookupFunction<_SyncBuf1Native, _SyncBuf1Dart>(
        'bistre_project_branch_compare_bin',
      );
  late final _Async2Dart _initRuntime = _lib
      .lookupFunction<_Async2Native, _Async2Dart>('bistre_init_runtime');
  late final _Async2UsizeDart _initAndBootSnapshotBin = _lib
      .lookupFunction<_Async2UsizeNative, _Async2UsizeDart>(
        'bistre_init_and_boot_snapshot_bin',
      );
  late final _Async0Dart _shutdownRuntime = _lib
      .lookupFunction<_Async0Native, _Async0Dart>('bistre_shutdown_runtime');
  late final _Async0Dart _reclaimIdleMemory = _lib
      .lookupFunction<_Async0Native, _Async0Dart>('bistre_reclaim_idle_memory');
  late final _Async2Dart _rpcCall = _lib
      .lookupFunction<_Async2Native, _Async2Dart>('bistre_rpc_call');
  late final _Async2Dart _rpcCallBin = _lib
      .lookupFunction<_Async2Native, _Async2Dart>('bistre_rpc_call_bin');
  late final _Async4Dart _synthesizeSpeech = _lib
      .lookupFunction<_Async4Native, _Async4Dart>('bistre_synthesize_speech');
  late final _Async1Dart _getCheckpointBlob = _lib
      .lookupFunction<_Async1Native, _Async1Dart>('bistre_get_checkpoint_blob');
  late final _Async1Dart _transcribeDictation = _lib
      .lookupFunction<_Async1Native, _Async1Dart>(
        'bistre_transcribe_dictation_audio',
      );
  late final _Async0Dart _reconnectEvents = _lib
      .lookupFunction<_Async0Native, _Async0Dart>(
        'bistre_reconnect_event_stream',
      );
  late final _Async0Dart _unsubscribeEvents = _lib
      .lookupFunction<_Async0Native, _Async0Dart>('bistre_unsubscribe_events');
  late final _SubscribeDart _subscribeEvents = _lib
      .lookupFunction<_SubscribeNative, _SubscribeDart>(
        'bistre_subscribe_events',
      );
  late final _Async2Dart? _linuxHostCall = Platform.isLinux
      ? _lib.lookupFunction<_Async2Native, _Async2Dart>(
          'bistre_linux_host_call',
        )
      : null;
  late final _Async0Dart? _linuxClipboard = Platform.isLinux
      ? _lib.lookupFunction<_Async0Native, _Async0Dart>(
          'bistre_linux_clipboard_attachments',
        )
      : null;
  late final _Async1FlagDart? _audioPlayWavBytes =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_Async1FlagNative, _Async1FlagDart>(
          'bistre_audio_play_wav_bytes',
        )
      : null;
  late final _Async0Dart? _audioStopPlayback =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_Async0Native, _Async0Dart>(
          'bistre_audio_stop_playback',
        )
      : null;
  late final _AsyncFloatFlagDart? _audioSetVolume =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_AsyncFloatFlagNative, _AsyncFloatFlagDart>(
          'bistre_audio_set_volume',
        )
      : null;
  late final _Async0Dart? _audioListDevices =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_Async0Native, _Async0Dart>(
          'bistre_audio_list_devices',
        )
      : null;
  late final _AsyncEventCbDart? _audioStartMicCapture =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_AsyncEventCbNative, _AsyncEventCbDart>(
          'bistre_audio_start_mic_capture',
        )
      : null;
  late final _Async0Dart? _audioStopMicCapture =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_Async0Native, _Async0Dart>(
          'bistre_audio_stop_mic_capture',
        )
      : null;
  late final _Async0Dart? _audioProbe =
      BistreNativeAudioBridge._isDesktopAudioSupported
      ? _lib.lookupFunction<_Async0Native, _Async0Dart>('bistre_audio_probe')
      : null;
  NativeCallable<_EventCbNative>? _micCallable;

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

  Uint8List providerDialectDescriptorsBin() => _takeBufBytes(_dialectsBin());
  Uint8List providerPresetsBin() => _takeBufBytes(_presetsBin());
  String defaultTitlePrompt() => _takeString(_defaultTitlePrompt());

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

  Uint8List projectDiffFrameBin(String diffText) =>
      _withUtf8(diffText, (p, l) => _takeBufBytes(_projectDiffFrameBin(p, l)));

  String projectMarkdownPlainText(String markdown) => _withUtf8(
    markdown,
    (p, l) => _takeString(_projectMarkdownPlainText(p, l)),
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

  void streamProjectorReset(int handle) => _streamProjectorReset(handle);
  void streamProjectorDestroy(int handle) => _streamProjectorDestroy(handle);

  Uint8List parseActionTriggerBin(String rawInput) => _withUtf8(
    rawInput,
    (p, l) => _takeBufBytes(_parseActionTriggerBin(p, l)),
  );
  Uint8List queryActionStreamBin(Uint8List requestBytes) => _withBytes(
    requestBytes,
    (p, l) => _takeBufBytes(_queryActionStreamBin(p, l)),
  );
  Uint8List projectBranchCompareBin(Uint8List requestBytes) => _withBytes(
    requestBytes,
    (p, l) => _takeBufBytes(_projectBranchCompareBin(p, l)),
  );

  Future<String> initRuntime({required String dataDir, Uint8List? vaultKey}) =>
      _withUtf8(
        dataDir,
        (dp, dl) => _withBytes(
          vaultKey ?? const <int>[],
          (kp, kl) => _expectString(
            _invokeAsync((id, cb) => _initRuntime(id, dp, dl, kp, kl, cb)),
          ),
        ),
      );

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

  Future<void> shutdownRuntime() => _expectVoid(_invokeAsync(_shutdownRuntime));
  Future<void> reclaimIdleMemory() =>
      _expectVoid(_invokeAsync(_reclaimIdleMemory));
  Future<void> reconnectEventStream() =>
      _expectVoid(_invokeAsync(_reconnectEvents));
  Future<void> unsubscribeEvents() =>
      _expectVoid(_invokeAsync(_unsubscribeEvents));

  Future<String> rpcCall({
    required String method,
    required String paramsJson,
  }) => _withUtf8Pair(
    method,
    paramsJson,
    (mp, ml, pp, pl) => _expectString(
      _invokeAsync((id, cb) => _rpcCall(id, mp, ml, pp, pl, cb)),
    ),
  );

  Future<Uint8List> rpcCallBin({
    required String method,
    required String paramsJson,
  }) => _withUtf8Pair(
    method,
    paramsJson,
    (mp, ml, pp, pl) => _expectBytes(
      _invokeAsync((id, cb) => _rpcCallBin(id, mp, ml, pp, pl, cb)),
    ),
  );

  Future<Uint8List> synthesizeSpeech({
    required String providerId,
    required String modelId,
    required String text,
    String? voice,
  }) {
    final p = _copyUtf8(providerId);
    final m = _copyUtf8(modelId);
    final t = _copyUtf8(text);
    final v = voice == null ? (nullptr, 0) : _copyUtf8(voice);
    try {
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

  Future<Uint8List?> getCheckpointBlob({required String checkpointId}) async {
    final pending = _withUtf8(
      checkpointId,
      (p, l) => _invokeAsync((id, cb) => _getCheckpointBlob(id, p, l, cb)),
    );
    final (status, bytes) = await pending;
    if (status == _kStatusOk) return bytes;
    if (status == _kStatusNone) return null;
    throw StateError(utf8.decode(bytes));
  }

  Future<String> transcribeDictationAudio({required List<int> wavBytes}) =>
      _withBytes(
        wavBytes,
        (p, l) => _expectString(
          _invokeAsync((id, cb) => _transcribeDictation(id, p, l, cb)),
        ),
      );

  Stream<EventFrame> subscribeEvents() {
    late final StreamController<EventFrame> controller;
    NativeCallable<_EventCbNative>? callable;
    controller = StreamController<EventFrame>(
      onListen: () {
        callable = NativeCallable<_EventCbNative>.listener((
          int kind,
          Pointer<Uint8> ptr,
          int len,
        ) {
          final bytes = _takeBytes(ptr, len);
          if (kind == _kEventClosed) {
            callable?.close();
            callable = null;
            if (!controller.isClosed) unawaited(controller.close());
            return;
          }
          if (!controller.isClosed) {
            controller.add(_decodeNativeEventFrame(kind, bytes));
          }
        });
        _subscribeEvents(callable!.nativeFunction);
      },
      onCancel: () => unawaited(unsubscribeEvents()),
    );
    return controller.stream;
  }

  Future<String> linuxHostCall({
    required String action,
    required String argsJson,
  }) {
    final fn = _linuxHostCall;
    if (fn == null) throw UnsupportedError('bistre_linux_host_call');
    return _withUtf8Pair(
      action,
      argsJson,
      (ap, al, jp, jl) =>
          _expectString(_invokeAsync((id, cb) => fn(id, ap, al, jp, jl, cb))),
    );
  }

  Future<ClipboardAttachments> linuxClipboardAttachments() async {
    final fn = _linuxClipboard;
    if (fn == null) {
      throw UnsupportedError('bistre_linux_clipboard_attachments');
    }
    final bytes = await _expectBytes(_invokeAsync(fn));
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
