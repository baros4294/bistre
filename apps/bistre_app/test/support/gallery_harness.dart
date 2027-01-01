/// Shared deterministic gallery harness (`just test-goldens`): bundled OFL fonts, on-disk ICU
/// catalogs, high-DPI PNG capture, and a seeded gateway over [RecordingStubGateway].
///
/// For any UI/UX, layout, or motion change, pair these static screenshots and Linux gallery
/// goldens with an audit of the full 60 fps H.264 MP4 walkthroughs
/// (`demos/bistre-demo-60fps.mp4` and `demos/bistre-demo-mobile-60fps.mp4` on the orphan `assets`
/// branch, captured at
/// `16 ms` VSYNC steps via
/// `cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub -j 2 test/demo_capture_desktop_test.dart test/demo_capture_mobile_test.dart`
/// and audited via `python3 tools/assemble_demo_mp4.py --all --audit-only`) covering end-to-end motion smoothness, easing and
/// spring settlement, frame-to-frame continuity, zero layout jank/glitches/overflows/clipping,
/// zero blank or flash frames, and clean state transitions.
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/chat/timeline/tool_timeline_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../gallery_diff.dart';
import 'gallery_gateway.dart';
import 'shell_harness.dart'
    show configureTestView, loadShellCatalogs, pumpFrames;

export 'fake_context.dart' show kTestDialectDescriptors;
export 'gallery_gateway.dart';

/// Loads the bundled OFL fonts (`Inter`, `JetBrainsMono`, `NotoSansMath`) and an Arabic fallback.
Future<void> loadBundledFonts() async {
  final fontRoot = Directory('assets/fonts').existsSync()
      ? Directory('assets/fonts')
      : Directory('apps/bistre_app/assets/fonts');

  Future<void> loadBytes(String family, List<Uint8List> list) async {
    final loader = FontLoader(family);
    for (final b in list) {
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(b)));
    }
    await loader.load();
  }

  Future<void> loadFamily(String family, List<String> files) => loadBytes(
    family,
    [for (final n in files) File('${fontRoot.path}/$n').readAsBytesSync()],
  );

  await loadFamily('Inter', const ['inter-variable.ttf']);
  await loadFamily('SourceSerif4', const [
    'source-serif-4-regular.ttf',
    'source-serif-4-italic.ttf',
    'source-serif-4-medium.ttf',
    'source-serif-4-semibold.ttf',
    'source-serif-4-bold.ttf',
  ]);
  await LazyFontGate.mono.ensureLoaded(
    sources: [
      for (final n in const [
        'jetbrains-mono-regular.ttf',
        'jetbrains-mono-medium.ttf',
      ])
        Future<ByteData>.value(
          ByteData.sublistView(File('${fontRoot.path}/$n').readAsBytesSync()),
        ),
    ],
  );
  final mathBytes = File('${fontRoot.path}/noto-sans-math-regular.ttf')
      .readAsBytesSync();
  await LazyFontGate.math.ensureLoaded(
    sources: [Future<ByteData>.value(ByteData.sublistView(mathBytes))],
  );

  final bundledArabic = File('${fontRoot.path}/noto-sans-arabic-regular.ttf');
  var arabicLoaded = false;
  if (bundledArabic.existsSync()) {
    final bytes = [bundledArabic.readAsBytesSync()];
    await loadBytes('NotoSansArabic', bytes);
    await LazyFontGate.arabic.ensureLoaded(
      sources: [Future<ByteData>.value(ByteData.sublistView(bytes.first))],
    );
    arabicLoaded = true;
  } else {
    final envArabicFont = Platform.environment['BISTRE_ARABIC_FONT']?.trim();
    for (final candidate in <String>[
      if (envArabicFont != null && envArabicFont.isNotEmpty) envArabicFont,
      r'C:\Windows\Fonts\segoeui.ttf',
      r'C:\Windows\Fonts\tahoma.ttf',
      '/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf',
    ]) {
      final f = File(candidate);
      if (f.existsSync()) {
        await LazyFontGate.arabic.ensureLoaded(
          sources: [
            Future<ByteData>.value(ByteData.sublistView(f.readAsBytesSync())),
          ],
        );
        arabicLoaded = true;
        break;
      }
    }
  }
  if (_compareGoldens && !arabicLoaded) {
    throw StateError('no Arabic fallback font for the gallery goldens');
  }
  BistreSegmentedControl.debugClearWidthCache();
  MarkdownFolioView.debugClearParseCache();
  clearTimelineMemoCaches();
}

BistreLocalizationController loadDiskCatalogs() => loadShellCatalogs();

/// `BISTRE_GOLDENS=compare` (Linux CI only): byte-for-byte baseline comparison.
final bool _compareGoldens =
    Platform.isLinux && Platform.environment['BISTRE_GOLDENS'] == 'compare';

/// Only rasterize 1.5x PNGs when comparing goldens or explicitly requested by `just test-goldens`.
final bool shouldCaptureGalleryPng =
    _compareGoldens ||
    Platform.environment['BISTRE_GOLDENS'] == 'write' ||
    Platform.environment['BISTRE_CAPTURE_GALLERY'] == '1' ||
    const String.fromEnvironment('BISTRE_CAPTURE_GALLERY') == '1' ||
    const bool.fromEnvironment('BISTRE_CAPTURE_GALLERY');

Future<void> _settleOrTick(WidgetTester tester, bool settle, int frames) =>
    settle ? tester.pumpAndSettle() : pumpFrames(tester, frames);

Future<void> capturePng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  Directory outDir,
  String fileName, {
  bool settle = true,
}) async {
  Uint8List? captured;
  await _settleOrTick(tester, settle, 24);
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
  } else {
    final expectedBytes = golden.readAsBytesSync();
    if (!listEquals(expectedBytes, bytes)) {
      final diffFile = await tester.runAsync(
        () => writeGalleryDiffPng(
          outDir: outDir,
          fileName: fileName,
          expectedBytes: expectedBytes,
          actualBytes: bytes,
        ),
      );
      final diffNote = diffFile == null ? '' : ' (diff: ${diffFile.path})';
      _goldenProblems.add('$fileName differs from its Linux baseline$diffNote');
    } else {
      clearStaleGalleryDiffPng(outDir, fileName);
    }
  }
}

final List<String> _goldenProblems = <String>[];
bool _goldenCheckRegistered = false;

Future<(FolioController, GalleryGateway, BistreLocalizationController)>
bootGalleryController({
  bool connected = true,
  bool seed = true,
  DateTime Function()? clock,
  void Function(GalleryGateway gw)? fixtures,
}) async {
  final l10n = loadDiskCatalogs();
  final gw = GalleryGateway(connected: connected, seedConversation: seed);
  fixtures?.call(gw);
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    isDevEnvironment: true,
    clock: clock ?? DateTime.now,
  );
  await ctrl.lifecycleController.bootstrap('memory');
  if (gw.projects.isNotEmpty) {
    ctrl.catalog.projects = List.unmodifiable(gw.projects);
  }
  if (ctrl.settings.otaAutoCheck) {
    await ctrl.otaStorageController.checkForUpdates(background: true);
  }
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
  configureTestView(tester, size, registerTearDown: false);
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
  await _settleOrTick(tester, settle, 6);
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
    '## Clean Single-Writer WAL Pattern\n\nIsolating writes on one actor thread eliminates write-write `SQLITE_BUSY` while readers run concurrently:\n\n'
    '- **Writer**: One thread owning the `READ_WRITE` handle with `PRAGMA synchronous = NORMAL`.\n'
    '- **Readers**: Short-lived read-only connections dropped immediately so `wal_checkpoint(TRUNCATE)` never stalls.\n\n'
    '```rust\npub fn checkpoint_truncate(conn: &Connection) -> Result<i64> {\n    conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))\n}\n```';

const String kRichReply =
    '## Pure-Widgets & Rust Core Budgets\n\n'
    r'Frame budget scales cleanly with token throughput $\tau$ and batching interval $\Delta t = 16\text{ms}$:'
    '\n\n\$\$\n'
    r'T_{\text{frame}} = \frac{C_{\text{layout}} + C_{\text{paint}}}{\sqrt{N_{\text{slivers}}}}'
    '\n\$\$\n\n'
    '| Layer | Implementation | Budget |\n| :--- | :---: | ---: |\n'
    '| UI Shell | Pure Widgets | 10 primitives |\n'
    '| Daemon | Rust Tokio | <= 30 MB |\n| Storage | SQLite WAL | p95 <= 15 ms |\n\n'
    '```mermaid\nflowchart LR\n  UI[Sepia UI] --> FFI[Direct FFI 16ms]\n'
    '  FFI --> Core[Rust Core]\n  Core --> DB[SQLite WAL]\n```\n';

const String kWriteReply =
    '*Lyra turns the copperplate ring toward the warm lantern glow, tracing the stamped Roman numerals with her thumb.*\n\n'
    '"Not Lock 7," *she murmurs, glancing toward the dark breakwater steps.* "Look at the tide notch: Rowan shifted the bearing two leagues east. If we reach the outer floodgate before slack water, the reading room will still be dry."';
