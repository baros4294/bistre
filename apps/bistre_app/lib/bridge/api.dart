import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// Owned heap byte buffer returned synchronously from `bistre-ffi`.
final class BistreBuf extends Struct {
  external Pointer<Uint8> ptr;

  @IntPtr()
  external int len;
}

typedef _AsyncCbNative = Void Function(
  Uint64 reqId,
  Int32 status,
  Pointer<Uint8> ptr,
  IntPtr len,
);
typedef _EventCbNative = Void Function(
  Uint8 kind,
  Pointer<Uint8> ptr,
  IntPtr len,
);

typedef _AllocNative = Pointer<Uint8> Function(IntPtr len);
typedef _AllocDart = Pointer<Uint8> Function(int len);
typedef _FreeNative = Void Function(Pointer<Uint8> ptr, IntPtr len);
typedef _FreeDart = void Function(Pointer<Uint8> ptr, int len);

typedef _SyncBuf0Native = BistreBuf Function();
typedef _SyncBuf0Dart = BistreBuf Function();
typedef _SyncBuf1Native = BistreBuf Function(Pointer<Uint8> p, IntPtr len);
typedef _SyncBuf1Dart = BistreBuf Function(Pointer<Uint8> p, int len);
typedef _SyncBuf1FlagNative = BistreBuf Function(
  Pointer<Uint8> p,
  IntPtr len,
  Uint8 flag,
);
typedef _SyncBuf1FlagDart = BistreBuf Function(
  Pointer<Uint8> p,
  int len,
  int flag,
);
typedef _SyncU64VoidNative = Uint64 Function();
typedef _SyncU64VoidDart = int Function();
typedef _SyncVoidU64Native = Void Function(Uint64 handle);
typedef _SyncVoidU64Dart = void Function(int handle);
typedef _SyncBufU64Native = BistreBuf Function(Uint64 handle);
typedef _SyncBufU64Dart = BistreBuf Function(int handle);
typedef _SyncBufU64SliceNative = BistreBuf Function(
  Uint64 handle,
  Pointer<Uint8> p,
  IntPtr len,
);
typedef _SyncBufU64SliceDart = BistreBuf Function(
  int handle,
  Pointer<Uint8> p,
  int len,
);
typedef _SyncBuf2Native = BistreBuf Function(
  Pointer<Uint8> p1,
  IntPtr len1,
  Pointer<Uint8> p2,
  IntPtr len2,
);
typedef _SyncBuf2Dart = BistreBuf Function(
  Pointer<Uint8> p1,
  int len1,
  Pointer<Uint8> p2,
  int len2,
);

typedef _Async0Native = Void Function(
  Uint64 reqId,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async0Dart = void Function(
  int reqId,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async1Native = Void Function(
  Uint64 reqId,
  Pointer<Uint8> p,
  IntPtr len,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async1Dart = void Function(
  int reqId,
  Pointer<Uint8> p,
  int len,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async2Native = Void Function(
  Uint64 reqId,
  Pointer<Uint8> p1,
  IntPtr len1,
  Pointer<Uint8> p2,
  IntPtr len2,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async2Dart = void Function(
  int reqId,
  Pointer<Uint8> p1,
  int len1,
  Pointer<Uint8> p2,
  int len2,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async4Native = Void Function(
  Uint64 reqId,
  Pointer<Uint8> p1,
  IntPtr len1,
  Pointer<Uint8> p2,
  IntPtr len2,
  Pointer<Uint8> p3,
  IntPtr len3,
  Pointer<Uint8> p4,
  IntPtr len4,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async4Dart = void Function(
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
);
typedef _SubscribeNative = Void Function(
  Pointer<NativeFunction<_EventCbNative>> cb,
);
typedef _SubscribeDart = void Function(
  Pointer<NativeFunction<_EventCbNative>> cb,
);

const int _kStatusOk = 0;
const int _kStatusNone = 2;
const int _kEventClosed = 255;

/// Files or raw PNG bytes retrieved from the Linux clipboard.
class ClipboardAttachments {
  const ClipboardAttachments({required this.files, this.png});

  final List<String> files;
  final Uint8List? png;

  @override
  int get hashCode => files.hashCode ^ png.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ClipboardAttachments &&
          runtimeType == other.runtimeType &&
          files == other.files &&
          png == other.png;
}

/// Event frame pushed to Flutter: hot 16 ms text/thinking deltas and hot engine events bypass JSON encoding.
/// `kind`: `0` = delta, `1` = thinking, `2` = json (`text` holds serialized `EngineEvent`),
/// `3` = lagged, `4` = binary (`payload` holds compact little-endian hot `EngineEvent`).
class EventFrame {
  const EventFrame({
    required this.kind,
    required this.threadId,
    required this.nodeId,
    required this.text,
    this.payload,
  });

  final int kind;
  final String threadId;
  final String nodeId;
  final String text;
  final Uint8List? payload;

  @override
  int get hashCode =>
      kind.hashCode ^
      threadId.hashCode ^
      nodeId.hashCode ^
      text.hashCode ^
      payload.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EventFrame &&
          runtimeType == other.runtimeType &&
          kind == other.kind &&
          threadId == other.threadId &&
          nodeId == other.nodeId &&
          text == other.text &&
          payload == other.payload;
}

/// Thin direct `dart:ffi` wrapper around `libbistre_ffi`.
class BistreNativeBridge {
  BistreNativeBridge._(this._lib);

  /// Creates a bridge bound to [lib] without eagerly resolving any FFI symbols.
  BistreNativeBridge.fromLibrary(DynamicLibrary lib) : _lib = lib;

  static BistreNativeBridge? _instance;
  static bool _probeFailed = false;
  static bool _runtimeInitialized = false;

  static bool get isRuntimeInitialized => _runtimeInitialized;

  final DynamicLibrary _lib;

  late final _AllocDart _alloc = _lib.lookupFunction<_AllocNative, _AllocDart>(
    'bistre_alloc_bytes',
  );
  late final _FreeDart _free = _lib.lookupFunction<_FreeNative, _FreeDart>(
    'bistre_free_bytes',
  );
  late final _SyncBuf0Dart _dialectsJson = _lib
      .lookupFunction<_SyncBuf0Native, _SyncBuf0Dart>(
        'bistre_provider_dialect_descriptors_json',
      );
  late final _SyncBuf0Dart _presetsJson = _lib
      .lookupFunction<_SyncBuf0Native, _SyncBuf0Dart>(
        'bistre_provider_presets_json',
      );
  late final _SyncBuf2Dart _resolveEndpointJson = _lib
      .lookupFunction<_SyncBuf2Native, _SyncBuf2Dart>(
        'bistre_resolve_provider_endpoint_json',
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
  late final _SyncBufU64SliceDart _streamProjectorPushBin = _lib
      .lookupFunction<_SyncBufU64SliceNative, _SyncBufU64SliceDart>(
        'bistre_stream_projector_push_bin',
      );
  late final _SyncVoidU64Dart _streamProjectorReset = _lib
      .lookupFunction<_SyncVoidU64Native, _SyncVoidU64Dart>(
        'bistre_stream_projector_reset',
      );
  late final _SyncVoidU64Dart _streamProjectorDestroy = _lib
      .lookupFunction<_SyncVoidU64Native, _SyncVoidU64Dart>(
        'bistre_stream_projector_destroy',
      );
  late final _SyncU64VoidDart _shellReducerCreate = _lib
      .lookupFunction<_SyncU64VoidNative, _SyncU64VoidDart>(
        'bistre_shell_reducer_create',
      );
  late final _SyncBufU64SliceDart _shellReducerDispatchBin = _lib
      .lookupFunction<_SyncBufU64SliceNative, _SyncBufU64SliceDart>(
        'bistre_shell_reducer_dispatch_bin',
      );
  late final _SyncBufU64Dart _shellReducerSnapshotBin = _lib
      .lookupFunction<_SyncBufU64Native, _SyncBufU64Dart>(
        'bistre_shell_reducer_snapshot_bin',
      );
  late final _SyncVoidU64Dart _shellReducerDestroy = _lib
      .lookupFunction<_SyncVoidU64Native, _SyncVoidU64Dart>(
        'bistre_shell_reducer_destroy',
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
  late final _Async1Dart? _linuxPlayWav = Platform.isLinux
      ? _lib.lookupFunction<_Async1Native, _Async1Dart>(
          'bistre_linux_play_wav_bytes',
        )
      : null;
  late final _Async0Dart? _linuxClipboard = Platform.isLinux
      ? _lib.lookupFunction<_Async0Native, _Async0Dart>(
          'bistre_linux_clipboard_attachments',
        )
      : null;

  late final NativeCallable<_AsyncCbNative> _asyncCallable =
      NativeCallable<_AsyncCbNative>.listener(_onAsyncResult);
  int _nextReqId = 1;
  final Map<int, Completer<(int, Uint8List)>> _pending =
      <int, Completer<(int, Uint8List)>>{};

  static BistreNativeBridge ensureInitialized({String? libraryPath}) {
    final existing = _instance;
    if (existing != null) return existing;
    final lib = _openLibrary(libraryPath: libraryPath);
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

  static DynamicLibrary? _tryOpen(String path) {
    try {
      return DynamicLibrary.open(path);
    } on ArgumentError {
      return null;
    }
  }

  static DynamicLibrary _openLibrary({String? libraryPath}) {
    if (libraryPath != null && libraryPath.isNotEmpty) {
      return DynamicLibrary.open(libraryPath);
    }
    final envPath = Platform.environment['BISTRE_FFI_LIB']?.trim() ?? '';
    if (envPath.isNotEmpty) {
      final opened = _tryOpen(envPath);
      if (opened != null) return opened;
    }
    final libName = Platform.isWindows
        ? 'bistre_ffi.dll'
        : Platform.isMacOS
        ? 'libbistre_ffi.dylib'
        : 'libbistre_ffi.so';
    if (!Platform.isAndroid) {
      final sep = Platform.pathSeparator;
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      for (final candidate in <String>[
        '$exeDir$sep$libName',
        '$exeDir${sep}lib$sep$libName',
      ]) {
        final opened = _tryOpen(candidate);
        if (opened != null) return opened;
      }
      var dir = Directory.current.absolute;
      for (var depth = 0; depth < 6; depth++) {
        for (final profile in const <String>['debug', 'release']) {
          final candidate = '${dir.path}${sep}target$sep$profile$sep$libName';
          final opened = _tryOpen(candidate);
          if (opened != null) return opened;
        }
        final parent = dir.parent;
        if (parent.path == dir.path) break;
        dir = parent;
      }
    }
    return DynamicLibrary.open(libName);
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
    if (slice.$1 != nullptr && slice.$2 > 0) {
      _free(slice.$1, slice.$2);
    }
  }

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

  String providerDialectDescriptorsJson() => _takeString(_dialectsJson());
  String providerPresetsJson() => _takeString(_presetsJson());
  String defaultTitlePrompt() => _takeString(_defaultTitlePrompt());

  String resolveProviderEndpointJson({
    required String dialect,
    required String baseUrl,
  }) {
    final d = _copyUtf8(dialect);
    final u = _copyUtf8(baseUrl);
    try {
      return _takeString(_resolveEndpointJson(d.$1, d.$2, u.$1, u.$2));
    } finally {
      _release(d);
      _release(u);
    }
  }

  Uint8List projectDisplayFrameBin(
    String markdown, {
    bool isStreaming = false,
  }) {
    final m = _copyUtf8(markdown);
    try {
      return _takeBufBytes(
        _projectDisplayFrameBin(m.$1, m.$2, isStreaming ? 1 : 0),
      );
    } finally {
      _release(m);
    }
  }

  Uint8List projectDiffFrameBin(String diffText) {
    final d = _copyUtf8(diffText);
    try {
      return _takeBufBytes(_projectDiffFrameBin(d.$1, d.$2));
    } finally {
      _release(d);
    }
  }

  String projectMarkdownPlainText(String markdown) {
    final m = _copyUtf8(markdown);
    try {
      return _takeString(_projectMarkdownPlainText(m.$1, m.$2));
    } finally {
      _release(m);
    }
  }

  int streamProjectorCreate() => _streamProjectorCreate();

  Uint8List streamProjectorPushBin(int handle, String delta) {
    final d = _copyUtf8(delta);
    try {
      return _takeBufBytes(_streamProjectorPushBin(handle, d.$1, d.$2));
    } finally {
      _release(d);
    }
  }

  void streamProjectorReset(int handle) => _streamProjectorReset(handle);

  void streamProjectorDestroy(int handle) => _streamProjectorDestroy(handle);

  int shellReducerCreate() => _shellReducerCreate();

  Uint8List shellReducerDispatchBin(int handle, String commandJson) {
    final c = _copyUtf8(commandJson);
    try {
      return _takeBufBytes(_shellReducerDispatchBin(handle, c.$1, c.$2));
    } finally {
      _release(c);
    }
  }

  Uint8List shellReducerSnapshotBin(int handle) =>
      _takeBufBytes(_shellReducerSnapshotBin(handle));

  void shellReducerDestroy(int handle) => _shellReducerDestroy(handle);

  Uint8List _callSyncBinBytes(_SyncBuf1Dart fn, Uint8List input) {
    final buf = _copyBytes(input);
    try {
      return _takeBufBytes(fn(buf.$1, buf.$2));
    } finally {
      _release(buf);
    }
  }

  Uint8List parseActionTriggerBin(String rawInput) {
    final buf = _copyUtf8(rawInput);
    try {
      return _takeBufBytes(_parseActionTriggerBin(buf.$1, buf.$2));
    } finally {
      _release(buf);
    }
  }

  Uint8List queryActionStreamBin(Uint8List requestBytes) =>
      _callSyncBinBytes(_queryActionStreamBin, requestBytes);

  Uint8List projectBranchCompareBin(Uint8List requestBytes) =>
      _callSyncBinBytes(_projectBranchCompareBin, requestBytes);

  Future<String> initRuntime({required String dataDir, Uint8List? vaultKey}) {
    final d = _copyUtf8(dataDir);
    final k = vaultKey == null ? (nullptr, 0) : _copyBytes(vaultKey);
    try {
      return _expectString(
        _invokeAsync((id, cb) => _initRuntime(id, d.$1, d.$2, k.$1, k.$2, cb)),
      );
    } finally {
      _release(d);
      _release(k);
    }
  }

  Future<void> shutdownRuntime() => _expectVoid(_invokeAsync(_shutdownRuntime));

  Future<String> rpcCall({required String method, required String paramsJson}) {
    final m = _copyUtf8(method);
    final p = _copyUtf8(paramsJson);
    try {
      return _expectString(
        _invokeAsync((id, cb) => _rpcCall(id, m.$1, m.$2, p.$1, p.$2, cb)),
      );
    } finally {
      _release(m);
      _release(p);
    }
  }

  Future<Uint8List> rpcCallBin({
    required String method,
    required String paramsJson,
  }) {
    final m = _copyUtf8(method);
    final p = _copyUtf8(paramsJson);
    try {
      return _expectBytes(
        _invokeAsync((id, cb) => _rpcCallBin(id, m.$1, m.$2, p.$1, p.$2, cb)),
      );
    } finally {
      _release(m);
      _release(p);
    }
  }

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
    final c = _copyUtf8(checkpointId);
    final Future<(int, Uint8List)> pending;
    try {
      pending = _invokeAsync(
        (id, cb) => _getCheckpointBlob(id, c.$1, c.$2, cb),
      );
    } finally {
      _release(c);
    }
    final (status, bytes) = await pending;
    if (status == _kStatusOk) return bytes;
    if (status == _kStatusNone) return null;
    throw StateError(utf8.decode(bytes));
  }

  Future<String> transcribeDictationAudio({required List<int> wavBytes}) {
    final w = _copyBytes(wavBytes);
    try {
      return _expectString(
        _invokeAsync((id, cb) => _transcribeDictation(id, w.$1, w.$2, cb)),
      );
    } finally {
      _release(w);
    }
  }

  Future<void> reconnectEventStream() =>
      _expectVoid(_invokeAsync(_reconnectEvents));

  Future<void> reclaimIdleMemory() =>
      _expectVoid(_invokeAsync(_reclaimIdleMemory));

  Future<void> unsubscribeEvents() =>
      _expectVoid(_invokeAsync(_unsubscribeEvents));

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
            controller.add(_decodeEventFrame(kind, bytes));
          }
        });
        _subscribeEvents(callable!.nativeFunction);
      },
      onCancel: () {
        unawaited(unsubscribeEvents());
      },
    );
    return controller.stream;
  }

  static EventFrame _decodeEventFrame(int kind, Uint8List bytes) {
    if (kind == 4) {
      return EventFrame(
        kind: 4,
        threadId: '',
        nodeId: '',
        text: '',
        payload: bytes,
      );
    }
    if (bytes.length < 8) {
      return EventFrame(kind: kind, threadId: '', nodeId: '', text: '');
    }
    final bd = ByteData.sublistView(bytes);
    final tLen = bd.getUint32(0, Endian.little);
    final tEnd = (4 + tLen).clamp(4, bytes.length);
    final threadId = utf8.decode(bytes.sublist(4, tEnd));
    if (tEnd + 4 > bytes.length) {
      return EventFrame(kind: kind, threadId: threadId, nodeId: '', text: '');
    }
    final nLen = bd.getUint32(tEnd, Endian.little);
    final nStart = tEnd + 4;
    final nEnd = (nStart + nLen).clamp(nStart, bytes.length);
    final nodeId = utf8.decode(bytes.sublist(nStart, nEnd));
    final text = utf8.decode(bytes.sublist(nEnd));
    return EventFrame(
      kind: kind,
      threadId: threadId,
      nodeId: nodeId,
      text: text,
    );
  }

  Future<String> linuxHostCall({
    required String action,
    required String argsJson,
  }) {
    final fn = _linuxHostCall;
    if (fn == null) throw UnsupportedError('bistre_linux_host_call');
    final a = _copyUtf8(action);
    final j = _copyUtf8(argsJson);
    try {
      return _expectString(
        _invokeAsync((id, cb) => fn(id, a.$1, a.$2, j.$1, j.$2, cb)),
      );
    } finally {
      _release(a);
      _release(j);
    }
  }

  Future<bool> linuxPlayWavBytes({required List<int> wavBytes}) async {
    final fn = _linuxPlayWav;
    if (fn == null) throw UnsupportedError('bistre_linux_play_wav_bytes');
    final w = _copyBytes(wavBytes);
    final Future<(int, Uint8List)> pending;
    try {
      pending = _invokeAsync((id, cb) => fn(id, w.$1, w.$2, cb));
    } finally {
      _release(w);
    }
    final bytes = await _expectBytes(pending);
    return bytes.isNotEmpty && bytes[0] != 0;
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

Future<void> shutdownRuntime() async {
  BistreNativeBridge._runtimeInitialized = false;
  await BistreNativeBridge.ensureInitialized().shutdownRuntime();
}

/// Reclaims idle SQLite caches and returns freed native heap pages to the OS allocator.
/// Safe no-op in pure-Dart test environments or before runtime initialization.
Future<void> reclaimIdleMemoryIfAvailable() async {
  if (!BistreNativeBridge.isRuntimeInitialized) return;
  final bridge = BistreNativeBridge.tryInstance();
  if (bridge == null) return;
  await bridge.reclaimIdleMemory();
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

String providerDialectDescriptorsJson() =>
    BistreNativeBridge.ensureInitialized().providerDialectDescriptorsJson();

String providerPresetsJson() =>
    BistreNativeBridge.ensureInitialized().providerPresetsJson();

String resolveProviderEndpointJson({
  required String dialect,
  required String baseUrl,
}) => BistreNativeBridge.ensureInitialized().resolveProviderEndpointJson(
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

Uint8List? shellReducerDispatchBinOrNull(int handle, String commandJson) =>
    BistreNativeBridge.tryInstance()?.shellReducerDispatchBin(
      handle,
      commandJson,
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
}) {
  if (!BistreNativeBridge.isRuntimeInitialized) {
    return Future<String>.error(StateError('diag.runtime.not_initialized'));
  }
  return BistreNativeBridge.ensureInitialized().linuxHostCall(
    action: action,
    argsJson: argsJson,
  );
}

Future<bool> linuxPlayWavBytes({required List<int> wavBytes}) {
  if (!BistreNativeBridge.isRuntimeInitialized) {
    return Future<bool>.error(StateError('diag.runtime.not_initialized'));
  }
  return BistreNativeBridge.ensureInitialized().linuxPlayWavBytes(
    wavBytes: wavBytes,
  );
}

Future<ClipboardAttachments> linuxClipboardAttachments() {
  if (!BistreNativeBridge.isRuntimeInitialized) {
    return Future<ClipboardAttachments>.error(
      StateError('diag.runtime.not_initialized'),
    );
  }
  return BistreNativeBridge.ensureInitialized().linuxClipboardAttachments();
}
