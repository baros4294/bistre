import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

/// Enforces owner-only filesystem permissions (`A-049`):
/// - POSIX (Linux, Android, macOS): `0o700` for directories, `0o600` for files via `libc::chmod`.
/// - Windows: protected DACL granting `FILE_ALL_ACCESS` only to the current user SID + `SYSTEM`
///   via `advapi32.dll` (`SetNamedSecurityInfoW`).
bool restrictPathOwnerOnlySync(String path, {required bool isDir}) {
  if (path.trim().isEmpty) return false;
  if (Platform.isLinux || Platform.isAndroid || Platform.isMacOS) {
    return _restrictPosixModeSync(path, isDir ? 0x1C0 : 0x180);
  }
  if (Platform.isWindows) {
    return _restrictWindowsDaclSync(path, isDir: isDir);
  }
  return false;
}

typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8>);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Uint8>);
typedef _ChmodNative = ffi.Int32 Function(ffi.Pointer<ffi.Uint8>, ffi.Uint32);
typedef _ChmodDart = int Function(ffi.Pointer<ffi.Uint8>, int);

bool _restrictPosixModeSync(String path, int mode) {
  try {
    final lib = ffi.DynamicLibrary.process();
    final malloc = lib.lookupFunction<_MallocNative, _MallocDart>('malloc');
    final free = lib.lookupFunction<_FreeNative, _FreeDart>('free');
    final chmod = lib.lookupFunction<_ChmodNative, _ChmodDart>('chmod');
    final bytes = utf8.encode(path);
    final ptr = malloc(bytes.length + 1);
    if (ptr == ffi.nullptr) return false;
    try {
      final view = ptr.asTypedList(bytes.length + 1);
      view.setAll(0, bytes);
      view[bytes.length] = 0;
      return chmod(ptr, mode) == 0;
    } finally {
      free(ptr);
    }
  } on Object catch (e) {
    debugPrint('[bistre] posix chmod failed: $e');
    return false;
  }
}

typedef _GetCurrentProcessNative = ffi.IntPtr Function();
typedef _GetCurrentProcessDart = int Function();
typedef _CloseHandleNative = ffi.Int32 Function(ffi.IntPtr);
typedef _CloseHandleDart = int Function(int);
typedef _LocalFreeNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void>,
);
typedef _LocalFreeDart = ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>);
typedef _GetProcessHeapNative = ffi.IntPtr Function();
typedef _GetProcessHeapDart = int Function();
typedef _HeapAllocNative = ffi.Pointer<ffi.Void> Function(
  ffi.IntPtr,
  ffi.Uint32,
  ffi.IntPtr,
);
typedef _HeapAllocDart = ffi.Pointer<ffi.Void> Function(int, int, int);
typedef _HeapFreeNative = ffi.Int32 Function(
  ffi.IntPtr,
  ffi.Uint32,
  ffi.Pointer<ffi.Void>,
);
typedef _HeapFreeDart = int Function(int, int, ffi.Pointer<ffi.Void>);
typedef _OpenProcessTokenNative = ffi.Int32 Function(
  ffi.IntPtr,
  ffi.Uint32,
  ffi.Pointer<ffi.IntPtr>,
);
typedef _OpenProcessTokenDart = int Function(int, int, ffi.Pointer<ffi.IntPtr>);
typedef _GetTokenInfoNative = ffi.Int32 Function(
  ffi.IntPtr,
  ffi.Uint32,
  ffi.Pointer<ffi.Void>,
  ffi.Uint32,
  ffi.Pointer<ffi.Uint32>,
);
typedef _GetTokenInfoDart = int Function(
  int,
  int,
  ffi.Pointer<ffi.Void>,
  int,
  ffi.Pointer<ffi.Uint32>,
);
typedef _ConvertSidNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Pointer<ffi.Uint16>>,
);
typedef _ConvertSidDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Pointer<ffi.Uint16>>,
);
typedef _ConvertSddlNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint16>,
  ffi.Uint32,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Uint32>,
);
typedef _ConvertSddlDart = int Function(
  ffi.Pointer<ffi.Uint16>,
  int,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Uint32>,
);
typedef _GetSdDaclNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Int32>,
);
typedef _GetSdDaclDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Int32>,
);
typedef _SetNamedSecNative = ffi.Uint32 Function(
  ffi.Pointer<ffi.Uint16>,
  ffi.Uint32,
  ffi.Uint32,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
);
typedef _SetNamedSecDart = int Function(
  ffi.Pointer<ffi.Uint16>,
  int,
  int,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
);

class _Win32Sec {
  _Win32Sec._(this.kernel32, this.advapi32)
    : heap = kernel32
          .lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
            'GetProcessHeap',
          )(),
      heapAlloc = kernel32.lookupFunction<_HeapAllocNative, _HeapAllocDart>(
        'HeapAlloc',
      ),
      heapFree = kernel32.lookupFunction<_HeapFreeNative, _HeapFreeDart>(
        'HeapFree',
      ),
      localFree = kernel32.lookupFunction<_LocalFreeNative, _LocalFreeDart>(
        'LocalFree',
      ),
      closeHandle = kernel32
          .lookupFunction<_CloseHandleNative, _CloseHandleDart>('CloseHandle'),
      getCurrentProcess = kernel32
          .lookupFunction<_GetCurrentProcessNative, _GetCurrentProcessDart>(
            'GetCurrentProcess',
          ),
      openProcessToken = advapi32
          .lookupFunction<_OpenProcessTokenNative, _OpenProcessTokenDart>(
            'OpenProcessToken',
          ),
      getTokenInfo = advapi32
          .lookupFunction<_GetTokenInfoNative, _GetTokenInfoDart>(
            'GetTokenInformation',
          ),
      convertSid = advapi32.lookupFunction<_ConvertSidNative, _ConvertSidDart>(
        'ConvertSidToStringSidW',
      ),
      convertSddl = advapi32
          .lookupFunction<_ConvertSddlNative, _ConvertSddlDart>(
            'ConvertStringSecurityDescriptorToSecurityDescriptorW',
          ),
      getSdDacl = advapi32.lookupFunction<_GetSdDaclNative, _GetSdDaclDart>(
        'GetSecurityDescriptorDacl',
      ),
      setNamedSec = advapi32
          .lookupFunction<_SetNamedSecNative, _SetNamedSecDart>(
            'SetNamedSecurityInfoW',
          );

  static _Win32Sec? _cached;

  static _Win32Sec get instance => _cached ??= _Win32Sec._(
    ffi.DynamicLibrary.open('kernel32.dll'),
    ffi.DynamicLibrary.open('advapi32.dll'),
  );

  final ffi.DynamicLibrary kernel32;
  final ffi.DynamicLibrary advapi32;
  final int heap;
  final _HeapAllocDart heapAlloc;
  final _HeapFreeDart heapFree;
  final _LocalFreeDart localFree;
  final _CloseHandleDart closeHandle;
  final _GetCurrentProcessDart getCurrentProcess;
  final _OpenProcessTokenDart openProcessToken;
  final _GetTokenInfoDart getTokenInfo;
  final _ConvertSidDart convertSid;
  final _ConvertSddlDart convertSddl;
  final _GetSdDaclDart getSdDacl;
  final _SetNamedSecDart setNamedSec;

  ffi.Pointer<ffi.Void> allocZero(int bytes) => heapAlloc(heap, 0x08, bytes);

  void freeHeap(ffi.Pointer<ffi.Void> ptr) {
    if (ptr != ffi.nullptr) heapFree(heap, 0, ptr);
  }

  ffi.Pointer<ffi.Uint16> toUtf16(String text) {
    final units = text.codeUnits;
    final ptr = allocZero((units.length + 1) * 2).cast<ffi.Uint16>();
    if (ptr == ffi.nullptr) return ptr;
    final view = ptr.asTypedList(units.length + 1);
    view.setAll(0, units);
    view[units.length] = 0;
    return ptr;
  }
}

String? _cachedWindowsUserSid;

String? _currentWindowsUserSid(_Win32Sec win) {
  if (_cachedWindowsUserSid != null) return _cachedWindowsUserSid;
  final tokenOut = win.allocZero(ffi.sizeOf<ffi.IntPtr>()).cast<ffi.IntPtr>();
  if (tokenOut == ffi.nullptr) return null;
  var tokenHandle = 0;
  try {
    const tokenQuery = 0x0008;
    if (win.openProcessToken(win.getCurrentProcess(), tokenQuery, tokenOut) ==
        0) {
      return null;
    }
    tokenHandle = tokenOut.value;
    return _cachedWindowsUserSid = _readTokenUserSid(win, tokenHandle);
  } finally {
    if (tokenHandle != 0) win.closeHandle(tokenHandle);
    win.freeHeap(tokenOut.cast());
  }
}

String? _readTokenUserSid(_Win32Sec win, int tokenHandle) {
  final neededOut = win.allocZero(4).cast<ffi.Uint32>();
  if (neededOut == ffi.nullptr) return null;
  ffi.Pointer<ffi.Void> userBuf = ffi.nullptr;
  final wideOut = win
      .allocZero(ffi.sizeOf<ffi.IntPtr>())
      .cast<ffi.Pointer<ffi.Uint16>>();
  try {
    win.getTokenInfo(tokenHandle, 1, ffi.nullptr, 0, neededOut);
    final needed = neededOut.value;
    if (needed <= 0 || needed > 4096 || wideOut == ffi.nullptr) return null;
    userBuf = win.allocZero(needed);
    if (userBuf == ffi.nullptr) return null;
    if (win.getTokenInfo(tokenHandle, 1, userBuf, needed, neededOut) == 0) {
      return null;
    }
    final sidPtr = userBuf.cast<ffi.Pointer<ffi.Void>>().value;
    if (sidPtr == ffi.nullptr || win.convertSid(sidPtr, wideOut) == 0) {
      return null;
    }
    final wide = wideOut.value;
    if (wide == ffi.nullptr) return null;
    try {
      final units = <int>[];
      for (var i = 0; i < 256; i++) {
        final code = (wide + i).value;
        if (code == 0) break;
        units.add(code);
      }
      return units.isEmpty ? null : String.fromCharCodes(units);
    } finally {
      win.localFree(wide.cast());
    }
  } finally {
    win.freeHeap(userBuf);
    win.freeHeap(wideOut.cast());
    win.freeHeap(neededOut.cast());
  }
}

bool _restrictWindowsDaclSync(String path, {required bool isDir}) {
  try {
    final win = _Win32Sec.instance;
    final sid = _currentWindowsUserSid(win);
    if (sid == null) return false;
    final flags = isDir ? 'OICI' : '';
    final sddl = 'D:P(A;$flags;FA;;;$sid)(A;$flags;FA;;;SY)';
    final sddlPtr = win.toUtf16(sddl);
    final pathPtr = win.toUtf16(path);
    final sdOut = win
        .allocZero(ffi.sizeOf<ffi.IntPtr>())
        .cast<ffi.Pointer<ffi.Void>>();
    final daclPresent = win.allocZero(4).cast<ffi.Int32>();
    final daclDefaulted = win.allocZero(4).cast<ffi.Int32>();
    final daclOut = win
        .allocZero(ffi.sizeOf<ffi.IntPtr>())
        .cast<ffi.Pointer<ffi.Void>>();
    ffi.Pointer<ffi.Void> sd = ffi.nullptr;
    try {
      if (sddlPtr == ffi.nullptr ||
          pathPtr == ffi.nullptr ||
          sdOut == ffi.nullptr ||
          daclPresent == ffi.nullptr ||
          daclDefaulted == ffi.nullptr ||
          daclOut == ffi.nullptr) {
        return false;
      }
      if (win.convertSddl(sddlPtr, 1, sdOut, ffi.nullptr) == 0) return false;
      sd = sdOut.value;
      if (sd == ffi.nullptr) return false;
      if (win.getSdDacl(sd, daclPresent, daclOut, daclDefaulted) == 0 ||
          daclPresent.value == 0 ||
          daclOut.value == ffi.nullptr) {
        return false;
      }
      const seFileObject = 1;
      const daclInfo = 0x00000004;
      const protectedDacl = 0x80000000;
      final status = win.setNamedSec(
        pathPtr,
        seFileObject,
        daclInfo | protectedDacl,
        ffi.nullptr,
        ffi.nullptr,
        daclOut.value,
        ffi.nullptr,
      );
      return status == 0;
    } finally {
      if (sd != ffi.nullptr) win.localFree(sd);
      win.freeHeap(daclOut.cast());
      win.freeHeap(daclDefaulted.cast());
      win.freeHeap(daclPresent.cast());
      win.freeHeap(sdOut.cast());
      win.freeHeap(pathPtr.cast());
      win.freeHeap(sddlPtr.cast());
    }
  } on Object catch (e) {
    debugPrint('[bistre] windows acl failed: $e');
    return false;
  }
}
