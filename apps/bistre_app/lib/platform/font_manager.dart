import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

/// Descriptor for a locally installed or user-selected font file.
class LocalFontEntry {
  const LocalFontEntry({
    required this.familyName,
    required this.filePath,
    this.isMonospaceHint = false,
  });

  final String familyName;
  final String filePath;
  final bool isMonospaceHint;
}

/// Pure-Flutter offline local & system font discovery + runtime `FontLoader` registry.
///
/// Zero external packages, zero network fetches: reads local `.ttf`/`.otf` font files
/// directly into Flutter's engine so users can pick any installed system font or browse
/// a custom font file from disk.
class BistreFontManager {
  BistreFontManager._();

  static final Map<String, String> _loadedPathToFamily = <String, String>{};
  static List<LocalFontEntry>? _cachedSystemFonts;

  @visibleForTesting
  static List<LocalFontEntry>? debugSystemFontsOverride;

  /// Hard ceiling on font file reads so oversized or malicious fonts cannot OOM the UI isolate.
  static const int maxFontFileBytes = 16 * 1024 * 1024;

  static const List<String> _styledBaseHints = <String>[
    'bold',
    'italic',
    'oblique',
    'light',
    'black',
    'thin',
    'semil',
    'semib',
  ];

  static const List<String> _monoHints = <String>[
    'mono',
    'code',
    'consola',
    'courier',
    'cascadia',
    'hack',
    'fira',
    'iosevka',
    'inconsolata',
    'menlo',
    'ubuntu mono',
    'lucida console',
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

  /// Loads a local `.ttf` or `.otf` font file into Flutter's runtime `FontLoader`,
  /// returning the registered font family name ready for `TextStyle.fontFamily`.
  static Future<String?> loadFontFromFile(
    String filePath, {
    String? preferredFamily,
    int maxBytes = maxFontFileBytes,
  }) async {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty) return null;
    final cached = _loadedPathToFamily[trimmed];
    if (cached != null) return cached;

    final lower = trimmed.toLowerCase();
    if (!lower.endsWith('.ttf') && !lower.endsWith('.otf')) {
      return null;
    }

    final bytes = await readBoundedFontBytes(File(trimmed), maxBytes: maxBytes);
    if (bytes == null) return null;
    final derivedName =
        (preferredFamily != null && preferredFamily.trim().isNotEmpty)
        ? preferredFamily.trim()
        : _prettyNameFromPath(trimmed);
    final familyKey = 'BistreCustom_$derivedName';
    final loader = FontLoader(familyKey);
    loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
    await loader.load();
    _loadedPathToFamily[trimmed] = familyKey;
    return familyKey;
  }

  /// Scans OS system font directories cleanly off the frame path, returning deduplicated
  /// readable `.ttf`/`.otf` entries sorted alphabetically.
  static Future<List<LocalFontEntry>> discoverSystemFonts() async {
    if (debugSystemFontsOverride != null) return debugSystemFontsOverride!;
    if (_cachedSystemFonts != null) return _cachedSystemFonts!;

    final dirs = <Directory>[];
    if (Platform.isWindows) {
      final winDir = Platform.environment['WINDIR'] ?? r'C:\Windows';
      dirs.add(Directory('$winDir\\Fonts'));
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData != null && localAppData.isNotEmpty) {
        dirs.add(Directory('$localAppData\\Microsoft\\Windows\\Fonts'));
      }
    } else if (Platform.isLinux) {
      dirs.add(Directory('/usr/share/fonts'));
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        dirs.add(Directory('$home/.local/share/fonts'));
      }
    }

    final seen = <String, LocalFontEntry>{};
    for (final dir in dirs) {
      if ((await FileStat.stat(dir.path)).type !=
          FileSystemEntityType.directory) {
        continue;
      }
      try {
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is! File) continue;
          final lower = entity.path.toLowerCase();
          if (!lower.endsWith('.ttf') && !lower.endsWith('.otf')) continue;
          // Prefer Regular / base weight variants to keep the picker clean and scannable.
          final lowerBase = entity.uri.pathSegments.last.toLowerCase();
          if (_styledBaseHints.any(lowerBase.contains) ||
              lowerBase.endsWith('bd.ttf') ||
              lowerBase.endsWith('bi.ttf') ||
              lowerBase.endsWith('z.ttf')) {
            continue;
          }
          final info = await _readSfntInfo(entity);
          if (info != null && info.isStyled) continue;
          final pretty = info?.familyName ?? _prettyNameFromPath(entity.path);
          if (pretty.isEmpty) continue;
          final key = pretty.toLowerCase();
          seen.putIfAbsent(
            key,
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

    final list = seen.values.toList()
      ..sort(
        (a, b) =>
            a.familyName.toLowerCase().compareTo(b.familyName.toLowerCase()),
      );
    _cachedSystemFonts = list;
    return list;
  }

  /// Parses OpenType/TrueType `name` (NameID 16/1) plus `head`/`OS/2` style flags so regular
  /// faces like `segoeui.ttf`, `calibri.ttf`, and `amiri.ttf` are kept while true bold/italic
  /// faces are filtered out without fragile filename suffix heuristics.
  static Future<({String? familyName, bool isStyled})?> _readSfntInfo(
    File file,
  ) async {
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final fileLen = await raf.length();
      if (fileLen < 12) return null;
      final headerBytes = await raf.read(12);
      if (headerBytes.length < 12) return null;
      final hdr = ByteData.sublistView(headerBytes);
      final numTables = hdr.getUint16(4);
      if (numTables == 0 || numTables > 128) return null;

      final dirLen = numTables * 16;
      final dirBytes = await raf.read(dirLen);
      if (dirBytes.length < dirLen) return null;
      final dir = ByteData.sublistView(dirBytes);

      int? nameOffset;
      int? nameLength;
      int? headOffset;
      int? headLength;
      int? os2Offset;
      int? os2Length;
      for (var i = 0; i < numTables; i++) {
        final base = i * 16;
        final tag = dir.getUint32(base);
        if (tag == 0x6E616D65) {
          // 'name'
          nameOffset = dir.getUint32(base + 8);
          nameLength = dir.getUint32(base + 12);
        } else if (tag == 0x68656164) {
          // 'head'
          headOffset = dir.getUint32(base + 8);
          headLength = dir.getUint32(base + 12);
        } else if (tag == 0x4F532F32) {
          // 'OS/2'
          os2Offset = dir.getUint32(base + 8);
          os2Length = dir.getUint32(base + 12);
        }
      }
      var isStyled = false;
      if (headOffset != null &&
          headLength != null &&
          headLength >= 46 &&
          headOffset + 46 <= fileLen) {
        await raf.setPosition(headOffset + 44);
        final macBytes = await raf.read(2);
        if (macBytes.length == 2) {
          final macStyle = ByteData.sublistView(macBytes).getUint16(0);
          if ((macStyle & 0x03) != 0) isStyled = true;
        }
      }
      if (!isStyled &&
          os2Offset != null &&
          os2Length != null &&
          os2Length >= 64 &&
          os2Offset + 64 <= fileLen) {
        await raf.setPosition(os2Offset + 62);
        final selBytes = await raf.read(2);
        if (selBytes.length == 2) {
          final fsSel = ByteData.sublistView(selBytes).getUint16(0);
          // Bit 0: ITALIC, Bit 5: BOLD, Bit 9: OBLIQUE.
          if ((fsSel & 0x0221) != 0) isStyled = true;
        }
      }
      if (nameOffset == null || nameLength == null || nameLength < 6) {
        return (familyName: null, isStyled: isStyled);
      }
      // Cap read to 64 KiB so huge CJK fonts never stall discovery.
      final clampedLen = nameLength > 65536 ? 65536 : nameLength;
      if (nameOffset + clampedLen > fileLen) {
        return (familyName: null, isStyled: isStyled);
      }
      await raf.setPosition(nameOffset);
      final tblBytes = await raf.read(clampedLen);
      if (tblBytes.length < 6) return (familyName: null, isStyled: isStyled);
      final tbl = ByteData.sublistView(tblBytes);
      final count = tbl.getUint16(2);
      final stringStorageOffset = tbl.getUint16(4);

      String? preferred;
      String? family;
      final maxRecords = count > 256 ? 256 : count;
      for (var i = 0; i < maxRecords; i++) {
        final recBase = 6 + i * 12;
        if (recBase + 12 > tblBytes.length) break;
        final platformId = tbl.getUint16(recBase);
        final nameId = tbl.getUint16(recBase + 6);
        if (nameId != 1 && nameId != 16) continue;
        final len = tbl.getUint16(recBase + 8);
        final strOff = stringStorageOffset + tbl.getUint16(recBase + 10);
        if (len == 0 || strOff + len > tblBytes.length) continue;

        String? decoded;
        if (platformId == 3 || platformId == 0) {
          // UTF-16BE (Windows / Unicode)
          if (len.isOdd) continue;
          final units = <int>[];
          for (var j = 0; j < len; j += 2) {
            units.add((tblBytes[strOff + j] << 8) | tblBytes[strOff + j + 1]);
          }
          decoded = String.fromCharCodes(units).trim();
        } else if (platformId == 1) {
          // Mac Roman ASCII subset
          decoded = String.fromCharCodes(tblBytes.sublist(strOff, strOff + len))
              .trim();
        }
        if (decoded == null || decoded.isEmpty) continue;
        if (nameId == 16) {
          preferred ??= decoded;
          if (platformId == 3) preferred = decoded;
        } else {
          family ??= decoded;
          if (platformId == 3) family = decoded;
        }
      }
      final result = (preferred ?? family)?.trim();
      final clean = (result == null || result.isEmpty || result.startsWith('.'))
          ? null
          : result;
      return (familyName: clean, isStyled: isStyled);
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
