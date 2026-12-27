import 'dart:convert';
import 'dart:ffi' as ffi;

import 'package:flutter/foundation.dart' show debugPrint;

import 'target_platform.dart';

/// Enforces owner-only filesystem permissions:
/// - POSIX (Linux, Android, macOS): `0o700` for directories, `0o600` for files via `libc::chmod`.
/// - Windows: protected DACL granting `FILE_ALL_ACCESS` only to the current user SID + `SYSTEM`
///   via `advapi32.dll` (`SetNamedSecurityInfoW`).
bool restrictPathOwnerOnlySync(String path, {required bool isDir}) {
  if (path.trim().isEmpty) return false;
  if (kTargetIsLinux || kTargetIsAndroid || kTargetIsMacOS) {
    return _restrictPosixModeSync(path, isDir ? 0x1C0 : 0x180);
  }
  if (kTargetIsWindows) return _restrictWindowsDaclSync(path, isDir: isDir);
  return false;
}

typedef _U8P = ffi.Pointer<ffi.Uint8>;
typedef _U16P = ffi.Pointer<ffi.Uint16>;
typedef _U32P = ffi.Pointer<ffi.Uint32>;
typedef _I32P = ffi.Pointer<ffi.Int32>;
typedef _VP = ffi.Pointer<ffi.Void>;
typedef _IP = ffi.IntPtr;
typedef _I32 = ffi.Int32;
typedef _U32 = ffi.Uint32;

bool _restrictPosixModeSync(String path, int mode) {
  try {
    final lib = ffi.DynamicLibrary.process();
    final malloc = lib.lookupFunction<_U8P Function(_IP), _U8P Function(int)>(
      'malloc',
    );
    final free = lib
        .lookupFunction<ffi.Void Function(_U8P), void Function(_U8P)>('free');
    final chmod = lib
        .lookupFunction<_I32 Function(_U8P, _U32), int Function(_U8P, int)>(
          'chmod',
        );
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

class _Win32Sec {
  _Win32Sec._(this.kernel32, this.advapi32);

  static _Win32Sec? _cached;

  static _Win32Sec get instance => _cached ??= _Win32Sec._(
    ffi.DynamicLibrary.open('kernel32.dll'),
    ffi.DynamicLibrary.open('advapi32.dll'),
  );

  final ffi.DynamicLibrary kernel32, advapi32;
  late final int heap = kernel32.lookupFunction<_IP Function(), int Function()>(
    'GetProcessHeap',
  )();
  late final heapAlloc = kernel32
      .lookupFunction<
        _VP Function(_IP, _U32, _IP),
        _VP Function(int, int, int)
      >('HeapAlloc');
  late final heapFree = kernel32
      .lookupFunction<
        _I32 Function(_IP, _U32, _VP),
        int Function(int, int, _VP)
      >('HeapFree');
  late final localFree = kernel32
      .lookupFunction<_VP Function(_VP), _VP Function(_VP)>('LocalFree');
  late final closeHandle = kernel32
      .lookupFunction<_I32 Function(_IP), int Function(int)>('CloseHandle');
  late final getCurrentProcess = kernel32
      .lookupFunction<_IP Function(), int Function()>('GetCurrentProcess');
  late final openProcessToken = advapi32
      .lookupFunction<
        _I32 Function(_IP, _U32, ffi.Pointer<_IP>),
        int Function(int, int, ffi.Pointer<_IP>)
      >('OpenProcessToken');
  late final getTokenInfo = advapi32
      .lookupFunction<
        _I32 Function(_IP, _U32, _VP, _U32, _U32P),
        int Function(int, int, _VP, int, _U32P)
      >('GetTokenInformation');
  late final convertSid = advapi32
      .lookupFunction<
        _I32 Function(_VP, ffi.Pointer<_U16P>),
        int Function(_VP, ffi.Pointer<_U16P>)
      >('ConvertSidToStringSidW');
  late final convertSddl = advapi32
      .lookupFunction<
        _I32 Function(_U16P, _U32, ffi.Pointer<_VP>, _U32P),
        int Function(_U16P, int, ffi.Pointer<_VP>, _U32P)
      >('ConvertStringSecurityDescriptorToSecurityDescriptorW');
  late final getSdDacl = advapi32
      .lookupFunction<
        _I32 Function(_VP, _I32P, ffi.Pointer<_VP>, _I32P),
        int Function(_VP, _I32P, ffi.Pointer<_VP>, _I32P)
      >('GetSecurityDescriptorDacl');
  late final setNamedSec = advapi32
      .lookupFunction<
        _U32 Function(_U16P, _U32, _U32, _VP, _VP, _VP, _VP),
        int Function(_U16P, int, int, _VP, _VP, _VP, _VP)
      >('SetNamedSecurityInfoW');

  _VP allocZero(int bytes) => heapAlloc(heap, 0x08, bytes);
  ffi.Pointer<T> allocPtr<T extends ffi.NativeType>() =>
      allocZero(ffi.sizeOf<ffi.IntPtr>()).cast<T>();

  void freeHeap(_VP ptr) {
    if (ptr != ffi.nullptr) heapFree(heap, 0, ptr);
  }

  void freeAll(Iterable<ffi.Pointer<ffi.NativeType>> ptrs) {
    for (final p in ptrs) {
      freeHeap(p.cast());
    }
  }

  _U16P toUtf16(String text) {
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
  final tokenOut = win.allocPtr<ffi.IntPtr>();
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
  _VP userBuf = ffi.nullptr;
  final wideOut = win.allocPtr<_U16P>();
  try {
    win.getTokenInfo(tokenHandle, 1, ffi.nullptr, 0, neededOut);
    final needed = neededOut.value;
    if (needed <= 0 || needed > 4096 || wideOut == ffi.nullptr) return null;
    userBuf = win.allocZero(needed);
    if (userBuf == ffi.nullptr ||
        win.getTokenInfo(tokenHandle, 1, userBuf, needed, neededOut) == 0) {
      return null;
    }
    final sidPtr = userBuf.cast<_VP>().value;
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
    win.freeAll([userBuf, wideOut, neededOut]);
  }
}

bool _restrictWindowsDaclSync(String path, {required bool isDir}) {
  try {
    final win = _Win32Sec.instance;
    final sid = _currentWindowsUserSid(win);
    if (sid == null) return false;
    final flags = isDir ? 'OICI' : '';
    final sddlPtr = win.toUtf16('D:P(A;$flags;FA;;;$sid)(A;$flags;FA;;;SY)');
    final pathPtr = win.toUtf16(path);
    final sdOut = win.allocPtr<_VP>();
    final daclPresent = win.allocZero(4).cast<ffi.Int32>();
    final daclDefaulted = win.allocZero(4).cast<ffi.Int32>();
    final daclOut = win.allocPtr<_VP>();
    final allocs = <ffi.Pointer<ffi.NativeType>>[
      daclOut,
      daclDefaulted,
      daclPresent,
      sdOut,
      pathPtr,
      sddlPtr,
    ];
    _VP sd = ffi.nullptr;
    try {
      if (allocs.any((p) => p == ffi.nullptr)) return false;
      if (win.convertSddl(sddlPtr, 1, sdOut, ffi.nullptr) == 0) return false;
      sd = sdOut.value;
      if (sd == ffi.nullptr) return false;
      if (win.getSdDacl(sd, daclPresent, daclOut, daclDefaulted) == 0 ||
          daclPresent.value == 0 ||
          daclOut.value == ffi.nullptr) {
        return false;
      }
      const seFileObject = 1, daclInfo = 0x00000004, protectedDacl = 0x80000000;
      return win.setNamedSec(
            pathPtr,
            seFileObject,
            daclInfo | protectedDacl,
            ffi.nullptr,
            ffi.nullptr,
            daclOut.value,
            ffi.nullptr,
          ) ==
          0;
    } finally {
      if (sd != ffi.nullptr) win.localFree(sd);
      win.freeAll(allocs);
    }
  } on Object catch (e) {
    debugPrint('[bistre] windows acl failed: $e');
    return false;
  }
}
