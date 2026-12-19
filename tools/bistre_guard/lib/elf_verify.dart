import 'dart:io';
import 'dart:typed_data';

/// Minimum Android 15+ page alignment for every ELF `PT_LOAD` segment (16 KiB).
const int requiredLoadAlignment = 0x4000;

/// Maximum Linux glibc / libstdc++ symbol versions allowed for Ubuntu 20.04 compatibility.
const String defaultMaxGlibcVersion = '2.31';
const String defaultMaxGlibcxxVersion = '3.4.28';

/// Result of verifying one ELF64 shared object's `PT_LOAD` alignment and congruence.
class ElfAlignmentResult {
  const ElfAlignmentResult(this.name, this.loadAlignments, this.error);
  final String name;
  final List<int> loadAlignments;
  final String? error;

  bool get isValid =>
      error == null &&
      loadAlignments.isNotEmpty &&
      loadAlignments.every(
        (a) => _isPowerOfTwo(a) && a >= requiredLoadAlignment,
      );

  String describe() {
    if (error != null) return 'FAIL $name: $error';
    final hex = loadAlignments
        .map((a) => '0x${a.toRadixString(16)}')
        .join(', ');
    if (loadAlignments.isEmpty) return 'FAIL $name: zero PT_LOAD segments';
    return '${isValid ? 'OK  ' : 'FAIL'} $name: PT_LOAD p_align [$hex]';
  }
}

/// Result of verifying `GLIBC_` and `GLIBCXX_` symbol version ceilings in an ELF64 binary.
class ElfSymbolFloorResult {
  const ElfSymbolFloorResult({
    required this.name,
    required this.maxGlibcFound,
    required this.maxGlibcxxFound,
    required this.violations,
  });

  final String name;
  final String? maxGlibcFound;
  final String? maxGlibcxxFound;
  final List<String> violations;

  bool get isValid => violations.isEmpty;
}

bool _isPowerOfTwo(int v) => v > 0 && (v & (v - 1)) == 0;

/// Parses a little-endian ELF64 image and verifies every `PT_LOAD` segment has:
/// - power-of-2 `p_align >= 0x4000` (16 KiB), and
/// - `p_offset % p_align == p_vaddr % p_align` plus `p_offset % 0x4000 == p_vaddr % 0x4000` (`A-160`).
ElfAlignmentResult verifyElfBytes(String name, Uint8List bytes) {
  if (bytes.length < 64 ||
      bytes[0] != 0x7f ||
      bytes[1] != 0x45 ||
      bytes[2] != 0x4c ||
      bytes[3] != 0x46) {
    return ElfAlignmentResult(name, const <int>[], 'not an ELF file');
  }
  if (bytes[4] != 2) {
    return ElfAlignmentResult(name, const <int>[], 'not ELF64 (EI_CLASS)');
  }
  if (bytes[5] != 1) {
    return ElfAlignmentResult(name, const <int>[], 'not little-endian');
  }
  final data = ByteData.sublistView(bytes);
  final phoff = data.getUint64(0x20, Endian.little);
  final phentsize = data.getUint16(0x36, Endian.little);
  final phnum = data.getUint16(0x38, Endian.little);
  if (phentsize < 0x38) {
    return ElfAlignmentResult(name, const <int>[], 'invalid e_phentsize');
  }
  if (phoff < 0 || phoff > bytes.length) {
    return ElfAlignmentResult(name, const <int>[], 'invalid e_phoff');
  }
  final aligns = <int>[];
  for (var i = 0; i < phnum; i++) {
    final off = phoff + i * phentsize;
    if (off < phoff || off + 0x38 > bytes.length) {
      return ElfAlignmentResult(name, aligns, 'truncated program headers');
    }
    if (data.getUint32(off, Endian.little) == 1) {
      final pOffset = data.getUint64(off + 0x08, Endian.little);
      final pVaddr = data.getUint64(off + 0x10, Endian.little);
      final pAlign = data.getUint64(off + 0x30, Endian.little);
      aligns.add(pAlign);
      if (!_isPowerOfTwo(pAlign)) {
        return ElfAlignmentResult(
          name,
          aligns,
          'PT_LOAD #$i has non-power-of-2 p_align 0x${pAlign.toRadixString(16)}',
        );
      }
      if (pAlign < requiredLoadAlignment) {
        return ElfAlignmentResult(
          name,
          aligns,
          'PT_LOAD #$i p_align 0x${pAlign.toRadixString(16)} < 0x4000',
        );
      }
      if ((pOffset % pAlign) != (pVaddr % pAlign) ||
          (pOffset % requiredLoadAlignment) !=
              (pVaddr % requiredLoadAlignment)) {
        return ElfAlignmentResult(
          name,
          aligns,
          'PT_LOAD #$i p_offset (0x${pOffset.toRadixString(16)}) and p_vaddr '
          '(0x${pVaddr.toRadixString(16)}) are not congruent mod 0x${pAlign.toRadixString(16)}',
        );
      }
    }
  }
  return ElfAlignmentResult(name, aligns, null);
}

/// Parses ELF64 `SHT_GNU_verneed` (`0x6ffffffe`) entries and verifies every needed
/// `GLIBC_` and `GLIBCXX_` symbol stays at or below [maxGlibc] / [maxGlibcxx].
ElfSymbolFloorResult verifyElfSymbolFloors(
  String name,
  Uint8List bytes, {
  String maxGlibc = defaultMaxGlibcVersion,
  String maxGlibcxx = defaultMaxGlibcxxVersion,
}) {
  if (bytes.length < 64 ||
      bytes[0] != 0x7f ||
      bytes[1] != 0x45 ||
      bytes[2] != 0x4c ||
      bytes[3] != 0x46 ||
      bytes[4] != 2 ||
      bytes[5] != 1) {
    return ElfSymbolFloorResult(
      name: name,
      maxGlibcFound: null,
      maxGlibcxxFound: null,
      violations: <String>['$name is not a little-endian ELF64 binary'],
    );
  }
  final data = ByteData.sublistView(bytes);
  final shoff = data.getUint64(0x28, Endian.little);
  final shentsize = data.getUint16(0x3a, Endian.little);
  final shnum = data.getUint16(0x3c, Endian.little);
  final versions = <String>[];
  if (shoff > 0 &&
      shentsize >= 64 &&
      shoff + shnum * shentsize <= bytes.length) {
    for (var i = 0; i < shnum; i++) {
      final sh = shoff + i * shentsize;
      final shType = data.getUint32(sh + 0x04, Endian.little);
      if (shType != 0x6ffffffe) continue; // SHT_GNU_verneed
      final secOff = data.getUint64(sh + 0x18, Endian.little);
      final secSize = data.getUint64(sh + 0x20, Endian.little);
      final strIdx = data.getUint32(sh + 0x28, Endian.little);
      if (strIdx >= shnum || secOff + secSize > bytes.length) continue;
      final strSh = shoff + strIdx * shentsize;
      final strOff = data.getUint64(strSh + 0x18, Endian.little);
      final strSize = data.getUint64(strSh + 0x20, Endian.little);
      if (strOff + strSize > bytes.length) continue;
      _collectVerneedStrings(
        bytes,
        data,
        secOff,
        secOff + secSize,
        strOff,
        strOff + strSize,
        versions,
      );
    }
  }
  return _evaluateSymbolVersions(
    name,
    versions,
    maxGlibc: maxGlibc,
    maxGlibcxx: maxGlibcxx,
  );
}

void _collectVerneedStrings(
  Uint8List bytes,
  ByteData data,
  int secStart,
  int secEnd,
  int strStart,
  int strEnd,
  List<String> out,
) {
  var pos = secStart;
  var guard = 0;
  while (pos + 16 <= secEnd && guard < 4096) {
    guard++;
    final cnt = data.getUint16(pos + 2, Endian.little);
    final auxRel = data.getUint32(pos + 8, Endian.little);
    final nextRel = data.getUint32(pos + 12, Endian.little);
    var auxPos = pos + auxRel;
    for (var a = 0; a < cnt && auxPos + 16 <= secEnd; a++) {
      final nameOff = data.getUint32(auxPos + 8, Endian.little);
      final auxNext = data.getUint32(auxPos + 12, Endian.little);
      final absName = strStart + nameOff;
      if (absName >= strStart && absName < strEnd) {
        var end = absName;
        while (end < strEnd && bytes[end] != 0) {
          end++;
        }
        out.add(String.fromCharCodes(bytes, absName, end));
      }
      if (auxNext == 0) break;
      auxPos += auxNext;
    }
    if (nextRel == 0) break;
    pos += nextRel;
  }
}

ElfSymbolFloorResult _evaluateSymbolVersions(
  String name,
  List<String> symbols, {
  required String maxGlibc,
  required String maxGlibcxx,
}) {
  String? maxGlibcFound;
  String? maxGlibcxxFound;
  final violations = <String>[];
  for (final sym in symbols) {
    if (sym.startsWith('GLIBC_')) {
      final v = sym.substring(6);
      if (RegExp(r'^\d+(?:\.\d+)*$').hasMatch(v)) {
        if (maxGlibcFound == null ||
            compareDottedVersion(v, maxGlibcFound) > 0) {
          maxGlibcFound = v;
        }
        if (compareDottedVersion(v, maxGlibc) > 0) {
          violations.add('$name requires $sym (> GLIBC_$maxGlibc floor)');
        }
      }
    } else if (sym.startsWith('GLIBCXX_')) {
      final v = sym.substring(8);
      if (RegExp(r'^\d+(?:\.\d+)*$').hasMatch(v)) {
        if (maxGlibcxxFound == null ||
            compareDottedVersion(v, maxGlibcxxFound) > 0) {
          maxGlibcxxFound = v;
        }
        if (compareDottedVersion(v, maxGlibcxx) > 0) {
          violations.add('$name requires $sym (> GLIBCXX_$maxGlibcxx floor)');
        }
      }
    }
  }
  return ElfSymbolFloorResult(
    name: name,
    maxGlibcFound: maxGlibcFound,
    maxGlibcxxFound: maxGlibcxxFound,
    violations: violations,
  );
}

/// Compares two dotted numeric version strings (`2.31` vs `2.39`, `3.4.28` vs `3.4.30`).
int compareDottedVersion(String a, String b) {
  final pa = a.split('.').map(int.parse).toList();
  final pb = b.split('.').map(int.parse).toList();
  final len = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < len; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  return 0;
}

/// Verifies a `.so`, a directory of `.so` files, or every `lib/arm64-v8a/*.so` inside an APK.
List<ElfAlignmentResult> verifyElfPath(String path) {
  final type = FileSystemEntity.typeSync(path);
  if (type == FileSystemEntityType.directory) {
    return <ElfAlignmentResult>[
      for (final f
          in Directory(path)
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('.so')))
        verifyElfBytes(f.path, f.readAsBytesSync()),
    ];
  }
  if (type != FileSystemEntityType.file) {
    return <ElfAlignmentResult>[
      ElfAlignmentResult(path, const <int>[], 'path not found'),
    ];
  }
  final bytes = File(path).readAsBytesSync();
  if (path.endsWith('.apk') || path.endsWith('.zip')) {
    final Map<String, Uint8List> libs;
    try {
      libs = readZipEntries(
        bytes,
        (n) => n.startsWith('lib/arm64-v8a/') && n.endsWith('.so'),
      );
    } on FormatException catch (e) {
      return <ElfAlignmentResult>[
        ElfAlignmentResult(
          path,
          const <int>[],
          'invalid APK/ZIP: ${e.message}',
        ),
      ];
    } on RangeError catch (e) {
      return <ElfAlignmentResult>[
        ElfAlignmentResult(path, const <int>[], 'truncated APK/ZIP: $e'),
      ];
    }
    if (libs.isEmpty) {
      return <ElfAlignmentResult>[
        ElfAlignmentResult(path, const <int>[], 'no lib/arm64-v8a/*.so'),
      ];
    }
    return <ElfAlignmentResult>[
      for (final e in libs.entries) verifyElfBytes(e.key, e.value),
    ];
  }
  return <ElfAlignmentResult>[verifyElfBytes(path, bytes)];
}

void _requireRange(int offset, int length, int total, String label) {
  if (offset < 0 || length < 0 || offset > total || length > total - offset) {
    throw FormatException(
      'ZIP out-of-bounds $label ($offset+$length > $total)',
    );
  }
}

/// Bounds-checked ZIP & ZIP64 central-directory reader (stored + deflate) for APK inspection (`A-160`).
Map<String, Uint8List> readZipEntries(
  Uint8List bytes,
  bool Function(String name) include,
) {
  if (bytes.length < 22) {
    throw const FormatException('ZIP file shorter than EOCD header');
  }
  final data = ByteData.sublistView(bytes);
  var eocd = -1;
  final minPos = bytes.length - 22 - 0xffff < 0
      ? 0
      : bytes.length - 22 - 0xffff;
  for (var i = bytes.length - 22; i >= minPos; i--) {
    if (data.getUint32(i, Endian.little) == 0x06054b50) {
      final commentLen = data.getUint16(i + 20, Endian.little);
      if (i + 22 + commentLen == bytes.length) {
        eocd = i;
        break;
      }
    }
  }
  if (eocd == -1) throw const FormatException('ZIP end of central directory');
  var count = data.getUint16(eocd + 10, Endian.little);
  var cd = data.getUint32(eocd + 16, Endian.little);

  // ZIP64 End of Central Directory Locator (20 bytes immediately preceding EOCD).
  if ((count == 0xffff || cd == 0xffffffff) ||
      (eocd >= 20 && data.getUint32(eocd - 20, Endian.little) == 0x07064b50)) {
    final loc = eocd - 20;
    if (loc < 0 || data.getUint32(loc, Endian.little) != 0x07064b50) {
      throw const FormatException('ZIP64 EOCD locator missing');
    }
    final z64Off = data.getUint64(loc + 8, Endian.little);
    _requireRange(z64Off, 56, bytes.length, 'ZIP64 EOCD');
    if (data.getUint32(z64Off, Endian.little) != 0x06064b50) {
      throw const FormatException('ZIP64 EOCD signature invalid');
    }
    count = data.getUint64(z64Off + 32, Endian.little);
    cd = data.getUint64(z64Off + 48, Endian.little);
  }
  if (count < 0 || count > 1000000) {
    throw FormatException('unreasonable ZIP entry count $count');
  }

  final out = <String, Uint8List>{};
  for (var i = 0; i < count; i++) {
    _requireRange(cd, 46, bytes.length, 'central directory header');
    if (data.getUint32(cd, Endian.little) != 0x02014b50) {
      throw const FormatException('ZIP central directory signature');
    }
    final method = data.getUint16(cd + 10, Endian.little);
    var compSize = data.getUint32(cd + 20, Endian.little);
    final uncompSize32 = data.getUint32(cd + 24, Endian.little);
    final nameLen = data.getUint16(cd + 28, Endian.little);
    final extraLen = data.getUint16(cd + 30, Endian.little);
    final commentLen = data.getUint16(cd + 32, Endian.little);
    var localOff = data.getUint32(cd + 42, Endian.little);
    final totalRecLen = 46 + nameLen + extraLen + commentLen;
    _requireRange(cd, totalRecLen, bytes.length, 'central directory record');
    final name = String.fromCharCodes(bytes, cd + 46, cd + 46 + nameLen);
    if (compSize == 0xffffffff ||
        uncompSize32 == 0xffffffff ||
        localOff == 0xffffffff) {
      final parsed = _parseZip64Extra(
        data,
        cd + 46 + nameLen,
        extraLen,
        needUncomp: uncompSize32 == 0xffffffff,
        needComp: compSize == 0xffffffff,
        needLocalOff: localOff == 0xffffffff,
      );
      if (parsed.compSize != null) compSize = parsed.compSize!;
      if (parsed.localOff != null) localOff = parsed.localOff!;
    }
    cd += totalRecLen;
    if (!include(name)) continue;
    _requireRange(localOff, 30, bytes.length, 'local file header');
    if (data.getUint32(localOff, Endian.little) != 0x04034b50) {
      throw FormatException('invalid ZIP local file header for $name');
    }
    final lNameLen = data.getUint16(localOff + 26, Endian.little);
    final lExtraLen = data.getUint16(localOff + 28, Endian.little);
    final start = localOff + 30 + lNameLen + lExtraLen;
    _requireRange(start, compSize, bytes.length, 'entry payload ($name)');
    final raw = Uint8List.sublistView(bytes, start, start + compSize);
    if (method == 0) {
      out[name] = raw;
    } else if (method == 8) {
      out[name] = Uint8List.fromList(ZLibDecoder(raw: true).convert(raw));
    } else {
      throw FormatException('unsupported ZIP method $method for $name');
    }
  }
  return out;
}

({int? compSize, int? localOff}) _parseZip64Extra(
  ByteData data,
  int extraStart,
  int extraLen, {
  required bool needUncomp,
  required bool needComp,
  required bool needLocalOff,
}) {
  final end = extraStart + extraLen;
  var pos = extraStart;
  while (pos + 4 <= end) {
    final headerId = data.getUint16(pos, Endian.little);
    final blockLen = data.getUint16(pos + 2, Endian.little);
    pos += 4;
    if (pos + blockLen > end) {
      throw const FormatException('truncated ZIP extra field');
    }
    if (headerId == 0x0001) {
      var cursor = pos;
      final blockEnd = pos + blockLen;
      if (needUncomp) {
        if (cursor + 8 > blockEnd) {
          throw const FormatException('truncated ZIP64 uncompressed size');
        }
        cursor += 8;
      }
      int? comp;
      if (needComp) {
        if (cursor + 8 > blockEnd) {
          throw const FormatException('truncated ZIP64 compressed size');
        }
        comp = data.getUint64(cursor, Endian.little);
        cursor += 8;
      }
      int? off;
      if (needLocalOff) {
        if (cursor + 8 > blockEnd) {
          throw const FormatException('truncated ZIP64 local header offset');
        }
        off = data.getUint64(cursor, Endian.little);
      }
      return (compSize: comp, localOff: off);
    }
    pos += blockLen;
  }
  throw const FormatException('ZIP64 extra field (0x0001) missing');
}
