import 'dart:io';
import 'dart:typed_data';

import 'package:bistre_guard/elf_verify.dart';
import 'package:bistre_guard/ledger.dart';
import 'package:bistre_guard/storage_qc.dart';
import 'package:test/test.dart';

Directory _tmp() {
  final dir = Directory.systemTemp.createTempSync('bistre_qc_test_');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

Directory _unit(
  Directory build,
  String crate,
  String hash,
  String kind,
  DateTime mtime, {
  bool withDll = false,
}) {
  final unit = Directory('${build.path}/$crate/$hash')
    ..createSync(recursive: true);
  final fp = Directory('${unit.path}/fingerprint')..createSync();
  final json = File('${fp.path}/$kind.json')..writeAsStringSync('{}');
  final out = Directory('${unit.path}/out')..createSync();
  File('${out.path}/payload.rmeta').writeAsBytesSync(List<int>.filled(64, 1));
  if (withDll) File('${out.path}/macros.dll').writeAsBytesSync(<int>[0]);
  json.setLastModifiedSync(mtime);
  return unit;
}

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// Builds a minimal little-endian ELF64 image with configurable PT_LOAD segments.
Uint8List _syntheticElf(
  List<int> loadAligns, {
  List<(int offset, int vaddr)>? offsetsAndVaddrs,
}) {
  const phoff = 64;
  const phentsize = 56;
  final bytes = Uint8List(phoff + phentsize * loadAligns.length);
  final data = ByteData.sublistView(bytes);
  bytes
    ..[0] = 0x7f
    ..[1] = 0x45
    ..[2] = 0x4c
    ..[3] = 0x46
    ..[4] = 2
    ..[5] = 1;
  data
    ..setUint64(0x20, phoff, Endian.little)
    ..setUint16(0x36, phentsize, Endian.little)
    ..setUint16(0x38, loadAligns.length, Endian.little);
  for (var i = 0; i < loadAligns.length; i++) {
    final off = phoff + i * phentsize;
    final (pOffset, pVaddr) = offsetsAndVaddrs != null
        ? offsetsAndVaddrs[i]
        : (0, 0);
    data
      ..setUint32(off, 1, Endian.little)
      ..setUint64(off + 0x08, pOffset, Endian.little)
      ..setUint64(off + 0x10, pVaddr, Endian.little)
      ..setUint64(off + 0x30, loadAligns[i], Endian.little);
  }
  return bytes;
}

/// Builds a minimal little-endian ELF64 with a SHT_GNU_verneed section and string table.
Uint8List _syntheticVerneedElf(List<String> versionNames) {
  final strBuf = BytesBuilder()..addByte(0);
  final nameOffsets = <int>[];
  for (final name in versionNames) {
    nameOffsets.add(strBuf.length);
    strBuf
      ..add(name.codeUnits)
      ..addByte(0);
  }
  final strBytes = strBuf.toBytes();
  final verneedSize = 16 + 16 * versionNames.length;
  const shoff = 64;
  const shentsize = 64;
  const shnum = 3; // null, strtab, verneed
  const strOff = shoff + shentsize * shnum;
  final vnOff = strOff + strBytes.length;
  final total = vnOff + verneedSize;
  final bytes = Uint8List(total);
  final data = ByteData.sublistView(bytes);
  bytes
    ..[0] = 0x7f
    ..[1] = 0x45
    ..[2] = 0x4c
    ..[3] = 0x46
    ..[4] = 2
    ..[5] = 1;
  data
    ..setUint64(0x28, shoff, Endian.little)
    ..setUint16(0x3a, shentsize, Endian.little)
    ..setUint16(0x3c, shnum, Endian.little);
  // Section 1: strtab
  const sh1 = shoff + shentsize;
  data
    ..setUint32(sh1 + 0x04, 3, Endian.little)
    ..setUint64(sh1 + 0x18, strOff, Endian.little)
    ..setUint64(sh1 + 0x20, strBytes.length, Endian.little);
  // Section 2: SHT_GNU_verneed (0x6ffffffe) linking to strtab (1)
  const sh2 = shoff + 2 * shentsize;
  data
    ..setUint32(sh2 + 0x04, 0x6ffffffe, Endian.little)
    ..setUint64(sh2 + 0x18, vnOff, Endian.little)
    ..setUint64(sh2 + 0x20, verneedSize, Endian.little)
    ..setUint32(sh2 + 0x28, 1, Endian.little);
  bytes.setRange(strOff, strOff + strBytes.length, strBytes);
  // Verneed header: cnt = versionNames.length, aux = 16, next = 0
  data
    ..setUint16(vnOff, 1, Endian.little)
    ..setUint16(vnOff + 2, versionNames.length, Endian.little)
    ..setUint32(vnOff + 8, 16, Endian.little)
    ..setUint32(vnOff + 12, 0, Endian.little);
  for (var i = 0; i < versionNames.length; i++) {
    final aux = vnOff + 16 + i * 16;
    data
      ..setUint32(aux + 8, nameOffsets[i], Endian.little)
      ..setUint32(
        aux + 12,
        i + 1 < versionNames.length ? 16 : 0,
        Endian.little,
      );
  }
  return bytes;
}

/// Builds a minimal stored ZIP64 archive containing one entry using the 0x0001 extra field.
Uint8List _syntheticZip64(String entryName, Uint8List payload) {
  final nameBytes = _bytes(entryName);
  final out = BytesBuilder();
  // Local file header (30 + nameLen + payload)
  final lfh = ByteData(30)
    ..setUint32(0, 0x04034b50, Endian.little)
    ..setUint16(4, 45, Endian.little)
    ..setUint16(8, 0, Endian.little) // stored
    ..setUint32(18, payload.length, Endian.little)
    ..setUint32(22, payload.length, Endian.little)
    ..setUint16(26, nameBytes.length, Endian.little);
  out
    ..add(lfh.buffer.asUint8List())
    ..add(nameBytes)
    ..add(payload);

  final cdOff = out.length;
  // ZIP64 extra field (header 0x0001, size 24: uncomp, comp, relOff)
  final extra = ByteData(28)
    ..setUint16(0, 0x0001, Endian.little)
    ..setUint16(2, 24, Endian.little)
    ..setUint64(4, payload.length, Endian.little)
    ..setUint64(12, payload.length, Endian.little)
    ..setUint64(20, 0, Endian.little);
  final cd = ByteData(46)
    ..setUint32(0, 0x02014b50, Endian.little)
    ..setUint16(10, 0, Endian.little) // stored
    ..setUint32(20, 0xffffffff, Endian.little)
    ..setUint32(24, 0xffffffff, Endian.little)
    ..setUint16(28, nameBytes.length, Endian.little)
    ..setUint16(30, 28, Endian.little)
    ..setUint32(42, 0xffffffff, Endian.little);
  out
    ..add(cd.buffer.asUint8List())
    ..add(nameBytes)
    ..add(extra.buffer.asUint8List());
  final cdSize = out.length - cdOff;

  final z64Off = out.length;
  final z64 = ByteData(56)
    ..setUint32(0, 0x06064b50, Endian.little)
    ..setUint64(4, 44, Endian.little)
    ..setUint64(24, 1, Endian.little)
    ..setUint64(32, 1, Endian.little)
    ..setUint64(40, cdSize, Endian.little)
    ..setUint64(48, cdOff, Endian.little);
  out.add(z64.buffer.asUint8List());

  final loc = ByteData(20)
    ..setUint32(0, 0x07064b50, Endian.little)
    ..setUint64(8, z64Off, Endian.little)
    ..setUint32(16, 1, Endian.little);
  out.add(loc.buffer.asUint8List());

  final eocd = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(10, 0xffff, Endian.little)
    ..setUint32(16, 0xffffffff, Endian.little);
  out.add(eocd.buffer.asUint8List());
  return out.toBytes();
}

void main() {
  group('storage QC pruner', () {
    test('keeps newest units per kind, never mixes kinds, skips DLL units', () {
      final root = _tmp();
      final build = Directory('${root.path}/target/debug/build')
        ..createSync(recursive: true);
      final t0 = DateTime(2026, 2, 3);
      final libOld = _unit(build, 'core', '0000000000000001', 'lib-core', t0);
      final libMid = _unit(
        build,
        'core',
        '0000000000000002',
        'lib-core',
        t0.add(const Duration(hours: 1)),
      );
      final libNew = _unit(
        build,
        'core',
        '0000000000000003',
        'lib-core',
        t0.add(const Duration(hours: 2)),
      );
      final testOld = _unit(
        build,
        'core',
        '0000000000000004',
        'test-lib-core',
        t0,
      );
      final macroOld = _unit(
        build,
        'derive',
        '0000000000000005',
        'lib-derive',
        t0,
        withDll: true,
      );
      _unit(
        build,
        'derive',
        '0000000000000006',
        'lib-derive',
        t0.add(const Duration(hours: 1)),
      );
      _unit(
        build,
        'derive',
        '0000000000000007',
        'lib-derive',
        t0.add(const Duration(hours: 2)),
      );

      final report = pruneWorkspace(root);

      expect(libOld.existsSync(), isFalse);
      expect(libMid.existsSync(), isFalse);
      expect(libNew.existsSync(), isTrue);
      expect(testOld.existsSync(), isTrue, reason: 'different unit kind');
      expect(macroOld.existsSync(), isTrue, reason: 'holds a proc-macro DLL');
      expect(report.removedEntries, 3);
    });

    test('keeps one incremental session per crate stem', () {
      final root = _tmp();
      final inc = Directory('${root.path}/target/debug/incremental')
        ..createSync(recursive: true);
      final old = Directory('${inc.path}/bistre_core-0aaa')..createSync();
      File('${old.path}/s').writeAsStringSync('x');
      final fresh = Directory('${inc.path}/bistre_core-0bbb')..createSync();
      File('${fresh.path}/s').writeAsStringSync('x');
      final other = Directory('${inc.path}/bistre_storage-0ccc')..createSync();

      pruneIncremental(Directory('${root.path}/target/debug'), PruneReport());

      expect(
        <bool>[old.existsSync(), fresh.existsSync()].where((e) => e).length,
        1,
      );
      expect(other.existsSync(), isTrue);
    });

    test('flags over-budget buckets and removes oversized logs only', () {
      final root = _tmp();
      final logs = Directory('${root.path}/.bistre-local/verification')
        ..createSync(recursive: true);
      final big = File('${logs.path}/run.log')
        ..writeAsBytesSync(List<int>.filled(maxVerificationLogBytes + 1, 0));
      final small = File('${logs.path}/ok.log')..writeAsStringSync('ok');
      final ledger = File('${logs.path}/ledger.txt')
        ..writeAsBytesSync(List<int>.filled(maxVerificationLogBytes + 1, 0));

      pruneVerificationLogs(
        Directory('${root.path}/.bistre-local'),
        PruneReport(),
      );

      expect(big.existsSync(), isFalse);
      expect(small.existsSync(), isTrue);
      expect(ledger.existsSync(), isTrue);
      const usage = BucketUsage(StorageBudget('target', 10, 't'), 11);
      expect(usage.overBudget, isTrue);
      expect(renderDiskReport(<BucketUsage>[usage]), contains('[OVER BUDGET]'));
    });

    test('keeps debug, release, host-triple, and Android caches under budget and drops stray builds', () {
      final root = _tmp();
      for (final dir in <String>[
        'target/debug/deps',
        'target/release/deps',
        'target/x86_64-pc-windows-msvc/release',
        'target/aarch64-linux-android/release',
        'target/stray-scratch',
        'target/tmp',
        'build/ui_gallery',
        'apps/bistre_app/build/native_assets',
      ]) {
        Directory('${root.path}/$dir').createSync(recursive: true);
        File('${root.path}/$dir/f.bin').writeAsBytesSync(<int>[1, 2, 3]);
      }
      final report = pruneWorkspace(root);
      bool kept(String rel) => Directory('${root.path}/$rel').existsSync();
      expect(kept('target/debug/deps'), isTrue);
      expect(kept('target/release'), isTrue);
      expect(kept('target/x86_64-pc-windows-msvc/release'), isTrue);
      expect(kept('target/aarch64-linux-android'), isTrue);
      expect(kept('target/tmp'), isTrue);
      expect(kept('apps/bistre_app/build/native_assets'), isTrue);
      expect(kept('target/stray-scratch'), isFalse);
      expect(kept('build'), isFalse);
      expect(report.reclaimedBytes, 6);
    });

    test(
      'tiered pruning drops debug incremental before release when over budget',
      () {
        final root = _tmp();
        Directory('${root.path}/target/debug/incremental/crate-0aaa')
            .createSync(recursive: true);
        File('${root.path}/target/debug/incremental/crate-0aaa/data.bin')
            .writeAsBytesSync(List<int>.filled(200, 1));
        Directory('${root.path}/target/release/deps')
            .createSync(recursive: true);
        File('${root.path}/target/release/deps/lib.rlib')
            .writeAsBytesSync(List<int>.filled(100, 2));

        // Budget 150 B: Tier 2 clears incremental (200 B) and keeps release (100 B).
        pruneWorkspace(root, targetMaxBytes: 150);
        expect(
          Directory('${root.path}/target/debug/incremental').existsSync(),
          isFalse,
        );
        expect(Directory('${root.path}/target/release').existsSync(), isTrue);

        // Budget 50 B: Tier 3 drops target/release/ when still over budget.
        pruneWorkspace(root, targetMaxBytes: 50);
        expect(Directory('${root.path}/target/release').existsSync(), isFalse);
      },
    );

    test('flutter build over-budget prunes gallery captures while keeping native_assets', () {
      final root = _tmp();
      Directory('${root.path}/apps/bistre_app/build/native_assets')
          .createSync(recursive: true);
      File('${root.path}/apps/bistre_app/build/native_assets/lib.dll')
          .writeAsBytesSync(List<int>.filled(40, 1));
      Directory('${root.path}/apps/bistre_app/build/ui_gallery')
          .createSync(recursive: true);
      File('${root.path}/apps/bistre_app/build/ui_gallery/scene.png')
          .writeAsBytesSync(List<int>.filled(120, 2));

      pruneWorkspace(root, flutterBuildMaxBytes: 80);

      expect(
        Directory('${root.path}/apps/bistre_app/build/ui_gallery').existsSync(),
        isFalse,
      );
      expect(
        Directory('${root.path}/apps/bistre_app/build/native_assets')
            .existsSync(),
        isTrue,
      );
    });

    test('cargoHashedStem strips the trailing hash only', () {
      expect(cargoHashedStem('bistre_core-0kkjxpdrsvs33'), 'bistre_core');
      expect(cargoHashedStem('serde_json-1a2b'), 'serde_json');
      expect(cargoHashedStem('plain'), 'plain');
    });
  });

  group('verification ledger', () {
    test('FNV-1a 64 matches published vectors', () {
      expect(fnvHex(fnv1a64(_bytes(''))), 'cbf29ce484222325');
      expect(fnvHex(fnv1a64(_bytes('a'))), 'af63dc4c8601ec8c');
      expect(fnvHex(fnv1a64(_bytes('foobar'))), '85944171f73967e8');
    });

    test('classifies paths into stacks and minimal recipes', () {
      expect(classifyPath('docs/specs/11-performance-and-budgets.md'), <Stack>{
        Stack.docs,
      });
      expect(classifyPath('crates/bistre-core/src/lib.rs'), <Stack>{
        Stack.rust,
      });
      expect(classifyPath('crates/bistre-ffi/src/api.rs'), <Stack>{
        Stack.rust,
        Stack.dart,
      });
      expect(classifyPath('apps/bistre_app/lib/main.dart'), <Stack>{
        Stack.dart,
      });
      expect(
        classifyPath('apps/bistre_app/android/app/build.gradle.kts'),
        <Stack>{Stack.android},
      );
      expect(recipesFor(<Stack>{Stack.docs}), <String>['guard']);
      expect(
        recipesFor(<Stack>{Stack.rust}),
        containsAll(<String>['lint-rust', 'test-rust', 'i18n-check']),
      );
      expect(recipesFor(<Stack>{Stack.dart}), isNot(contains('test-rust')));
    });

    test('reports changed, new, and deleted files', () {
      final pending = unverifiedPaths(
        <String, String>{'a': '1', 'b': '2', 'new': '3'},
        <String, String>{'a': '1', 'b': 'old', 'gone': '4'},
      );
      expect(pending, <String>['b', 'gone', 'new']);
    });

    test('single-run lock rejects a second holder until released', () async {
      final root = _tmp();
      final first = SingleRunLock.tryAcquire(root);
      expect(first, isNotNull);
      // Advisory locks are per-process on POSIX, so contention is proven from a child isolate-free process.
      final script = File('${root.path}/probe.dart')
        ..writeAsStringSync('''
import 'dart:io';
void main(List<String> a) {
  final raf = File(a.first).openSync(mode: FileMode.append);
  try { raf.lockSync(); stdout.write('acquired'); } on FileSystemException { stdout.write('busy'); }
}
''');
      final lockPath = '${root.path}/$verificationDir/$lockFileName';
      final busy = await Process.run(Platform.resolvedExecutable, <String>[
        script.path,
        lockPath,
      ]);
      expect(busy.stdout, 'busy');
      first!.release();
      final free = await Process.run(Platform.resolvedExecutable, <String>[
        script.path,
        lockPath,
      ]);
      expect(free.stdout, 'acquired');
    });
  });

  group('ELF 16 KiB verifier', () {
    test('accepts 16 KiB PT_LOAD alignment and rejects 4 KiB', () {
      final ok = verifyElfBytes('ok.so', _syntheticElf(<int>[0x4000, 0x4000]));
      expect(ok.isValid, isTrue, reason: ok.describe());
      final bad = verifyElfBytes(
        'bad.so',
        _syntheticElf(<int>[0x4000, 0x1000]),
      );
      expect(bad.isValid, isFalse);
      expect(bad.describe(), contains('0x1000'));
      final none = verifyElfBytes('none.so', _syntheticElf(<int>[]));
      expect(none.isValid, isFalse);
      final notElf = verifyElfBytes(
        'x.so',
        _bytes('not an elf file at all, padded out to 64 bytes....'),
      );
      expect(notElf.error, isNotNull);
    });

    test('enforces power-of-2 p_align and p_offset/p_vaddr congruence', () {
      final nonPow2 = verifyElfBytes(
        'nonpow2.so',
        _syntheticElf(<int>[0x6000]),
      );
      expect(nonPow2.isValid, isFalse);
      expect(nonPow2.describe(), contains('non-power-of-2'));

      final congruent = verifyElfBytes(
        'congruent.so',
        _syntheticElf(
          <int>[0x4000],
          offsetsAndVaddrs: const <(int, int)>[(0x1234, 0x5234)],
        ),
      );
      expect(congruent.isValid, isTrue, reason: congruent.describe());

      final misaligned = verifyElfBytes(
        'misaligned.so',
        _syntheticElf(
          <int>[0x4000],
          offsetsAndVaddrs: const <(int, int)>[(0x1000, 0x2000)],
        ),
      );
      expect(misaligned.isValid, isFalse);
      expect(misaligned.describe(), contains('not congruent'));
    });

    test('parses ZIP64 entries and rejects truncated ZIP bounds', () {
      final elf = _syntheticElf(<int>[0x4000]);
      final zip64 = _syntheticZip64('lib/arm64-v8a/libbistre_ffi.so', elf);
      final extracted = readZipEntries(
        zip64,
        (n) => n == 'lib/arm64-v8a/libbistre_ffi.so',
      );
      expect(extracted.keys, <String>['lib/arm64-v8a/libbistre_ffi.so']);
      expect(verifyElfBytes('z64.so', extracted.values.single).isValid, isTrue);

      final truncated = Uint8List.fromList(zip64.sublist(0, zip64.length - 5));
      expect(
        () => readZipEntries(truncated, (_) => true),
        throwsFormatException,
      );
    });

    test('enforces GLIBC <= 2.31 and GLIBCXX <= 3.4.28 symbol floors', () {
      final ok = verifyElfSymbolFloors(
        'daemon',
        _syntheticVerneedElf(<String>['GLIBC_2.31', 'GLIBCXX_3.4.28']),
      );
      expect(ok.isValid, isTrue, reason: ok.violations.join('; '));
      expect(ok.maxGlibcFound, '2.31');
      expect(ok.maxGlibcxxFound, '3.4.28');

      final badGlibc = verifyElfSymbolFloors(
        'daemon',
        _syntheticVerneedElf(<String>['GLIBC_2.34', 'GLIBCXX_3.4.28']),
      );
      expect(badGlibc.isValid, isFalse);
      expect(badGlibc.violations.single, contains('GLIBC_2.34'));

      final badGlibcxx = verifyElfSymbolFloors(
        'app',
        _syntheticVerneedElf(<String>['GLIBC_2.31', 'GLIBCXX_3.4.30']),
      );
      expect(badGlibcxx.isValid, isFalse);
      expect(badGlibcxx.violations.single, contains('GLIBCXX_3.4.30'));
    });
  });
}
