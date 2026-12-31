part of 'api.dart';

/// Owned heap byte buffer returned synchronously from `bistre-ffi`.
final class BistreBuf extends Struct {
  external Pointer<Uint8> ptr;

  @IntPtr()
  external int len;
}

/// Value-returned status and byte length from `bistre_stream_projector_push_into`.
final class BistreStreamPushResult extends Struct {
  @Int32()
  external int status;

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
typedef _SyncStreamPushIntoNative = BistreStreamPushResult Function(
  Uint64 handle,
  Pointer<Uint8> deltaPtr,
  IntPtr deltaLen,
  Pointer<Uint8> outPtr,
  IntPtr outCap,
);
typedef _SyncStreamPushIntoDart = BistreStreamPushResult Function(
  int handle,
  Pointer<Uint8> deltaPtr,
  int deltaLen,
  Pointer<Uint8> outPtr,
  int outCap,
);
typedef _SyncStreamReadOutNative = IntPtr Function(
  Uint64 handle,
  Pointer<Uint8> outPtr,
  IntPtr outCap,
);
typedef _SyncStreamReadOutDart = int Function(
  int handle,
  Pointer<Uint8> outPtr,
  int outCap,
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
typedef _Async2UsizeNative = Void Function(
  Uint64 reqId,
  Pointer<Uint8> p1,
  IntPtr len1,
  Pointer<Uint8> p2,
  IntPtr len2,
  IntPtr limit,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async2UsizeDart = void Function(
  int reqId,
  Pointer<Uint8> p1,
  int len1,
  Pointer<Uint8> p2,
  int len2,
  int limit,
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
typedef _Async1FlagNative = Void Function(
  Uint64 reqId,
  Pointer<Uint8> p,
  IntPtr len,
  Uint8 flag,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _Async1FlagDart = void Function(
  int reqId,
  Pointer<Uint8> p,
  int len,
  int flag,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _AsyncFloatFlagNative = Void Function(
  Uint64 reqId,
  Float volume,
  Uint8 muted,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _AsyncFloatFlagDart = void Function(
  int reqId,
  double volume,
  int muted,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _AsyncEventCbNative = Void Function(
  Uint64 reqId,
  Pointer<NativeFunction<_EventCbNative>> eventCb,
  Pointer<NativeFunction<_AsyncCbNative>> cb,
);
typedef _AsyncEventCbDart = void Function(
  int reqId,
  Pointer<NativeFunction<_EventCbNative>> eventCb,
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
const int _kMicEventPcmFrame = 0;
const int _kMicEventEnded = 1;
const int _kMicEventError = 2;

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

DynamicLibrary? _tryOpenLibrary(String path) {
  try {
    return DynamicLibrary.open(path);
  } on ArgumentError {
    return null;
  }
}

DynamicLibrary _openNativeLibrary({String? libraryPath}) {
  if (libraryPath != null && libraryPath.isNotEmpty) {
    return DynamicLibrary.open(libraryPath);
  }
  final envPath = Platform.environment['BISTRE_FFI_LIB']?.trim() ?? '';
  if (envPath.isNotEmpty) {
    final opened = _tryOpenLibrary(envPath);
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
    final candidates = Platform.isLinux
        ? <String>['$exeDir${sep}lib$sep$libName', '$exeDir$sep$libName']
        : <String>['$exeDir$sep$libName', '$exeDir${sep}lib$sep$libName'];
    for (final candidate in candidates) {
      final opened = _tryOpenLibrary(candidate);
      if (opened != null) return opened;
    }
    var dir = Directory.current.absolute;
    for (var depth = 0; depth < 6; depth++) {
      for (final profile in const <String>['debug', 'release']) {
        final candidate = '${dir.path}${sep}target$sep$profile$sep$libName';
        final opened = _tryOpenLibrary(candidate);
        if (opened != null) return opened;
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
  }
  return DynamicLibrary.open(libName);
}

EventFrame _decodeNativeEventFrame(int kind, Uint8List bytes) {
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
  return EventFrame(
    kind: kind,
    threadId: threadId,
    nodeId: utf8.decode(bytes.sublist(nStart, nEnd)),
    text: utf8.decode(bytes.sublist(nEnd)),
  );
}

/// Pooled native input/output scratch buffers for zero-allocation streaming FFI deltas.
final class _StreamProjectorScratchPool {
  _StreamProjectorScratchPool(this._alloc, this._free);

  static const int _kInitialCap = 4096;

  final _AllocDart _alloc;
  final _FreeDart _free;

  Pointer<Uint8> _inPtr = nullptr;
  int _inCap = 0;
  Uint8List? _inView;

  Pointer<Uint8> _outPtr = nullptr;
  int _outCap = 0;
  Uint8List? _outView;

  int allocCount = 0;

  (Pointer<Uint8>, int, Uint8List) _growBuffer(
    Pointer<Uint8> ptr,
    int cap,
    int minBytes,
  ) {
    var nextCap = cap == 0 ? _kInitialCap : cap * 2;
    while (nextCap < minBytes) {
      nextCap *= 2;
    }
    final nextPtr = _alloc(nextCap);
    if (nextPtr == nullptr) {
      throw StateError('Native scratch allocation failed for $nextCap bytes.');
    }
    if (ptr != nullptr && cap > 0) _free(ptr, cap);
    allocCount++;
    return (nextPtr, nextCap, nextPtr.asTypedList(nextCap));
  }

  void _ensureInCapacity(int minBytes) {
    if (minBytes <= _inCap && _inPtr != nullptr && _inView != null) return;
    final (ptr, cap, view) = _growBuffer(_inPtr, _inCap, minBytes);
    _inPtr = ptr;
    _inCap = cap;
    _inView = view;
  }

  void _ensureOutCapacity(int minBytes) {
    if (minBytes <= _outCap && _outPtr != nullptr && _outView != null) return;
    final (ptr, cap, view) = _growBuffer(_outPtr, _outCap, minBytes);
    _outPtr = ptr;
    _outCap = cap;
    _outView = view;
  }

  int _encodeUtf8IntoInput(String value) {
    if (value.isEmpty) return 0;
    // Worst-case UTF-8 expansion is 3 bytes per UTF-16 code unit.
    _ensureInCapacity(value.length * 3);
    final dst = _inView!;
    var out = 0;
    final n = value.length;
    for (var i = 0; i < n; i++) {
      final cu = value.codeUnitAt(i);
      if (cu < 0x80) {
        dst[out++] = cu;
      } else if (cu < 0x800) {
        dst[out++] = 0xC0 | (cu >> 6);
        dst[out++] = 0x80 | (cu & 0x3F);
      } else if (cu >= 0xD800 && cu <= 0xDFFF) {
        final lo = (cu <= 0xDBFF && i + 1 < n) ? value.codeUnitAt(i + 1) : 0;
        if (lo >= 0xDC00 && lo <= 0xDFFF) {
          final cp = 0x10000 + ((cu - 0xD800) << 10) + (lo - 0xDC00);
          dst[out++] = 0xF0 | (cp >> 18);
          dst[out++] = 0x80 | ((cp >> 12) & 0x3F);
          dst[out++] = 0x80 | ((cp >> 6) & 0x3F);
          dst[out++] = 0x80 | (cp & 0x3F);
          i++;
        } else {
          dst[out++] = 0xEF;
          dst[out++] = 0xBF;
          dst[out++] = 0xBD;
        }
      } else {
        dst[out++] = 0xE0 | (cu >> 12);
        dst[out++] = 0x80 | ((cu >> 6) & 0x3F);
        dst[out++] = 0x80 | (cu & 0x3F);
      }
    }
    return out;
  }

  Uint8List push(
    int handle,
    String delta,
    _SyncStreamPushIntoDart pushInto,
    _SyncStreamReadOutDart readLastOut,
  ) {
    final inLen = _encodeUtf8IntoInput(delta);
    _ensureOutCapacity(_kInitialCap);
    final result = pushInto(
      handle,
      inLen == 0 ? nullptr : _inPtr,
      inLen,
      _outPtr,
      _outCap,
    );
    if (result.status == 0) {
      final written = result.len;
      return written <= 0
          ? Uint8List(0)
          : Uint8List.sublistView(_outView!, 0, written);
    }
    if (result.status == 1) {
      final requiredLen = result.len;
      _ensureOutCapacity(requiredLen);
      final written = readLastOut(handle, _outPtr, _outCap);
      return written <= 0
          ? Uint8List(0)
          : Uint8List.sublistView(_outView!, 0, written);
    }
    return Uint8List(0);
  }

  void dispose() {
    if (_inPtr != nullptr && _inCap > 0) _free(_inPtr, _inCap);
    if (_outPtr != nullptr && _outCap > 0) _free(_outPtr, _outCap);
    _inPtr = nullptr;
    _outPtr = nullptr;
    _inCap = _outCap = 0;
    _inView = _outView = null;
  }
}
