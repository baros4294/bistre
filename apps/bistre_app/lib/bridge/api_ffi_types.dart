part of 'api.dart';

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
typedef _SyncVoid0Native = Void Function();
typedef _SyncVoid0Dart = void Function();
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
    for (final candidate in <String>[
      '$exeDir$sep$libName',
      '$exeDir${sep}lib$sep$libName',
    ]) {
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
