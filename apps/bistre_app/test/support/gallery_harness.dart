/// Shared deterministic gallery harness (`just ui-gallery`): bundled OFL fonts, on-disk ICU
/// catalogs, high-DPI PNG capture, and a seeded gateway over [RecordingStubGateway].
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/math_font_gate.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_gateway.dart';

export 'fake_context.dart' show kTestDialectDescriptors;
export 'gallery_gateway.dart';

/// Loads the bundled OFL fonts (`Inter`, `JetBrainsMono`, `NotoSansMath`) and an Arabic fallback.
Future<void> loadBundledFonts() async {
  final fontRoot = Directory('assets/fonts').existsSync()
      ? Directory('assets/fonts')
      : Directory('apps/bistre_app/assets/fonts');

  Future<void> loadFamily(String family, List<String> files) async {
    final loader = FontLoader(family);
    for (final name in files) {
      final bytes = File('${fontRoot.path}/$name').readAsBytesSync();
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  }

  await loadFamily('Inter', const ['inter-variable.ttf']);
  await loadFamily('JetBrainsMono', const [
    'jetbrains-mono-regular.ttf',
    'jetbrains-mono-medium.ttf',
  ]);
  final mathBytes = File('${fontRoot.path}/noto-sans-math-regular.ttf')
      .readAsBytesSync();
  await MathFontGate.ensureLoaded(
    source: Future<ByteData>.value(ByteData.sublistView(mathBytes)),
  );

  var arabicLoaded = false;
  final bundledArabic = File('${fontRoot.path}/noto-sans-arabic-regular.ttf');
  if (bundledArabic.existsSync()) {
    final bytes = bundledArabic.readAsBytesSync();
    for (final family in const <String>[
      'NotoSansArabic',
      'BistreArabicFallback',
    ]) {
      final loader = FontLoader(family);
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    }
    arabicLoaded = true;
  } else {
    final envArabicFont = Platform.environment['BISTRE_ARABIC_FONT']?.trim();
    final arabicCandidates = <String>[
      if (envArabicFont != null && envArabicFont.isNotEmpty) envArabicFont,
      r'C:\Windows\Fonts\segoeui.ttf',
      r'C:\Windows\Fonts\tahoma.ttf',
      '/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf',
    ];
    for (final candidate in arabicCandidates) {
      final f = File(candidate);
      if (f.existsSync()) {
        final loader = FontLoader('BistreArabicFallback');
        final bytes = f.readAsBytesSync();
        loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        await loader.load();
        arabicLoaded = true;
        break;
      }
    }
  }
  if (_compareGoldens && !arabicLoaded) {
    throw StateError('no Arabic fallback font for the gallery goldens');
  }
}

Map<String, BistreLocaleCatalog>? _cachedGalleryCatalogs;

BistreLocalizationController loadDiskCatalogs() {
  final cached = _cachedGalleryCatalogs;
  if (cached != null) {
    return BistreLocalizationController(catalogs: cached);
  }
  final minifiedRoot = Directory('assets/l10n').existsSync()
      ? Directory('assets/l10n')
      : Directory('apps/bistre_app/assets/l10n').existsSync()
      ? Directory('apps/bistre_app/assets/l10n')
      : null;
  final fallbackRoot = Directory('../../l10n/catalog').existsSync()
      ? Directory('../../l10n/catalog')
      : Directory('l10n/catalog');
  final catalogs = <String, BistreLocaleCatalog>{};
  for (final code in const <String>['en', 'vi', 'ar']) {
    final minFile = minifiedRoot == null
        ? null
        : File('${minifiedRoot.path}/$code.bistre-l10n.json');
    final file = minFile != null && minFile.existsSync()
        ? minFile
        : File('${fallbackRoot.path}/$code.bistre-l10n.json');
    catalogs[code] = BistreLocaleCatalog.fromJsonString(
      file.readAsStringSync(),
    );
  }
  _cachedGalleryCatalogs = Map<String, BistreLocaleCatalog>.unmodifiable(
    catalogs,
  );
  return BistreLocalizationController(catalogs: _cachedGalleryCatalogs!);
}

/// `BISTRE_GOLDENS=compare` (Linux CI only, Spec 08 §4): byte-for-byte baseline comparison.
final bool _compareGoldens =
    Platform.isLinux && Platform.environment['BISTRE_GOLDENS'] == 'compare';

/// Only rasterize 1.5x PNGs when comparing goldens or explicitly requested by `just ui-gallery`.
final bool shouldCaptureGalleryPng =
    _compareGoldens ||
    Platform.environment['BISTRE_GOLDENS'] == 'write' ||
    Platform.environment['BISTRE_CAPTURE_GALLERY'] == '1' ||
    const String.fromEnvironment('BISTRE_CAPTURE_GALLERY') == '1' ||
    const bool.fromEnvironment('BISTRE_CAPTURE_GALLERY');

Future<void> capturePng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  Directory outDir,
  String fileName, {
  bool settle = true,
}) async {
  Uint8List? captured;
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    for (var i = 0; i < 24; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }
  if (!shouldCaptureGalleryPng) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    return;
  }
  await tester.runAsync(() async {
    final renderObject =
        boundaryKey.currentContext!.findRenderObject()!
            as RenderRepaintBoundary;
    final image = await renderObject.toImage(pixelRatio: 1.5);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (byteData != null) {
      captured = byteData.buffer.asUint8List();
      final target = File('${outDir.path}/$fileName');
      final unchanged =
          target.existsSync() && listEquals(target.readAsBytesSync(), captured);
      if (!unchanged) {
        final tmp = File('${outDir.path}/.$fileName.$pid.tmp');
        tmp.writeAsBytesSync(captured!);
        tmp.renameSync(target.path);
      }
    }
  });
  final bytes = captured;
  expect(bytes, isNotNull, reason: 'could not encode $fileName');
  if (!_compareGoldens || bytes == null) return;
  if (!_goldenCheckRegistered) {
    _goldenCheckRegistered = true;
    addTearDown(() {
      _goldenCheckRegistered = false;
      final problems = List<String>.of(_goldenProblems);
      _goldenProblems.clear();
      expect(
        problems,
        isEmpty,
        reason:
            '${problems.join('\n')}\nReview the ui-gallery-linux artifact; commit or replace '
            'baselines in apps/bistre_app/test/goldens/linux/ only for intended changes.',
      );
    });
  }
  final golden = File('test/goldens/linux/$fileName');
  if (!golden.existsSync()) {
    _goldenProblems.add('no Linux baseline for $fileName');
  } else if (!listEquals(golden.readAsBytesSync(), bytes)) {
    _goldenProblems.add('$fileName differs from its Linux baseline');
  }
}

final List<String> _goldenProblems = <String>[];
bool _goldenCheckRegistered = false;

Future<(FolioController, GalleryGateway, BistreLocalizationController)>
bootGalleryController() async {
  final l10n = loadDiskCatalogs();
  final gw = GalleryGateway(connected: true);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    isDevEnvironment: true,
  );
  await ctrl.bootstrap('memory');
  return (ctrl, gw, l10n);
}

/// Renders one standalone composite widget sheet into `outDir/fileName`, collecting exceptions.
Future<void> runGallerySheet(
  WidgetTester tester,
  BistreLocalizationController l10n,
  Directory outDir,
  List<String> written,
  List<String> problems,
  String fileName,
  Size size,
  BistreThemeData theme,
  Widget child, {
  Future<void> Function()? afterPump,
  bool settle = true,
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1.0
    ..viewInsets = FakeViewPadding.zero;
  tester.platformDispatcher.textScaleFactorTestValue = 1.0;
  final key = GlobalKey();
  await tester.pumpWidget(
    RepaintBoundary(
      key: key,
      child: BistreLocalizations(
        controller: l10n,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: theme,
            child: ColoredBox(
              color: theme.bgCanvas,
              child: Overlay(
                initialEntries: <OverlayEntry>[
                  OverlayEntry(
                    builder: (_) => Padding(
                      padding: const EdgeInsets.all(20),
                      child: child,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }
  if (afterPump != null) await afterPump();
  await capturePng(tester, key, outDir, fileName, settle: settle);
  while (true) {
    final e = tester.takeException();
    if (e == null) break;
    problems.add('$fileName: $e');
  }
  written.add(fileName);
  await tester.pumpWidget(const SizedBox.shrink());
}

const String kWalPatternReply =
    '## Clean Single-Writer WAL Pattern\n\n'
    'Isolating writes on one actor thread eliminates write-write `SQLITE_BUSY` while readers run concurrently:\n\n'
    '- **Writer**: One thread owning the `READ_WRITE` handle with `PRAGMA synchronous = NORMAL`.\n'
    '- **Readers**: Short-lived read-only connections dropped immediately so `wal_checkpoint(TRUNCATE)` never stalls.\n\n'
    '```rust\n'
    'pub fn checkpoint_truncate(conn: &Connection) -> Result<i64> {\n'
    '    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))\n'
    '}\n'
    '```\n\n'
    '> Tip: Switch between versions using the `< 2 / 2 >` arrows above, or click **Reply** to quote this block.';

const String kRichReply = r'''
## Pure-Widgets & Rust Core Budgets

Frame budget scales cleanly with token throughput $\tau$ and batching interval $\Delta t = 16\text{ms}$:

$$
T_{\text{frame}} = \frac{C_{\text{layout}} + C_{\text{paint}}}{\sqrt{N_{\text{slivers}}}}
$$

| Layer | Implementation | Budget |
| :--- | :---: | ---: |
| UI Shell | Pure Widgets | 10 primitives |
| Daemon | Rust Tokio | <= 30 MB |
| Storage | SQLite WAL | p95 <= 15 ms |

```mermaid
flowchart LR
  UI[Sepia UI] --> FFI[FRB v2 16ms]
  FFI --> Core[Rust Core]
  Core --> DB[SQLite WAL]
```
''';

const String kWriteReply =
    '*Lyra turns the copperplate ring toward the warm lantern glow, tracing the stamped Roman numerals with her thumb.*\n\n'
    '"Not Lock 7," *she murmurs, glancing toward the dark breakwater steps.* "Look at the tide notch: Rowan shifted the bearing two leagues east. If we reach the outer floodgate before slack water, the reading room will still be dry."';
