import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import 'host_memory.dart' show BoundedByteLruCache, IdleMemoryManager;
import 'target_platform.dart';

/// Descriptor for a locally installed or user-selected font file.
class LocalFontEntry {
  const LocalFontEntry({
    required this.familyName,
    required this.filePath,
    this.isMonospaceHint = false,
  });

  final String familyName, filePath;
  final bool isMonospaceHint;
}

/// Pure-Flutter offline local & system font discovery + runtime `FontLoader` registry.
///
/// Zero external packages, zero network fetches: reads local `.ttf`/`.otf` font files
/// directly into Flutter's engine so users can pick any installed system font or browse
/// a custom font file from disk.
class BistreFontManager {
  BistreFontManager._();

  static final BoundedByteLruCache<String, String> _loadedPathToFamily =
      BoundedByteLruCache<String, String>(
        name: 'loaded_font_paths',
        maxEntries: 64,
        maxBytes: 16 * 1024,
        evictOnIdle: false,
      );
  static List<LocalFontEntry>? _cachedSystemFonts;
  static bool _idleHookRegistered = false;

  static void _ensureIdleHookRegistered() {
    if (_idleHookRegistered) return;
    _idleHookRegistered = true;
    IdleMemoryManager.instance.registerCacheClearHook(clearSystemFontsCache);
  }

  /// Clears cached system font metadata so the picker rescans disk on next open.
  static void clearSystemFontsCache() {
    _cachedSystemFonts = null;
  }

  @visibleForTesting
  static bool get debugHasCachedSystemFonts => _cachedSystemFonts != null;

  @visibleForTesting
  static void debugSetCachedSystemFonts(List<LocalFontEntry>? fonts) {
    _cachedSystemFonts = fonts;
    if (fonts != null) _ensureIdleHookRegistered();
  }

  @visibleForTesting
  static List<LocalFontEntry>? debugSystemFontsOverride;

  /// Hard ceiling on font file reads so oversized or malicious fonts cannot OOM the UI isolate.
  static const int maxFontFileBytes = 16 * 1024 * 1024;

  static const List<String> _styledBaseHints = [
    'bold', 'italic', 'oblique', 'light', 'black', 'thin', 'semil', 'semib', //
  ];

  static const List<String> _monoHints = [
    'mono', 'code', 'consola', 'courier', 'cascadia', 'hack', 'fira', //
    'iosevka', 'inconsolata', 'menlo', 'ubuntu mono', 'lucida console',
  ];

  /// Reads up to [maxBytes] from [file] asynchronously without allocating past the cap.
  static Future<Uint8List?> readBoundedFontBytes(
    File file, {
    int maxBytes = maxFontFileBytes,
  }) async {
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final len = await raf.length();
      if (len < 64 || len > maxBytes) return null;
      final bytes = await raf.read(len);
      return bytes.length < 64 ? null : bytes;
    } on FileSystemException {
      return null;
    } finally {
      await raf?.close();
    }
  }

  static bool _isFontFile(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.ttf') || lower.endsWith('.otf');
  }

  /// Loads a local `.ttf` or `.otf` font file into Flutter's runtime `FontLoader`,
  /// returning the registered font family name ready for `TextStyle.fontFamily`.
  static Future<String?> loadFontFromFile(
    String filePath, {
    String? preferredFamily,
    int maxBytes = maxFontFileBytes,
  }) async {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty || !_isFontFile(trimmed)) return null;
    if (_loadedPathToFamily.get(trimmed) case final cached?) return cached;
    final bytes = await readBoundedFontBytes(File(trimmed), maxBytes: maxBytes);
    if (bytes == null) return null;
    final pref = preferredFamily?.trim() ?? '';
    final familyKey =
        'BistreCustom_${pref.isNotEmpty ? pref : _prettyNameFromPath(trimmed)}';
    await (FontLoader(
      familyKey,
    )..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)))).load();
    _loadedPathToFamily.put(
      trimmed,
      familyKey,
      bytes: (trimmed.length + familyKey.length) * 2 + 32,
    );
    return familyKey;
  }

  /// Scans OS system font directories on a background Dart isolate so the UI
  /// thread never blocks on Windows/Linux font folder enumeration or SFNT header reads.
  static Future<List<LocalFontEntry>> discoverSystemFonts() async {
    if (debugSystemFontsOverride != null) return debugSystemFontsOverride!;
    if (_cachedSystemFonts != null) return _cachedSystemFonts!;

    final env = Platform.environment;
    final dirPaths = <String>[
      if (kTargetIsWindows) ...[
        '${env['WINDIR'] ?? r'C:\Windows'}\\Fonts',
        if ((env['LOCALAPPDATA'] ?? '').isNotEmpty)
          '${env['LOCALAPPDATA']}\\Microsoft\\Windows\\Fonts',
      ] else if (kTargetIsLinux) ...[
        '/usr/share/fonts',
        if ((env['HOME'] ?? '').isNotEmpty) '${env['HOME']}/.local/share/fonts',
      ],
    ];
    final list = await Isolate.run(() => _scanSystemFontsAsync(dirPaths));
    _cachedSystemFonts = list;
    _ensureIdleHookRegistered();
    return list;
  }

  static Future<List<LocalFontEntry>> _scanSystemFontsAsync(
    List<String> dirPaths,
  ) async {
    final seen = <String, LocalFontEntry>{};
    for (final path in dirPaths) {
      final dir = Directory(path);
      if ((await FileStat.stat(dir.path)).type !=
          FileSystemEntityType.directory) {
        continue;
      }
      try {
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File || !_isFontFile(entity.path)) continue;
          final lowerBase = entity.uri.pathSegments.last.toLowerCase();
          if (_styledBaseHints.any(lowerBase.contains) ||
              lowerBase.endsWith('bd.ttf') ||
              lowerBase.endsWith('bi.ttf') ||
              lowerBase.endsWith('z.ttf')) {
            continue;
          }
          final info = await _readSfntInfoAsync(entity);
          if (info?.isStyled ?? false) continue;
          final pretty = info?.familyName ?? _prettyNameFromPath(entity.path);
          if (pretty.isEmpty) continue;
          seen.putIfAbsent(
            pretty.toLowerCase(),
            () => LocalFontEntry(
              familyName: pretty,
              filePath: entity.path,
              isMonospaceHint: _looksMonospace(pretty),
            ),
          );
        }
      } on FileSystemException {
        // Ignore restricted directories gracefully.
      }
    }
    return seen.values.toList()..sort(
      (a, b) =>
          a.familyName.toLowerCase().compareTo(b.familyName.toLowerCase()),
    );
  }

  /// Parses OpenType/TrueType `name` (NameID 16/1) plus `head`/`OS/2`
  /// style flags inside the background font-discovery isolate.
  static Future<({String? familyName, bool isStyled})?> _readSfntInfoAsync(
    File file,
  ) async {
    RandomAccessFile? raf;
    try {
      final fileRaf = await file.open();
      raf = fileRaf;
      final fileLen = await fileRaf.length();
      if (fileLen < 12) return null;
      final headerBytes = await fileRaf.read(12);
      if (headerBytes.length < 12) return null;
      final hdr = ByteData.sublistView(headerBytes);
      final numTables = hdr.getUint16(4);
      if (numTables == 0 || numTables > 128) return null;

      final dirLen = numTables * 16;
      final dirBytes = await fileRaf.read(dirLen);
      if (dirBytes.length < dirLen) return null;
      final dir = ByteData.sublistView(dirBytes);

      int? nameOffset, nameLength, headOffset, headLength, os2Offset, os2Length;
      for (var i = 0; i < numTables; i++) {
        final base = i * 16;
        final tag = dir.getUint32(base);
        final off = dir.getUint32(base + 8), len = dir.getUint32(base + 12);
        if (tag == 0x6E616D65) {
          (nameOffset, nameLength) = (off, len);
        } else if (tag == 0x68656164) {
          (headOffset, headLength) = (off, len);
        } else if (tag == 0x4F532F32) {
          (os2Offset, os2Length) = (off, len);
        }
      }
      Future<int?> readU16(int? base, int? len, int delta) async {
        if (base == null ||
            len == null ||
            len < delta + 2 ||
            base + delta + 2 > fileLen) {
          return null;
        }
        await fileRaf.setPosition(base + delta);
        final b = await fileRaf.read(2);
        return b.length == 2 ? ByteData.sublistView(b).getUint16(0) : null;
      }

      final isStyled =
          (((await readU16(headOffset, headLength, 44)) ?? 0) & 0x03 != 0) ||
          // Bit 0: ITALIC, Bit 5: BOLD, Bit 9: OBLIQUE.
          (((await readU16(os2Offset, os2Length, 62)) ?? 0) & 0x0221 != 0);
      if (nameOffset == null || nameLength == null || nameLength < 6) {
        return (familyName: null, isStyled: isStyled);
      }
      // Cap read to 64 KiB so huge CJK fonts never stall discovery.
      final clampedLen = nameLength > 65536 ? 65536 : nameLength;
      if (nameOffset + clampedLen > fileLen) {
        return (familyName: null, isStyled: isStyled);
      }
      await fileRaf.setPosition(nameOffset);
      final tblBytes = await fileRaf.read(clampedLen);
      if (tblBytes.length < 6) return (familyName: null, isStyled: isStyled);
      final tbl = ByteData.sublistView(tblBytes);
      final count = tbl.getUint16(2), strBase = tbl.getUint16(4);
      String? preferred, family;
      final maxRecords = count > 256 ? 256 : count;
      for (var i = 0; i < maxRecords; i++) {
        final recBase = 6 + i * 12;
        if (recBase + 12 > tblBytes.length) break;
        final platformId = tbl.getUint16(recBase);
        final nameId = tbl.getUint16(recBase + 6);
        if (nameId != 1 && nameId != 16) continue;
        final len = tbl.getUint16(recBase + 8);
        final strOff = strBase + tbl.getUint16(recBase + 10);
        if (len == 0 || strOff + len > tblBytes.length) continue;
        String? decoded;
        if (platformId == 3 || platformId == 0) {
          if (len.isOdd) continue;
          decoded = String.fromCharCodes([
            for (var j = 0; j < len; j += 2)
              (tblBytes[strOff + j] << 8) | tblBytes[strOff + j + 1],
          ]).trim();
        } else if (platformId == 1) {
          decoded = String.fromCharCodes(tblBytes.sublist(strOff, strOff + len))
              .trim();
        }
        if (decoded == null || decoded.isEmpty) continue;
        if (nameId == 16) {
          if (preferred == null || platformId == 3) preferred = decoded;
        } else if (family == null || platformId == 3) {
          family = decoded;
        }
      }
      final result = (preferred ?? family)?.trim();
      return (
        familyName: (result == null || result.isEmpty || result.startsWith('.'))
            ? null
            : result,
        isStyled: isStyled,
      );
    } on FileSystemException {
      return null;
    } finally {
      await raf?.close();
    }
  }

  static String _prettyNameFromPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    final fileName = normalized.split('/').last;
    final stem = fileName.replaceAll(
      RegExp(r'\.(ttf|otf)$', caseSensitive: false),
      '',
    );
    final cleaned = stem
        .replaceAll(
          RegExp(r'[-_](Regular|Normal|Book|Roman)$', caseSensitive: false),
          '',
        )
        .replaceAll('_', ' ')
        .replaceAll('-', ' ')
        .replaceAllMapped(
          RegExp(r'([a-z])([A-Z])'),
          (m) => '${m.group(1)} ${m.group(2)}',
        )
        .trim();
    if (cleaned.isEmpty) return stem;
    return cleaned[0].toUpperCase() + cleaned.substring(1);
  }

  static bool _looksMonospace(String name) {
    final lower = name.toLowerCase();
    return _monoHints.any(lower.contains);
  }
}
