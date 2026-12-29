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

  const BistreLocaleCatalog.packed({
    required String locale,
    required TextDirection direction,
    required String packedMessages,
  }) : this._(
         locale: locale,
         direction: direction,
         packedMessages: packedMessages,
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
         bytes: bytes,
         offsets: offsets,
         lengths: lengths,
         cache: <int, String>{},
       );

  const BistreLocaleCatalog._({
    required this.locale,
    required this.direction,
    List<String>? messages,
    String? packedMessages,
    Uint8List? bytes,
    Uint32List? offsets,
    Uint32List? lengths,
    Map<int, String>? cache,
  }) : _messages = messages,
       _packedMessages = packedMessages,
       _bytes = bytes,
       _offsets = offsets,
       _lengths = lengths,
       _cache = cache;

  static const int kMaxDecodedCacheEntries = 256;
  static String? _lastPackedSource;
  static List<String>? _lastUnpacked;

  static List<String> _unpack(String packed) {
    if (identical(_lastPackedSource, packed) && _lastUnpacked != null) {
      return _lastUnpacked!;
    }
    final decoded = packed.isEmpty
        ? ''
        : utf8.decode(gzip.decode(packed.codeUnits));
    final list = decoded.isEmpty ? const <String>[] : decoded.split('\x00');
    _lastPackedSource = packed;
    return _lastUnpacked = list;
  }

  final String locale;
  final TextDirection direction;
  final List<String>? _messages;
  final String? _packedMessages;
  final Uint8List? _bytes;
  final Uint32List? _offsets;
  final Uint32List? _lengths;
  final Map<int, String>? _cache;

  List<String>? get _resolvedMessages =>
      _messages ?? (_packedMessages == null ? null : _unpack(_packedMessages));

  int get length => _offsets?.length ?? _resolvedMessages!.length;
  bool get isEmpty => length == 0;
  bool get isNotEmpty => length > 0;

  @visibleForTesting
  int get cachedEntryCount => _cache?.length ?? 0;

  /// Clears any on-demand decoded UTF-8 string cache entries.
  void clearCache() => _cache?.clear();

  /// Returns the non-empty message for [key], or `null` if absent or empty.
  String? lookup(L10nKey key) {
    final idx = key.index;
    final messages = _resolvedMessages;
    if (messages != null) {
      if (idx >= messages.length) return null;
      final msg = messages[idx];
      return msg.isEmpty ? null : msg;
    }
    final offsets = _offsets!;
    final lengths = _lengths!;
    if (idx >= offsets.length) return null;
    final byteLen = lengths[idx];
    if (byteLen == 0) return null;
    final cache = _cache!;
    final cached = cache[idx];
    if (cached != null) {
      if (cache.length >= kMaxDecodedCacheEntries) {
        cache.remove(idx);
        cache[idx] = cached;
      }
      return cached;
    }
    final start = offsets[idx];
    final decoded = utf8.decode(
      Uint8List.sublistView(_bytes!, start, start + byteLen),
    );
    if (cache.length >= kMaxDecodedCacheEntries) {
      cache.remove(cache.keys.first);
    }
    return cache[idx] = decoded;
  }
}

/// Indexes a gzip-compressed binary locale table (`assets/l10n/<locale>.bin.gz`)
/// into a single contiguous UTF-8 byte buffer with per-key slice offsets.
BistreLocaleCatalog decodeLocaleCatalogBinGz(String locale, Uint8List gzBytes) {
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
  return BistreLocaleCatalog._utf8Table(
    locale: normalizeLocaleCode(locale),
    direction: dir,
    bytes: raw,
    offsets: offsets,
    lengths: lengths,
  );
}
