import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import 'l10n_icu_runtime.dart';
import 'l10n_keys.g.dart';

/// Single-locale catalog backed either by an indexed UTF-8 byte-slice table
/// decoded on demand with a bounded LRU cache or by an explicit message list.
class BistreLocaleCatalog {
  const BistreLocaleCatalog({
    required String locale,
    required TextDirection direction,
    List<String> messages = const <String>[],
  }) : this._(locale: locale, direction: direction, messages: messages);

  /// Creates a catalog backed by a gzip-compressed `BL10` binary table stored
  /// as a Latin-1 string, decoded lazily on first lookup into the UTF-8 table.
  BistreLocaleCatalog.lazyBinGz({
    required String locale,
    required TextDirection direction,
    required String gzipLatin1,
  }) : this._(
         locale: locale,
         direction: direction,
         table: _Utf8Table.lazyBinGz(gzipLatin1),
       );

  BistreLocaleCatalog._utf8Table({
    required String locale,
    required TextDirection direction,
    required Uint8List bytes,
    required Uint32List offsets,
    required Uint32List lengths,
  }) : this._(
         locale: locale,
         direction: direction,
         table: _Utf8Table(bytes: bytes, offsets: offsets, lengths: lengths),
       );

  const BistreLocaleCatalog._({
    required this.locale,
    required this.direction,
    List<String>? messages,
    _Utf8Table? table,
  }) : _messages = messages,
       _table = table;

  static const int kMaxDecodedCacheEntries = 256;

  final String locale;
  final TextDirection direction;
  final List<String>? _messages;
  final _Utf8Table? _table;

  int get length => _table?.length ?? _messages!.length;
  bool get isEmpty => length == 0;
  bool get isNotEmpty => length > 0;

  @visibleForTesting
  int get cachedEntryCount => _table?.cachedEntryCount ?? 0;

  @visibleForTesting
  bool get hasDecodedTable => _table?.hasDecodedTable ?? false;

  bool get canRehydrateFromGzip => _table?.canRehydrateFromGzip ?? false;

  /// Clears any on-demand decoded UTF-8 string cache entries.
  void clearCache() => _table?.clearCache();

  /// Releases decompressed UTF-8 byte, offset, and length buffers when the
  /// catalog can rehydrate from gzip, and always clears the decode cache.
  void evictDecodedTable() => _table?.evictDecodedTable();

  /// Returns the non-empty message for [key], or `null` if absent or empty.
  String? lookup(L10nKey key) {
    final idx = key.index;
    final table = _table;
    if (table != null) {
      return table.lookup(idx);
    }
    final messages = _messages!;
    if (idx >= messages.length) return null;
    final msg = messages[idx];
    return msg.isEmpty ? null : msg;
  }
}

final class _Utf8Table {
  _Utf8Table({
    required Uint8List bytes,
    required Uint32List offsets,
    required Uint32List lengths,
  }) : _bytes = bytes,
       _offsets = offsets,
       _lengths = lengths;

  _Utf8Table.lazyBinGz(String gzipLatin1) : _gzipLatin1 = gzipLatin1;

  String? _gzipLatin1;
  Uint8List? _bytes;
  Uint32List? _offsets;
  Uint32List? _lengths;
  final Map<int, String> _cache = <int, String>{};

  int get cachedEntryCount => _cache.length;
  bool get hasDecodedTable =>
      _bytes != null || _offsets != null || _lengths != null;
  bool get canRehydrateFromGzip => _gzipLatin1 != null;

  void clearCache() => _cache.clear();

  void evictDecodedTable() {
    _cache.clear();
    if (_gzipLatin1 == null) return;
    _bytes = null;
    _offsets = null;
    _lengths = null;
  }

  void _ensureDecoded() {
    if (_offsets != null) return;
    final encoded = _gzipLatin1!;
    final parsed = _parseLocaleBinGz(Uint8List.fromList(encoded.codeUnits));
    _bytes = parsed.bytes;
    _offsets = parsed.offsets;
    _lengths = parsed.lengths;
  }

  int get length {
    _ensureDecoded();
    return _offsets!.length;
  }

  String? lookup(int idx) {
    _ensureDecoded();
    final offsets = _offsets!;
    final lengths = _lengths!;
    if (idx >= offsets.length) return null;
    final byteLen = lengths[idx];
    if (byteLen == 0) return null;
    final cached = _cache[idx];
    if (cached != null) {
      if (_cache.length >= BistreLocaleCatalog.kMaxDecodedCacheEntries) {
        _cache.remove(idx);
        _cache[idx] = cached;
      }
      return cached;
    }
    final start = offsets[idx];
    final decoded = utf8.decode(
      Uint8List.sublistView(_bytes!, start, start + byteLen),
    );
    if (_cache.length >= BistreLocaleCatalog.kMaxDecodedCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    return _cache[idx] = decoded;
  }
}

({
  TextDirection direction,
  Uint8List bytes,
  Uint32List offsets,
  Uint32List lengths,
})
_parseLocaleBinGz(Uint8List gzBytes) {
  final raw = Uint8List.fromList(gzip.decode(gzBytes));
  if (raw.length < 10 ||
      raw[0] != 0x42 ||
      raw[1] != 0x4C ||
      raw[2] != 0x31 ||
      raw[3] != 0x30 ||
      raw[4] != 1) {
    throw const FormatException('invalid_l10n_bin_header');
  }
  final dir = (raw[5] & 1) != 0 ? TextDirection.rtl : TextDirection.ltr;
  final data = ByteData.sublistView(raw);
  final count = data.getUint32(6, Endian.little);
  var offset = 10;
  final offsets = Uint32List(count);
  final lengths = Uint32List(count);
  for (var i = 0; i < count; i++) {
    if (offset + 4 > raw.length) {
      throw const FormatException('truncated_l10n_bin_len');
    }
    final byteLen = data.getUint32(offset, Endian.little);
    offset += 4;
    if (offset + byteLen > raw.length) {
      throw const FormatException('truncated_l10n_bin_str');
    }
    offsets[i] = offset;
    lengths[i] = byteLen;
    offset += byteLen;
  }
  return (direction: dir, bytes: raw, offsets: offsets, lengths: lengths);
}

/// Indexes a gzip-compressed binary locale table (`assets/l10n/<locale>.bin.gz`)
/// into a single contiguous UTF-8 byte buffer with per-key slice offsets.
BistreLocaleCatalog decodeLocaleCatalogBinGz(String locale, Uint8List gzBytes) {
  final parsed = _parseLocaleBinGz(gzBytes);
  return BistreLocaleCatalog._utf8Table(
    locale: normalizeLocaleCode(locale),
    direction: parsed.direction,
    bytes: parsed.bytes,
    offsets: parsed.offsets,
    lengths: parsed.lengths,
  );
}
